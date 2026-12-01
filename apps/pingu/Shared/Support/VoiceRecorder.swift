import AVFoundation
import Foundation
import Observation
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// A finished recording, ready to send.
struct VoiceClip {
    var file: URL
    var duration: TimeInterval
    /// One value per metering tick (about 20 a second), 0...1.
    var levels: [Float]

    /// The waveform the server gets: at most `maxLevels` values.
    var sentLevels: [Double] { Waveform.resample(levels.map(Double.init), to: Waveform.maxSentLevels) }
}

enum MicPermission {
    case undetermined, granted, denied

    static var current: MicPermission {
        #if os(iOS)
        switch AVAudioApplication.shared.recordPermission {
        case .granted: .granted
        case .denied: .denied
        default: .undetermined
        }
        #else
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .granted
        case .notDetermined: .undetermined
        default: .denied
        }
        #endif
    }

    /// Asks for access (the system prompt shows once). True when it is granted.
    static func request() async -> Bool {
        #if os(iOS)
        return await AVAudioApplication.requestRecordPermission()
        #else
        return await AVCaptureDevice.requestAccess(for: .audio)
        #endif
    }

    /// Opens the system page where the microphone can be switched on again.
    static func openSettings() {
        #if os(iOS)
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        #else
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") { NSWorkspace.shared.open(url) }
        #endif
    }
}

/// Waveform arithmetic shared by the recorder, the sender and the views.
enum Waveform {
    static let maxSentLevels = 120

    /// Fits `levels` to `count` bars: each bar is a blend of the average and the peak of its slice.
    static func resample(_ levels: [Double], to count: Int) -> [Double] {
        guard count > 0, !levels.isEmpty else { return [] }
        if levels.count <= count { return levels.map { min(max($0, 0), 1) } }
        var out: [Double] = []
        out.reserveCapacity(count)
        for index in 0..<count {
            let start = index * levels.count / count
            let end = max(start + 1, (index + 1) * levels.count / count)
            let slice = levels[start..<min(end, levels.count)]
            let mean = slice.reduce(0, +) / Double(slice.count)
            out.append(min(max((mean + (slice.max() ?? 0)) / 2, 0), 1))
        }
        return out
    }

    /// Metering power in decibels (−160...0) as a bar height from 0 to 1. Quieter than −50 dB is flat.
    static func level(fromDecibels db: Float) -> Float {
        let floor: Float = -50
        guard db > floor else { return 0 }
        return pow((db - floor) / -floor, 1.4)
    }

    /// The waveform of an audio file, from its loudness, for notes that arrive without one.
    static func extract(from file: URL, count: Int = maxSentLevels) -> [Double]? {
        guard let audio = try? AVAudioFile(forReading: file), audio.length > 0 else { return nil }
        let format = audio.processingFormat
        let total = audio.length
        let perBucket = max(1, total / Int64(count))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(min(perBucket, 65536))) else { return nil }
        var levels: [Double] = []
        for bucket in 0..<count {
            audio.framePosition = Int64(bucket) * perBucket
            if audio.framePosition >= total { break }
            buffer.frameLength = 0
            guard (try? audio.read(into: buffer, frameCount: buffer.frameCapacity)) != nil, let data = buffer.floatChannelData?[0], buffer.frameLength > 0 else { break }
            var sum: Float = 0
            for frame in 0..<Int(buffer.frameLength) { sum += data[frame] * data[frame] }
            let rms = (sum / Float(buffer.frameLength)).squareRoot()
            let db = 20 * log10(max(rms, 0.000_01))
            levels.append(Double(level(fromDecibels: db)))
        }
        return levels.isEmpty ? nil : levels
    }
}

/// Records a voice note with AVAudioRecorder: AAC in an m4a file, mono, with metering for the live waveform.
/// A pause finishes the current piece, because an m4a isn't playable until it is closed; the review needs
/// to play it. Resuming starts the next piece, and the pieces are joined (re-encoded by AVAssetExportSession) when more than one exists.
@Observable
@MainActor
final class VoiceRecorder {
    enum State { case idle, recording, paused }

    /// A recording stops on its own at this length.
    nonisolated static let maxDuration: TimeInterval = 15 * 60
    nonisolated static let meterInterval: TimeInterval = 0.05

    private(set) var state: State = .idle
    private(set) var elapsed: TimeInterval = 0
    /// The loudness at each metering tick, 0...1.
    private(set) var levels: [Float] = []
    /// The playable recording; set once a pause has closed the file (and joined the pieces).
    private(set) var reviewFile: URL?
    /// True while pieces are being joined after a pause.
    private(set) var preparing = false
    /// True when joining the pieces failed. The pieces are kept; `retryJoin()` tries again. Nothing is sent meanwhile.
    private(set) var joinFailed = false
    /// Set when the system or the hardware ended the recording (a call, a route change, an encoder error).
    var onInterrupted: (() -> Void)?
    /// Set when the 15 minute limit is reached.
    var onLimit: (() -> Void)?

    private var recorder: AVAudioRecorder?
    private var pieces: [URL] = []
    /// Where each piece's levels start in `levels`, so a piece the join leaves out takes its waveform with it.
    private var levelMarks: [Int] = []
    private var finishedDuration: TimeInterval = 0
    /// How far the piece being recorded had got at the last metering tick. The recorder's own clock reads 0 once the
    /// system has stopped it (a call, a route change), so this is what the piece is worth if its file can't be read.
    private var pieceTime: TimeInterval = 0
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var mergeTask: Task<Void, Never>?
    #if DEBUG
    /// `-PinguDebugVoiceFile <path>`: an existing audio file stands in for the microphone.
    private var debugFile: URL? {
        UserDefaults.standard.string(forKey: "PinguDebugVoiceFile").flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
    }
    private var debugPieceStart = Date()
    #endif

    private static var folder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("PinguVoice", isDirectory: true) }

    static func newFile() -> URL {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(UUID().uuidString + ".m4a")
    }

    /// Removes recordings left behind by a previous run. Call once at launch.
    static func sweep() {
        try? FileManager.default.removeItem(at: folder)
    }

    var hasRecording: Bool { state != .idle }

    #if DEBUG
    /// Screenshots: shows a state without recording anything.
    func debugSet(state: State, elapsed: TimeInterval, levels: [Float]) {
        self.state = state
        self.elapsed = elapsed
        self.levels = levels
        if state == .paused, let debugFile {
            // A playable copy, so the review's play button works.
            let copy = Self.newFile()
            if (try? FileManager.default.copyItem(at: debugFile, to: copy)) != nil {
                pieces = [copy]
                levelMarks = [0]
                reviewFile = copy
            }
        }
    }
    #endif

    // MARK: Control

    /// Starts a new recording. False if the microphone couldn't be opened.
    @discardableResult
    func start() -> Bool {
        mergeTask?.cancel()
        mergeTask = nil
        preparing = false
        joinFailed = false
        discardFiles()
        elapsed = 0
        finishedDuration = 0
        pieceTime = 0
        levels = []
        reviewFile = nil
        return beginPiece(isFirst: true)
    }

    /// Starts the next piece after a pause; the note carries on from where it stopped.
    @discardableResult
    func resume() -> Bool {
        guard state == .paused, elapsed < Self.maxDuration else { return false }
        mergeTask?.cancel()
        mergeTask = nil
        preparing = false
        joinFailed = false
        reviewFile = nil
        return beginPiece(isFirst: false)
    }

    /// Closes the current piece and makes the recording playable.
    func pause() {
        guard state == .recording else { return }
        closePiece()
        state = .paused
        removeObservers()
        prepareReview()
    }

    /// Ends the recording and returns it (waiting for the pieces to be joined). The recorder is stopped, and its file
    /// closed, before anything else happens. Nil leaves the recording as it was (paused, files kept) unless it was
    /// cancelled meanwhile: the caller decides whether to ask again or throw it away.
    func finish() async -> VoiceClip? {
        if state == .recording { pause() }
        await mergeTask?.value
        mergeTask = nil
        // Cancelled while waiting (the bin, Esc, a thread switch): nothing is left to send.
        guard state == .paused else { return nil }
        guard let file = reviewFile, elapsed > 0 else { return nil }
        // The length is the file's, so a note can never claim more time than its audio holds.
        let clip = VoiceClip(file: file, duration: Self.duration(of: file) ?? elapsed, levels: levels)
        // The clip owns the file now.
        pieces = pieces.filter { $0 != file }
        reviewFile = nil
        discardFiles()
        state = .idle
        return clip
    }

    /// Tries the join again after a failure.
    func retryJoin() {
        guard state == .paused, joinFailed else { return }
        prepareReview()
    }

    /// Throws the recording away.
    func cancel() {
        mergeTask?.cancel()
        closePiece()
        removeObservers()
        state = .idle
        mergeTask = nil
        discardFiles()
        elapsed = 0
        finishedDuration = 0
        pieceTime = 0
        levels = []
        reviewFile = nil
        preparing = false
        joinFailed = false
    }

    // MARK: Pieces

    private func beginPiece(isFirst: Bool) -> Bool {
        #if DEBUG
        if let debugFile {
            // No microphone: the file is the "recording"; time and levels run on the clock.
            let piece = Self.newFile()
            guard (try? FileManager.default.copyItem(at: debugFile, to: piece)) != nil else { return false }
            pieces = [piece]
            levelMarks = [0]
            debugPieceStart = Date()
            state = .recording
            startTimer()
            return true
        }
        #endif
        do {
            #if os(iOS)
            try VoiceAudioSession.activateForRecording()
            #endif
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 48_000,
                AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
            ]
            let file = Self.newFile()
            let recorder = try AVAudioRecorder(url: file, settings: settings)
            recorder.isMeteringEnabled = true
            guard recorder.prepareToRecord(), recorder.record() else {
                try? FileManager.default.removeItem(at: file)
                return false
            }
            self.recorder = recorder
            pieces.append(file)
            levelMarks.append(levels.count)
            pieceTime = 0
            state = .recording
            observeInterruptions()
            startTimer()
            return true
        } catch {
            return false
        }
    }

    /// Closes the piece being recorded and adds its length to the total.
    private func closePiece() {
        timer?.invalidate()
        timer = nil
        #if DEBUG
        if debugFile != nil, state == .recording, let piece = pieces.last {
            finishedDuration = Self.duration(of: piece) ?? min(elapsed, 60)
            elapsed = finishedDuration
            let real = Waveform.extract(from: piece, count: 120)?.map(Float.init)
            if let real { levels = real }
            return
        }
        #endif
        if let recorder {
            let live = recorder.currentTime
            // Stop first: that closes the file, so its length can be read. After a system interruption the recorder
            // was stopped already and its clock reads 0, which is why the file (or the last tick) is what counts.
            recorder.stop()
            if state == .recording {
                let fromFile = pieces.last.flatMap { Self.duration(of: $0) }
                finishedDuration += fromFile ?? max(live, pieceTime)
            }
        }
        recorder = nil
        pieceTime = 0
        if state == .recording { elapsed = finishedDuration }
    }

    private func prepareReview() {
        if pieces.count <= 1 {
            reviewFile = pieces.first
            return
        }
        preparing = true
        joinFailed = false
        let inputs = pieces
        let marks = levelMarks
        mergeTask = Task {
            let result = try? await Self.join(inputs)
            guard !Task.isCancelled else {
                if let result { try? FileManager.default.removeItem(at: result.file) }
                return
            }
            preparing = false
            guard let result else {
                // Joining failed: the pieces stay as they are, nothing can be sent, and the review offers a retry.
                joinFailed = true
                return
            }
            let joined = result.file
            for old in inputs where old != joined { try? FileManager.default.removeItem(at: old) }
            pieces = [joined]
            reviewFile = joined
            // A piece that couldn't be read is left out of the join; the note is as long as what it holds, and its
            // waveform loses that piece's bars.
            if marks.count == inputs.count { levels = Self.keptLevels(levels, dropping: result.skipped, marks: marks) }
            levelMarks = [0]
            if let length = Self.duration(of: joined) { elapsed = length }
        }
    }

    /// `levels` without the pieces at `skipped`. `marks` holds where each piece's levels start.
    nonisolated static func keptLevels(_ levels: [Float], dropping skipped: [Int], marks: [Int]) -> [Float] {
        guard !skipped.isEmpty else { return levels }
        var kept: [Float] = []
        for (index, start) in marks.enumerated() where !skipped.contains(index) {
            let from = min(start, levels.count)
            let to = min(max(index + 1 < marks.count ? marks[index + 1] : levels.count, from), levels.count)
            kept += levels[from..<to]
        }
        return kept
    }

    #if DEBUG
    /// Debug hook `voicejoin`: joins files the way a pause-and-resume recording does; returns the result, its length
    /// and the pieces left out. With `cancelAfter`, the join is cancelled that many seconds in, as a resume during it does.
    static func debugJoin(_ files: [URL], cancelAfter: TimeInterval? = nil) async -> (URL, TimeInterval, [Int], String?) {
        let task = Task { try await join(files) }
        if let cancelAfter {
            try? await Task.sleep(for: .seconds(cancelAfter))
            task.cancel()
        }
        do {
            let joined = try await task.value
            return (joined.file, duration(of: joined.file) ?? 0, joined.skipped, nil)
        } catch {
            return (files[0], 0, [], String(describing: error))
        }
    }
    #endif

    /// Joins the pieces into a new file. `skipped` lists the pieces that couldn't be read and were left out.
    private static func join(_ files: [URL]) async throws -> (file: URL, skipped: [Int]) {
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw CocoaError(.fileWriteUnknown)
        }
        var cursor = CMTime.zero
        var skipped: [Int] = []
        for (index, file) in files.enumerated() {
            // A piece that can't be read (cut off by a call, empty) is skipped, not allowed to sink the others.
            let asset = AVURLAsset(url: file)
            guard let duration = try? await asset.load(.duration), duration.seconds > 0.05,
                  let source = try? await asset.loadTracks(withMediaType: .audio).first,
                  (try? track.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: source, at: cursor)) != nil else {
                skipped.append(index)
                continue
            }
            cursor = CMTimeAdd(cursor, duration)
        }
        guard skipped.count < files.count else { throw CocoaError(.fileReadCorruptFile) }
        let out = newFile()
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            try await export.export(to: out, as: .m4a)
        } catch {
            // A failed or cancelled export can leave part of a file behind.
            try? FileManager.default.removeItem(at: out)
            throw error
        }
        return (out, skipped)
    }

    private static func duration(of file: URL?) -> TimeInterval? {
        guard let file, let audio = try? AVAudioFile(forReading: file), audio.fileFormat.sampleRate > 0 else { return nil }
        return Double(audio.length) / audio.fileFormat.sampleRate
    }

    private func discardFiles() {
        for file in pieces { try? FileManager.default.removeItem(at: file) }
        pieces = []
        levelMarks = []
        if let reviewFile { try? FileManager.default.removeItem(at: reviewFile) }
        recorder = nil
    }

    // MARK: Metering

    private func startTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: Self.meterInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        #if DEBUG
        if debugFile != nil {
            elapsed = finishedDuration + Date().timeIntervalSince(debugPieceStart)
            let t = elapsed
            levels.append(Float(max(0.05, min(1, 0.45 + 0.35 * sin(t * 5.1) * sin(t * 1.7) + 0.15 * sin(t * 13)))))
            if elapsed >= Self.maxDuration { limitReached() }
            return
        }
        #endif
        guard let recorder, state == .recording else { return }
        if !recorder.isRecording {
            // The recorder stopped without being asked to: something took the microphone.
            interrupted()
            return
        }
        recorder.updateMeters()
        levels.append(Waveform.level(fromDecibels: recorder.averagePower(forChannel: 0)))
        pieceTime = recorder.currentTime
        elapsed = finishedDuration + pieceTime
        if elapsed >= Self.maxDuration { limitReached() }
    }

    private func limitReached() {
        pause()
        onLimit?()
    }

    private func interrupted() {
        pause()
        onInterrupted?()
    }

    // MARK: Interruptions

    private func observeInterruptions() {
        removeObservers()
        #if os(iOS)
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            let began = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init) == .began
            guard began else { return }
            MainActor.assumeIsolated { self?.interrupted() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            guard reason == .oldDeviceUnavailable else { return }
            MainActor.assumeIsolated { self?.interrupted() }
        })
        observers.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.interrupted() }
        })
        #endif
    }

    private func removeObservers() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }
}

#if os(iOS)
/// The shared audio session: recording needs play-and-record; playback alone uses `.playback`.
enum VoiceAudioSession {
    /// True while the composer has a recording, so a review's playback keeps the record category.
    static var recordingActive = false

    static func activateForRecording() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)
    }

    static func activateForPlayback() {
        guard !recordingActive else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
    }

    static func deactivate() {
        guard !recordingActive else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
#endif
