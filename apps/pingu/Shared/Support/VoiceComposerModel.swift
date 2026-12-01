import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

/// Everything the composer needs to record a voice note, the WhatsApp way: what the microphone button is doing
/// (held, locked, in review, being thrown away), where the finger is, and the recorder underneath.
/// The views only draw this and forward touches; the rules for cancelling, locking and too-short presses live here.
@Observable
@MainActor
final class VoiceComposerModel {
    enum Mode: Equatable {
        case idle
        /// The finger is down on the mic: recording, and it will send on release.
        case holding
        /// Recording with no finger down (slid up to lock, or clicked on the Mac).
        case locked
        /// Paused: play it back, scrub it, resume it, send it or bin it.
        case review
        /// The bin animation after a cancel.
        case cancelling
        /// The note is being closed off and handed to the composer. Not idle: the audio session must stay up until
        /// the recorder has finished, because deactivating it stops the recorder.
        case sending
    }

    /// What `takeClip()` came back with.
    enum TakeResult {
        case clip(VoiceClip)
        /// Binned (or the composer went away) while the note was being closed off: say nothing.
        case cancelled
        /// Nothing to send; the message says why. The recording is kept when it can still be sent after a retry.
        case failed(String)
    }

    enum Notice { case denied, startFailed }

    /// Slide this far left to cancel, in points.
    nonisolated static let cancelDistance: CGFloat = 120
    /// Slide this far up to lock.
    nonisolated static let lockDistance: CGFloat = 80
    /// A press shorter than this sends nothing and shows the tooltip.
    nonisolated static let shortPress: TimeInterval = 0.5
    nonisolated static let cancelDuration: TimeInterval = 1.1

    /// The model of the composer on screen, for the debug hooks.
    static weak var current: VoiceComposerModel?

    let recorder = VoiceRecorder()
    /// Called when a recording starts (not on resume), so the server can warm up its transcriber.
    var onStart: (() -> Void)?
    private(set) var mode: Mode = .idle {
        didSet {
            #if os(iOS)
            VoiceAudioSession.recordingActive = mode != .idle && mode != .cancelling
            if mode == .idle { VoiceAudioSession.deactivate() }
            #endif
        }
    }
    /// How far the finger has moved from where it touched, along the axis it chose.
    private(set) var drag: CGSize = .zero
    private(set) var lockPillShown = false
    private(set) var tooltipShown = false
    /// A line above the composer: "Microphone access is off" (with Open Settings) or "Couldn't start recording".
    private(set) var notice: Notice?
    var deniedShown: Bool { notice == .denied }
    /// When the bin animation began; nil outside it.
    private(set) var cancelStarted: Date?
    #if DEBUG
    /// Holds the bin animation at one point (0...1) for a screenshot.
    private(set) var frozenCancelProgress: Double?
    #endif

    private var pressStarted: Date?
    private var lockTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    private var cancelTask: Task<Void, Never>?
    private var axis: Axis?
    /// Bumped when a note is thrown away, so a `takeClip()` that is waiting knows it lost.
    private var discardCount = 0
    /// The player id the review uses.
    static let reviewPlayerID = "composer-review"

    init() {
        recorder.onInterrupted = { [weak self] in self?.interrupted() }
        recorder.onLimit = { [weak self] in self?.interrupted() }
    }

    var isActive: Bool { mode != .idle }
    var isRecording: Bool { recorder.state == .recording }

    /// 0...1: how far toward cancelling the finger has slid.
    var cancelProgress: Double { min(1, max(0, Double(-drag.width / Self.cancelDistance))) }
    /// 0...1: how far toward locking the finger has slid.
    var lockProgress: Double { min(1, max(0, Double(-drag.height / Self.lockDistance))) }

    // MARK: Starting

    /// Whether the microphone may be used; asks the first time, and shows the "access is off" notice when it was refused.
    /// Returns false when this press should not record.
    private func ensurePermission(then start: (() -> Void)? = nil) -> Bool {
        #if DEBUG
        // A stand-in recording file means no microphone is used, so there is nothing to ask for.
        if UserDefaults.standard.string(forKey: "PinguDebugVoiceFile") != nil { return true }
        #endif
        switch MicPermission.current {
        case .granted:
            return true
        case .denied:
            showDenied()
            return false
        case .undetermined:
            Task {
                let granted = await MicPermission.request()
                if granted { start?() } else if MicPermission.current == .denied { showDenied() }
            }
            return false
        }
    }

    /// iPhone: the finger went down on the mic.
    func pressBegan() {
        guard mode == .idle else { return }
        guard ensurePermission() else { return }
        // Nothing else may be sounding: a playing note would be recorded through the speaker.
        VoicePlayer.shared.stop()
        guard recorder.start() else {
            showNotice(.startFailed)
            return
        }
        Haptics.light()
        onStart?()
        pressStarted = Date()
        drag = .zero
        axis = nil
        mode = .holding
        lockTask?.cancel()
        lockTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled, mode == .holding { lockPillShown = true }
        }
    }

    /// iPhone: the finger moved (translation from where it touched).
    func pressMoved(_ translation: CGSize) {
        guard mode == .holding else { return }
        if axis == nil, max(abs(translation.width), abs(translation.height)) > 10 {
            axis = abs(translation.width) >= abs(translation.height) ? .horizontal : .vertical
            if axis == .vertical { lockPillShown = true }
        }
        switch axis {
        case .horizontal: drag = CGSize(width: min(0, translation.width), height: 0)
        case .vertical: drag = CGSize(width: 0, height: min(0, translation.height))
        case nil: drag = .zero
        }
        if -drag.width >= Self.cancelDistance {
            cancel(animated: true)
        } else if -drag.height >= Self.lockDistance {
            lock()
        }
    }

    /// iPhone: the finger came up. True when the note should be sent now.
    func pressEnded() -> Bool {
        defer { drag = .zero }
        guard mode == .holding else { return false }
        lockTask?.cancel()
        lockPillShown = false
        let held = Date().timeIntervalSince(pressStarted ?? Date())
        if held < Self.shortPress {
            recorder.cancel()
            mode = .idle
            showTooltip()
            return false
        }
        // Not idle yet: that would take the audio session down while the recorder is still running. `takeClip()` ends
        // the recorder first and only then resets.
        mode = .sending
        return true
    }

    /// Mac: a click on the mic starts recording, hands free.
    func clickToRecord() {
        guard mode == .idle else { return }
        guard ensurePermission(then: { [weak self] in self?.clickToRecord() }) else { return }
        VoicePlayer.shared.stop()
        guard recorder.start() else {
            showNotice(.startFailed)
            return
        }
        onStart?()
        mode = .locked
    }

    // MARK: While recording

    func lock() {
        guard mode == .holding else { return }
        Haptics.medium()
        lockTask?.cancel()
        lockPillShown = false
        drag = .zero
        mode = .locked
    }

    /// Locked: pause and go to the review.
    func pause() {
        guard mode == .locked || mode == .holding else { return }
        recorder.pause()
        lockPillShown = false
        drag = .zero
        mode = .review
    }

    /// Review: record on from the end of the note.
    func resumeRecording() {
        guard mode == .review else { return }
        VoicePlayer.shared.stop()
        if recorder.resume() { mode = .locked } else { showNotice(.startFailed) }
    }

    /// Throws the note away: the bin animation on iPhone, at once on the Mac.
    func cancel(animated: Bool) {
        guard mode != .idle, mode != .cancelling else { return }
        discardCount += 1
        lockTask?.cancel()
        lockPillShown = false
        VoicePlayer.shared.stop(id: Self.reviewPlayerID)
        recorder.cancel()
        Haptics.medium()
        guard animated else {
            reset()
            return
        }
        cancelStarted = Date()
        mode = .cancelling
        cancelTask?.cancel()
        cancelTask = Task {
            try? await Task.sleep(for: .seconds(Self.cancelDuration))
            if !Task.isCancelled { reset() }
        }
    }

    /// Ends the recording and hands back the note to send. The order matters: the recorder is stopped and its file closed
    /// (`finish()`) while the mode is still `.sending`, and only then is the composer reset to idle, which is what lets
    /// the audio session go.
    func takeClip() async -> TakeResult {
        VoicePlayer.shared.stop(id: Self.reviewPlayerID)
        let ticket = discardCount
        mode = .sending
        let clip = await recorder.finish()
        guard ticket == discardCount else {
            // Binned meanwhile: the bin owns the reset.
            if let clip { try? FileManager.default.removeItem(at: clip.file) }
            return .cancelled
        }
        if let clip {
            reset()
            return .clip(clip)
        }
        if recorder.joinFailed {
            // The pieces are still there: back to the review, whose Retry joins them again.
            mode = .review
            return .failed("Couldn't prepare the voice note. Tap Retry, or discard it.")
        }
        recorder.cancel()
        reset()
        return .failed("Nothing was recorded.")
    }

    /// The composer went away (another thread, a closed window): nothing is kept.
    func teardown() {
        discardCount += 1
        VoicePlayer.shared.stop(id: Self.reviewPlayerID)
        recorder.cancel()
        reset()
    }

    private func reset() {
        lockTask?.cancel()
        cancelTask?.cancel()
        lockPillShown = false
        drag = .zero
        axis = nil
        cancelStarted = nil
        pressStarted = nil
        #if DEBUG
        frozenCancelProgress = nil
        #endif
        mode = .idle
    }

    /// The system took the touch away while the finger was down: keep the audio and review it.
    func holdLost() { interrupted() }

    /// A call, the app leaving the screen, a lost microphone or the length limit: keep what there is and review it.
    private func interrupted() {
        guard mode == .holding || mode == .locked else { return }
        lockTask?.cancel()
        lockPillShown = false
        drag = .zero
        mode = .review
    }

    // MARK: Notices

    func showTooltip() {
        tooltipShown = true
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .milliseconds(1500))
            if !Task.isCancelled { tooltipShown = false }
        }
    }

    func showDenied() { showNotice(.denied) }

    func showNotice(_ notice: Notice) {
        self.notice = notice
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { self.notice = nil }
        }
    }

    func dismissNotice() {
        notice = nil
    }

    private enum Axis { case horizontal, vertical }

    // MARK: Debug

    #if DEBUG
    private static var debugScriptRan = false

    /// Appends a line to /tmp/pingu-voice-script.log (`-PinguDebugVoiceScript` progress).
    static func debugLog(_ line: String) {
        let url = URL(fileURLWithPath: "/tmp/pingu-voice-script.log")
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    /// `-PinguDebugVoiceScript "press,wait:1.2,move:-60:0,move:-140:0,release"`: plays touches through the same model
    /// calls the gesture makes. Steps: press, wait:<s>, move:<dx>:<dy>, release (sends if the model says so), pause,
    /// resume, send, bin, click.
    static func runDebugScript(_ script: String) {
        guard !debugScriptRan else { return }
        debugScriptRan = true
        Task { @MainActor in
            // Let the chat settle: the composer may be rebuilt once while the thread loads.
            try? await Task.sleep(for: .seconds(4))
            for step in script.split(separator: ",") {
                let parts = step.split(separator: ":").map(String.init)
                let number = { (index: Int) -> Double in Double(parts.dropFirst(index).first ?? "") ?? 0 }
                guard let model = current else { Self.debugLog("no composer for \(step)"); continue }
                Self.debugLog("step \(step) mode=\(model.mode) recorder=\(model.recorder.state) elapsed=\(model.recorder.elapsed)")
                switch parts.first ?? "" {
                case "press": model.pressBegan()
                case "click": model.clickToRecord()
                case "wait": try? await Task.sleep(for: .seconds(number(1)))
                case "move": model.pressMoved(CGSize(width: number(1), height: number(2)))
                case "release": if model.pressEnded() { NotificationCenter.default.post(name: .pinguDebugVoiceSend, object: nil) }
                case "pause": model.pause()
                case "resume": model.resumeRecording()
                case "send": NotificationCenter.default.post(name: .pinguDebugVoiceSend, object: nil)
                case "bin": model.cancel(animated: true)
                default: break
                }
            }
        }
    }

    /// `-PinguDebugVoiceState idle|recording|cancelling|locked|review|tooltip|denied`: puts the composer in a state with
    /// made-up levels and a fixed time, for screenshots.
    func applyDebugState(_ name: String) {
        let levels: [Float] = (0..<200).map { index in
            let t = Double(index)
            return Float(max(0.06, min(1, 0.4 + 0.3 * sin(t * 0.37) * sin(t * 0.11) + 0.2 * sin(t * 1.3))))
        }
        switch name {
        case "recording":
            recorder.debugSet(state: .recording, elapsed: 7, levels: levels)
            mode = .holding
            drag = CGSize(width: -34, height: 0)
            lockPillShown = true
        case "lockpill":
            recorder.debugSet(state: .recording, elapsed: 7, levels: levels)
            mode = .holding
            drag = CGSize(width: 0, height: -34)
            lockPillShown = true
        case "cancelling":
            recorder.debugSet(state: .idle, elapsed: 0, levels: [])
            frozenCancelProgress = 0.5
            mode = .cancelling
        case "locked":
            recorder.debugSet(state: .recording, elapsed: 23, levels: levels)
            mode = .locked
        case "review":
            recorder.debugSet(state: .paused, elapsed: 23, levels: levels)
            mode = .review
        case "tooltip": tooltipShown = true
        case "denied": notice = .denied
        case "startfailed": notice = .startFailed
        default: break
        }
    }
    #endif
}

#if DEBUG
extension Notification.Name {
    /// Debug hook `voicesend`: sends the note being recorded or reviewed.
    static let pinguDebugVoiceSend = Notification.Name("PinguDebugVoiceSend")
    /// Debug hook `composersend`: sends the text in the composer, as the send button does.
    static let pinguDebugComposerSend = Notification.Name("PinguDebugComposerSend")
}
#endif

/// Light feedback for the touch events on iPhone; nothing on the Mac.
enum Haptics {
    static func light() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    static func medium() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        #endif
    }
}
