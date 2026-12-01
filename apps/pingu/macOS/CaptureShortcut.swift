import AppKit
import CoreGraphics

/// Which pair of modifier keys, held together (left and right), triggers a capture. Never Shift:
/// T3 Code's capture fires on both Shifts whatever else is down.
enum CaptureKeyPair: String, CaseIterable, Identifiable, Sendable {
    case option, control

    static let key = "captureKeyPair"
    static var stored: CaptureKeyPair {
        UserDefaults.standard.string(forKey: key).flatMap(CaptureKeyPair.init(rawValue:)) ?? .option
    }

    var id: String { rawValue }
    var symbol: String { self == .option ? "⌥" : "⌃" }
    var keyName: String { self == .option ? "Option" : "Control" }
    var label: String { "Both \(keyName) keys (\(symbol) + \(symbol))" }

    // Device-specific bits of CGEventFlags (IOKit's NX_DEVICE*KEYMASK); the public masks can't tell left from right.
    var masks: (left: UInt64, right: UInt64) {
        switch self {
        case .option: (0x20, 0x40)
        case .control: (0x1, 0x2000)
        }
    }
}

/// Decides when the capture chord (the left and right keys of one modifier pair) has just been
/// pressed. Pure: feed it the modifier flags and the time, it says whether to fire.
struct ChordDetector {
    static let leftShift: UInt64 = 0x2
    static let rightShift: UInt64 = 0x4
    private static let shifts = leftShift | rightShift

    let left: UInt64
    let right: UInt64
    /// How long both keys must stay up before the chord can fire again.
    var quietPeriod: TimeInterval = 0.5
    private var armed = false
    private var quietSince: TimeInterval?

    init(pair: CaptureKeyPair = .option) {
        (left, right) = pair.masks
    }

    /// True once per press: on the sample where the second key of the pair lands, only after both
    /// have been up for `quietPeriod`, and never with a Shift down (so it can't overlap T3's
    /// Shift + Shift). Holding the pair, or letting go of one key and pressing it again, doesn't
    /// fire twice; neither does letting go of Shift while the pair is held.
    mutating func update(flags: UInt64, now: TimeInterval) -> Bool {
        if flags & (left | right) == 0 {
            let since = quietSince ?? now
            quietSince = since
            if now - since >= quietPeriod { armed = true }
            return false
        }
        quietSince = nil
        guard armed, flags & left != 0, flags & right != 0 else { return false }
        armed = false
        return flags & Self.shifts == 0
    }
}

/// The detector and the clock, only ever touched from the polling queue.
private final class ChordPoller: @unchecked Sendable {
    private var detector: ChordDetector

    init(pair: CaptureKeyPair) {
        detector = ChordDetector(pair: pair)
    }

    func sample() -> Bool {
        detector.update(flags: CGEventSource.flagsState(.combinedSessionState).rawValue, now: ProcessInfo.processInfo.systemUptime)
    }
}

/// Watches the modifier keys for the capture chord, from any app. It polls the session's key
/// state instead of listening for events, so it needs no Accessibility or Input Monitoring
/// permission. Off (no timer at all) when the setting is off.
@MainActor
final class CaptureShortcut {
    static let shared = CaptureShortcut()
    static let enabledKey = "captureShortcutEnabled"
    nonisolated private static let interval: TimeInterval = 0.05

    static var isEnabled: Bool {
        #if DEBUG
        // external: a global hot key reaches every running copy of the app, installed and Debug alike.
        guard UserDefaults.standard.bool(forKey: "PinguDebugCapture") else { return false }
        #endif
        return UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    private var timer: DispatchSourceTimer?
    private var pair: CaptureKeyPair?
    /// Without this App Nap would stretch the timer to seconds once Pingu has been in the background a while.
    private var activity: NSObjectProtocol?
    var onTrigger: @MainActor () -> Void = {}

    /// Starts, restarts or stops polling to match the settings. Safe to call whenever they may have changed.
    func apply() {
        guard Self.isEnabled else { return stop() }
        let wanted = CaptureKeyPair.stored
        if timer != nil, pair == wanted { return }
        stop()
        start(pair: wanted)
    }

    private func start(pair: CaptureKeyPair) {
        self.pair = pair
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Watching for the capture shortcut")
        let timer = Self.makeTimer(pair: pair) { [weak self] in
            Task { @MainActor in self?.onTrigger() }
        }
        timer.resume()
        self.timer = timer
    }

    /// Built outside the main actor: the handler runs on a utility queue, never on the main thread.
    nonisolated private static func makeTimer(pair: CaptureKeyPair, fire: @escaping @Sendable () -> Void) -> DispatchSourceTimer {
        let poller = ChordPoller(pair: pair)
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "\(PinguDefaults.bundleID).capture-shortcut", qos: .utility))
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(20))
        timer.setEventHandler { @Sendable in
            if poller.sample() { fire() }
        }
        return timer
    }

    private func stop() {
        timer?.cancel()
        timer = nil
        pair = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }
}
