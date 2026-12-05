import AVFoundation
import Foundation
import Observation
import SwiftUI
import WatchKit

@MainActor
@Observable
final class WatchVoiceRecorder: NSObject, AVAudioRecorderDelegate {
    enum Phase: Equatable {
        case idle
        case starting
        case ready
        case recording(since: Date)
        case finished(URL, Double)
        case failed(String)
    }

    static let maxDuration: TimeInterval = 120

    private(set) var phase: Phase = .idle
    private(set) var micLooksDead = false
    private(set) var micJustAllowed = false
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var take: VoiceEngineTake?
    @ObservationIgnored private var levels: [Double] = []
    @ObservationIgnored private var file: URL?
    @ObservationIgnored private var check = MicCheck()
    @ObservationIgnored private var diag = VoiceDiag()
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var setup = VoiceSetup.voiceChat
    @ObservationIgnored private var scene: ScenePhase = .inactive
    @ObservationIgnored private var askedForMic = false
    @ObservationIgnored private var earlier: [String] = []
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private static let setupKey = "PinguWatchVoiceSetup3"

    private static let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 16_000,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: 24_000,
        AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
    ]

    var isRecording: Bool { if case .recording = phase { true } else { false } }

    var canRetry: Bool {
        guard case .failed = phase else { return false }
        return AVAudioApplication.shared.recordPermission == .granted
    }

    func start() async {
        switch phase {
        case .idle, .ready, .failed: break
        default: return
        }
        if phase == .idle {
            attempt = 0
            askedForMic = false
            micJustAllowed = false
            earlier = []
            setup = VoiceSetup.remembered(UserDefaults.standard.string(forKey: Self.setupKey))
        }
        phase = .starting
        #if DEBUG
        // `-PinguWatchDebugVoice YES`: no microphone (simulators); a test tone is written when it stops.
        if UserDefaults.standard.bool(forKey: "PinguWatchDebugVoice") {
            file = FileManager.default.temporaryDirectory.appendingPathComponent("watch-voice-\(UUID().uuidString).m4a")
            levels = []
            check = MicCheck()
            diag = VoiceDiag()
            phase = .recording(since: Date())
            return
        }
        #endif
        let before = AVAudioApplication.shared.recordPermission
        switch before {
        case .granted:
            await begin(permission: before)
        case .undetermined:
            askedForMic = true
            let granted = await AVAudioApplication.requestRecordPermission()
            // external: the app is still coming back from the permission alert, so recording waits for one more tap.
            micJustAllowed = granted
            phase = granted ? .ready : Self.noMicrophone
        default:
            phase = Self.noMicrophone
        }
    }

    func retry() async {
        if case .recording(let since) = phase { diag.ended("retry", duration: Date().timeIntervalSince(since), check: check) }
        if attempt > 0 { earlier.append(diag.brief) }
        stopRecorder()
        if let file { try? FileManager.default.removeItem(at: file) }
        file = nil
        setup = setup.next
        phase = .failed("")
        await start()
    }

    private static let noMicrophone = Phase.failed("Pingu needs the microphone. Allow it in the Watch app on your iPhone.")

    private func begin(permission: AVAudioApplication.recordPermission) async {
        // external: watchOS won't start recording unless the app is in front.
        guard scene == .active else {
            phase = .ready
            return
        }
        micJustAllowed = false
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("watch-voice-\(UUID().uuidString).m4a")
        file = url
        levels = []
        check = MicCheck()
        micLooksDead = false
        for (index, candidate) in setup.tries.enumerated() {
            if index > 0 { earlier.append(diag.brief) }
            setup = candidate
            attempt += 1
            diag = VoiceDiag()
            diag.started(attempt: attempt, setup: candidate, permission: permission, askedForMic: askedForMic, scene: scene)
            if !earlier.isEmpty { diag.set("prev", Array(earlier.suffix(3))) }
            do {
                guard try await record(with: candidate, to: url) else { return }
                phase = .recording(since: Date())
                return
            } catch {
                diag.failed(error)
                try? AVAudioSession.sharedInstance().setActive(false)
                try? FileManager.default.removeItem(at: url)
                guard self.file == url, phase == .starting else { return }
            }
        }
        phase = .failed("Couldn't start recording.")
    }

    private func record(with candidate: VoiceSetup, to url: URL) async throws -> Bool {
        let session = AVAudioSession.sharedInstance()
        switch candidate {
        case .voiceChat, .playAndRecord:
            try session.setCategory(.playAndRecord, mode: candidate == .voiceChat ? .voiceChat : .default, policy: .default, options: [])
            diag.configured(session)
            // external: on watchOS Apple asks for the asynchronous activate() rather than setActive(true), which
            // the `.record` set-up (the first build's) still uses.
            let activated = try await session.activate()
            diag.set("act", activated ? "ok" : "false")
            guard activated else { throw VoiceDiag.Failure.notActivated }
        case .record:
            try session.setCategory(.record, mode: .default, options: [])
            diag.configured(session)
            try session.setActive(true)
            diag.set("act", "ok")
        }
        guard self.file == url, phase == .starting, scene != .background else {
            try? session.setActive(false)
            if phase == .starting { phase = .ready }
            return false
        }
        diag.route(session)
        unmuteInput()
        if candidate == .voiceChat {
            let take = try VoiceEngineTake(url: url, settings: Self.settings, maxDuration: Self.maxDuration) { [weak self] in
                Task { @MainActor in self?.reachedCap(url) }
            }
            diag.engine(take)
            try take.start()
            diag.set("rec", true)
            self.take = take
        } else {
            let recorder = try AVAudioRecorder(url: url, settings: Self.settings)
            recorder.delegate = self
            recorder.isMeteringEnabled = true
            let prepared = recorder.prepareToRecord()
            diag.prepared(recorder, ok: prepared)
            let recording = recorder.record(forDuration: Self.maxDuration)
            diag.set("rec", recording)
            guard recording else { throw VoiceDiag.Failure.notRecording }
            self.recorder = recorder
        }
        observe(session)
        return true
    }

    private func reachedCap(_ url: URL) {
        guard case .recording(let since) = phase, file == url else { return }
        let elapsed = min(Self.maxDuration, Date().timeIntervalSince(since))
        diag.ended("cap", duration: elapsed, check: check)
        stopRecorder()
        phase = .finished(url, elapsed)
    }

    private func unmuteInput() {
        let app = AVAudioApplication.shared
        diag.set("mute", app.isInputMuted)
        guard app.isInputMuted else { return }
        do {
            try app.setInputMuted(false)
            diag.set("unmute", app.isInputMuted ? "still" : "ok")
        } catch {
            diag.set("unmute", VoiceDiag.code(error))
        }
    }

    func recentLevels(_ count: Int) -> [Double] { Array(levels.suffix(count)) }

    /// Called by the recording view's timeline (four times a second, only when it is on screen).
    func sample() {
        let power: Float
        let peak: Float
        if let recorder, recorder.isRecording {
            recorder.updateMeters()
            power = recorder.averagePower(forChannel: 0)
            peak = recorder.peakPower(forChannel: 0)
        } else if let take {
            guard take.isRunning else {
                stopAndKeep(reason: "eng")
                return
            }
            (power, peak) = take.read()
        } else {
            #if DEBUG
            if isRecording { levels.append(Double.random(in: 0.2...0.8)) }
            #endif
            return
        }
        levels.append(Double(max(0, min(1, (power + 50) / 50))))
        let verdict = check.add(average: power, peak: peak)
        if (verdict == .dead) != micLooksDead { micLooksDead = verdict == .dead }
        if verdict == .live, UserDefaults.standard.string(forKey: Self.setupKey) != setup.rawValue {
            UserDefaults.standard.set(setup.rawValue, forKey: Self.setupKey)
        }
    }

    func finish() -> (file: URL, duration: Double, levels: [Double], diag: String?)? {
        var result: (URL, Double)?
        switch phase {
        case .recording(let since):
            let elapsed = min(Self.maxDuration, Date().timeIntervalSince(since))
            diag.ended("send", duration: elapsed, check: check)
            stopRecorder()
            #if DEBUG
            if recorder == nil, let file, !FileManager.default.fileExists(atPath: file.path) { Self.writeTestTone(to: file, seconds: max(1, elapsed)) }
            #endif
            if let file { result = (file, elapsed) }
        case .finished(let url, let duration):
            result = (url, duration)
        default:
            break
        }
        stopRecorder()
        // The file is the caller's now: a later discard mustn't delete it.
        file = nil
        micLooksDead = false
        phase = .idle
        guard let result, (try? result.0.checkResourceIsReachable()) == true else { return nil }
        return (result.0, result.1, Self.resample(levels, to: 120), diag.json())
    }

    func scenePhaseChanged(to newPhase: ScenePhase) {
        scene = newPhase
        if newPhase == .background { micJustAllowed = false }
        guard case .recording(let since) = phase else { return }
        diag.scene(newPhase, at: Date().timeIntervalSince(since))
        // external: with the `audio` background mode a recording keeps running in the background, and watchOS treats
        // an audio-recording app like the frontmost app until the session ends; a glyph on the watch face returns to it.
        // https://developer.apple.com/documentation/watchkit/taking-advantage-of-frontmost-app-state
        if newPhase != .active { check.missedReadings() }
    }

    func discard() {
        stopRecorder()
        if let file { try? FileManager.default.removeItem(at: file) }
        file = nil
        micLooksDead = false
        phase = .idle
    }

    private func stopAndKeep(reason: String) {
        guard case .recording(let since) = phase, let file else { return }
        let elapsed = min(Self.maxDuration, Date().timeIntervalSince(since))
        diag.ended(reason, duration: elapsed, check: check)
        stopRecorder()
        #if DEBUG
        if !FileManager.default.fileExists(atPath: file.path) { Self.writeTestTone(to: file, seconds: max(1, elapsed)) }
        #endif
        phase = .finished(file, elapsed)
    }

    private func stopRecorder() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        // external: stop() calls audioRecorderDidFinishRecording too, which would otherwise land on the next take (Try
        // again starts it straight after) and end it.
        recorder?.delegate = nil
        recorder?.stop()
        recorder = nil
        if let take {
            take.stop()
            if take.errors > 0 { diag.set("werr", take.errors) }
        }
        take = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func observe(_ session: AVAudioSession) {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
                let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let reason = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
                let began = type == AVAudioSession.InterruptionType.began.rawValue
                Task { @MainActor in
                    self?.diag.event(began ? "int\(reason.map(String.init) ?? "")" : "int-end")
                    if began { self?.stopAndKeep(reason: "int") }
                }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
                let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
                let input = AVAudioSession.sharedInstance().currentRoute.inputs.first?.portType.rawValue ?? "none"
                Task { @MainActor in self?.diag.event("rt\(reason):\(input)") }
            },
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: take?.engine, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let take = self.take else { return }
                    self.diag.event(take.isRunning ? "eng" : "eng-stop")
                    if !take.isRunning { self.stopAndKeep(reason: "eng") }
                }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.diag.event("reset")
                    self?.stopAndKeep(reason: "reset")
                }
            },
        ]
        if #available(watchOS 27.0, *) {
            observers.append(center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: session, queue: .main) { [weak self] note in
                let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
                let source = context?.source.rawValue ?? 0
                let bySystem = context?.source == .system
                Task { @MainActor in
                    self?.diag.event("off\(source)")
                    if bySystem { self?.stopAndKeep(reason: "off") }
                }
            })
        }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let finishedFile = recorder.url.lastPathComponent
        Task { @MainActor in
            // The two-minute cap: keep it for Send.
            guard case .recording(let since) = self.phase, let file = self.file, file.lastPathComponent == finishedFile else { return }
            let elapsed = min(Self.maxDuration, Date().timeIntervalSince(since))
            self.diag.ended(flag ? "cap" : "fail", duration: elapsed, check: self.check)
            self.stopRecorder()
            self.phase = flag ? .finished(file, elapsed) : .failed("Recording stopped.")
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        let code = (error as NSError?)?.code ?? 0
        Task { @MainActor in self.diag.event("enc\(code)") }
    }

    static func resample(_ values: [Double], to count: Int) -> [Double] {
        guard values.count > count, count > 0 else { return values }
        let step = Double(values.count) / Double(count)
        return (0..<count).map { i in
            let slice = values[Int(Double(i) * step)..<min(values.count, Int(Double(i + 1) * step))]
            return slice.max() ?? 0
        }
    }

    #if DEBUG
    /// A quiet 440 Hz tone as AAC, standing in for the microphone in simulators.
    static func writeTestTone(to url: URL, seconds: Double) {
        guard let output = try? AVAudioFile(forWriting: url, settings: settings) else { return }
        let format = output.processingFormat
        let frames = AVAudioFrameCount(format.sampleRate * seconds)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames), let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = frames
        for i in 0..<Int(frames) {
            channel[i] = 0.2 * sinf(2 * .pi * 440 * Float(i) / Float(format.sampleRate))
        }
        try? output.write(from: buffer)
        output.close()
    }
    #endif
}

struct VoiceDiag {
    enum Failure: Error {
        case notActivated
        case notRecording
        case noFormat
    }

    static let limit = 1500
    // external: watchOS has no input gain, preferred sample rate, input data sources or preferred input
    // (setPreferredInput), so "pin" only records the input route.
    private var fields: [String: Any] = ["v": 1, "na": "gain,psr,ds,pref"]
    private var phases: [String] = []
    private var events: [String] = []

    mutating func set(_ key: String, _ value: Any) { fields[key] = value }

    mutating func started(attempt: Int, setup: VoiceSetup, permission: AVAudioApplication.recordPermission,
                          askedForMic: Bool, scene: ScenePhase) {
        fields["dev"] = Self.model
        fields["os"] = WKInterfaceDevice.current().systemVersion
        fields["b"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
        fields["vs"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
        fields["att"] = attempt
        fields["cfg"] = setup.rawValue
        fields["perm"] = Self.name(permission)
        if askedForMic { fields["ask"] = 1 }
        fields["app"] = Self.name(WKApplication.shared().applicationState)
        fields["scene"] = Self.name(scene)
    }

    mutating func configured(_ session: AVAudioSession) {
        fields["cat"] = session.category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: "")
        fields["mode"] = session.mode.rawValue.replacingOccurrences(of: "AVAudioSessionMode", with: "")
        fields["pol"] = session.routeSharingPolicy.rawValue
        fields["opts"] = session.categoryOptions.rawValue
    }

    mutating func route(_ session: AVAudioSession) {
        fields["sr"] = Int(session.sampleRate)
        fields["inCh"] = session.inputNumberOfChannels
        fields["inAvail"] = session.isInputAvailable
        fields["io"] = Int((session.ioBufferDuration * 1_000_000).rounded())
        fields["in"] = session.currentRoute.inputs.map(Self.port)
        fields["out"] = session.currentRoute.outputs.map(Self.port)
        fields["pin"] = session.currentRoute.inputs.first?.portType.rawValue ?? "none"
        fields["avail"] = (session.availableInputs ?? []).map(\.portType.rawValue)
        fields["oth"] = session.isOtherAudioPlaying
        fields["sil"] = session.secondaryAudioShouldBeSilencedHint
    }

    mutating func prepared(_ recorder: AVAudioRecorder, ok: Bool) {
        fields["prep"] = ok
        let format = recorder.format.streamDescription.pointee
        fields["fmt"] = [Int(format.mSampleRate), Int(format.mChannelsPerFrame), Int(format.mFormatID)]
        let settings = recorder.settings
        fields["set"] = [settings[AVSampleRateKey] as? Int ?? -1, settings[AVNumberOfChannelsKey] as? Int ?? -1,
                         settings[AVEncoderBitRateKey] as? Int ?? -1]
    }

    mutating func engine(_ take: VoiceEngineTake) {
        fields["vp"] = take.voiceProcessing
        fields["agc"] = take.gainControl
        let input = take.inputFormat
        fields["fmt"] = [Int(input.sampleRate), Int(input.channelCount), Int(input.streamDescription.pointee.mFormatID)]
        fields["set"] = [Int(take.fileFormat.sampleRate), Int(take.fileFormat.channelCount), -1]
    }

    mutating func failed(_ error: Error) { fields["err"] = Self.code(error) }

    static func code(_ error: Error) -> String {
        let error = error as NSError
        return "\(error.domain.suffix(24)):\(error.code)"
    }

    var brief: String {
        let db = fields["db"] as? [Int] ?? []
        let level: String? = db.count > 3 ? "\(db[2])/\(db[3])" : nil
        let parts: [Any?] = [fields["cfg"], fields["end"] ?? fields["err"], fields["mic"], level]
        return parts.map { $0.map { "\($0)" } ?? "-" }.joined(separator: ":")
    }

    mutating func scene(_ phase: ScenePhase, at elapsed: TimeInterval) { phases.append("\(Self.name(phase))@\(Int(elapsed))") }

    mutating func event(_ event: String) { events.append(event) }

    mutating func ended(_ reason: String, duration: TimeInterval, check: MicCheck) {
        guard fields["end"] == nil else { return }
        fields["end"] = reason
        fields["dur"] = String(format: "%.1f", duration)
        fields["db"] = [Int(check.minAverage.rounded()), Int(check.maxAverage.rounded()), Int(check.meanAverage.rounded()),
                        Int(check.maxPeak.rounded()), check.count]
        fields["mic"] = "\(check.verdict)"
        fields["trace"] = check.trace
    }

    func json() -> String {
        var events = events
        var phases = phases
        var fields = fields
        while true {
            if !phases.isEmpty { fields["ph"] = phases }
            if !events.isEmpty { fields["ev"] = events }
            // external: JSONSerialization raises an exception, rather than throwing, on a value it can't write.
            guard JSONSerialization.isValidJSONObject(fields) else { return #"{"v":1,"bad":1}"# }
            if let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
               let text = String(data: data, encoding: .utf8), text.count <= Self.limit { return text }
            if events.count > 1 { events.removeFirst(events.count / 2) }
            else if phases.count > 1 { phases.removeFirst(phases.count / 2) }
            else if fields["in"] != nil || fields["out"] != nil || fields["avail"] != nil {
                fields["in"] = nil
                fields["out"] = nil
                fields["avail"] = nil
            } else if let trace = fields["trace"] as? [Int], trace.count > 10 { fields["trace"] = Array(trace.prefix(trace.count / 2)) }
            else { return #"{"v":1,"cut":1}"# }
        }
    }

    private static func port(_ port: AVAudioSessionPortDescription) -> [Any] {
        let builtIn: Set<AVAudioSession.Port> = [.builtInMic, .builtInSpeaker, .builtInReceiver]
        var description: [Any] = [port.portType.rawValue, port.channels?.count ?? -1]
        if builtIn.contains(port.portType) { description.append(String(port.portName.prefix(24))) }
        return description
    }

    private static var model: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static func name(_ permission: AVAudioApplication.recordPermission) -> String {
        switch permission {
        case .granted: "granted"
        case .denied: "denied"
        case .undetermined: "undetermined"
        @unknown default: "other"
        }
    }

    private static func name(_ phase: ScenePhase) -> String {
        switch phase {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "other"
        }
    }

    private static func name(_ state: WKApplicationState) -> String {
        switch state {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "other"
        }
    }
}
