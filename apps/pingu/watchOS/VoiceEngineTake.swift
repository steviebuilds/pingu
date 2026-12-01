import AVFoundation
import Foundation

final class VoiceEngineTake: @unchecked Sendable {
    let engine = AVAudioEngine()
    let inputFormat: AVAudioFormat
    let fileFormat: AVAudioFormat
    let voiceProcessing: Bool
    let gainControl: Bool
    private let lock = NSLock()
    private var file: AVAudioFile?
    private let converter: AVAudioConverter
    private var meter = LevelMeter()
    private var written: AVAudioFramePosition = 0
    private var writeErrors = 0
    private let limit: AVAudioFramePosition
    private let onCap: @Sendable () -> Void

    init(url: URL, settings: [String: Any], maxDuration: TimeInterval, onCap: @escaping @Sendable () -> Void) throws {
        let input = engine.inputNode
        // external: voice processing (AGC, noise suppression) only runs through the voice-processing I/O unit; the
        // `.voiceChat` session mode on its own doesn't load it for AVAudioRecorder (AVAudioSessionTypes.h).
        try input.setVoiceProcessingEnabled(true)
        voiceProcessing = input.isVoiceProcessingEnabled
        gainControl = input.isVoiceProcessingAGCEnabled
        inputFormat = input.outputFormat(forBus: 0)
        let hardware = input.inputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0, inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw VoiceDiag.Failure.noFormat
        }
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        fileFormat = file.processingFormat
        guard let converter = AVAudioConverter(from: inputFormat, to: fileFormat) else { throw VoiceDiag.Failure.noFormat }
        self.file = file
        self.converter = converter
        limit = AVAudioFramePosition(fileFormat.sampleRate * maxDuration)
        self.onCap = onCap
        // external: a tap format that differs from the hardware's raises an NSException Swift can't catch; nil takes the node's.
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in self?.write(buffer) }
    }

    func start() throws {
        engine.prepare()
        do {
            try engine.start()
        } catch {
            stop()
            throw error
        }
    }

    var isRunning: Bool { engine.isRunning }

    func read() -> (average: Float, peak: Float) { lock.withLock { meter.read() } }

    var errors: Int { lock.withLock { writeErrors } }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        lock.withLock {
            file?.close()
            file = nil
        }
    }

    private func write(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard let file else { return }
        guard buffer.format == converter.inputFormat else {
            writeErrors += 1
            return
        }
        if let channel = buffer.floatChannelData?[0] { meter.add(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))) }
        let ratio = fileFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: fileFormat, frameCapacity: capacity) else { return }
        var fed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, output.frameLength > 0 else {
            if error != nil { writeErrors += 1 }
            return
        }
        do {
            try file.write(from: output)
        } catch {
            writeErrors += 1
            return
        }
        written += AVAudioFramePosition(output.frameLength)
        if written >= limit {
            self.file = nil
            file.close()
            onCap()
        }
    }
}
