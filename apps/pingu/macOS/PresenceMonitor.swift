import AppKit
import CoreGraphics
import os

@MainActor
final class PresenceMonitor {
    /// All the thresholds, in one place (seconds).
    enum Limits {
        /// No input for this long counts as away.
        static let idle: TimeInterval = 300
        /// How often the state is re-evaluated (also on every sleep, lock and session event).
        static let tick: TimeInterval = 15
        /// How often `active` is repeated while active.
        static let heartbeat: TimeInterval = 60
        /// Ticks land a hair either side of the heartbeat; send when this close.
        static let heartbeatSlack: TimeInterval = 2
        /// How long quitting waits for the final `away`.
        static let quitWait: TimeInterval = 1
        /// After a 404 that isn't "unknown device" (an older server without /api/presence), never try again
        /// sooner than this, whatever else happens (a server URL change excepted).
        static let oldServerBackoff: TimeInterval = 15 * 60
    }

    static let disabledKey = "PinguPresenceDisabled"
    private static var isDisabled: Bool { UserDefaults.standard.bool(forKey: disabledKey) }

    /// The server's 404 text for a token it doesn't know as a macOS device. Any other 404 (the generic
    /// `{"error":"not found"}` of a server older than the presence endpoint) means presence isn't supported.
    static let unknownDeviceMessage = "not a registered macos device"

    enum AwayReason: String {
        case asleep, screensAsleep = "screens-asleep", locked, session, idle
    }

    private enum Sent: String { case active, away }

    private let store: AppStore
    private let log = Logger(subsystem: PinguDefaults.bundleID, category: "presence")
    private var timer: Timer?
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private var started = false

    // Tracked from notifications (a tick re-reads the real lock state, so a missed event can't stick).
    private var systemAsleep = false
    private var screensAsleep = false
    private var lockedByNotification = false

    /// What the server was last told. nil: nothing yet, or reporting is being restarted.
    private var announced: Sent?
    private var lastActiveSentAt: Date?
    /// The last state written to the log, so re-registering doesn't log `active` twice.
    private var lastLogged: Sent?
    private var reregistering = false
    /// The server has no presence endpoint (a 404 that isn't "unknown device"): send nothing until something
    /// suggests it changed (SSE reconnect, server URL change, push status change).
    private var pausedUntilSignal = false
    private var lastBlockedAt: Date?
    private var blocked: Bool {
        if pausedUntilSignal { return true }
        if let lastBlockedAt, Date().timeIntervalSince(lastBlockedAt) < Limits.oldServerBackoff { return true }
        return false
    }
    /// Sends run one after another so an `away` can never overtake the `active` before it.
    private var queue: Task<Void, Never>?

    init(store: AppStore) {
        self.store = store
    }

    func start() {
        guard !started else { return }
        started = true
        store.pushStatusDidChange = { [weak self] in
            MainActor.assumeIsolated { self?.pushStatusChanged() }
        }
        store.beforeUnregister = { [weak self] token in
            await self?.sendAwayBeforeUnregister(token: token)
        }
        store.beforeServerChange = { [weak self] oldAPI, token in
            await self?.sendAwayToOldServer(api: oldAPI, token: token)
        }
        store.serverDidChange = { [weak self] in
            MainActor.assumeIsolated { self?.serverChanged() }
        }
        store.streamDidConnect = { [weak self] in
            MainActor.assumeIsolated { self?.signalMaybeChanged() }
        }

        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        func observe(_ center: NotificationCenter, _ name: Notification.Name, _ change: @escaping @MainActor (PresenceMonitor) -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    change(self)
                    self.evaluate(fromEvent: true)
                }
            }
            observers.append((center, token))
        }
        observe(workspace, NSWorkspace.willSleepNotification) { $0.systemAsleep = true }
        observe(workspace, NSWorkspace.didWakeNotification) { $0.systemAsleep = false }
        observe(workspace, NSWorkspace.screensDidSleepNotification) { $0.screensAsleep = true }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { $0.screensAsleep = false }
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { _ in }
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { _ in }
        observe(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.lockedByNotification = true }
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked")) { $0.lockedByNotification = false }

        let timer = Timer(timeInterval: Limits.tick, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.evaluate(fromEvent: false) }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        evaluate(fromEvent: false)
    }

    /// Quitting: say `away` once, waiting at most `Limits.quitWait` seconds so quitting never feels slow.
    func stopForQuit() {
        timer?.invalidate()
        timer = nil
        guard started else { return }
        started = false
        for (center, token) in observers { center.removeObserver(token) }
        observers = []
        queue?.cancel()
        // Always say `away` on quit, whatever we think the server was told; a bounded wait keeps quitting quick.
        // (Not when reporting is disabled and never started, or the server has no presence endpoint.)
        if let token = store.presenceToken, !(Self.isDisabled && announced != .active), !blocked {
            announced = .away
            store.sendPresenceBlocking(token: token, state: Sent.away.rawValue, timeout: Limits.quitWait)
            log.info("presence away (quit)")
        }
    }

    // MARK: State

    /// nil when active, otherwise why not.
    private func awayReason(fromEvent: Bool) -> AwayReason? {
        #if DEBUG
        if let fake = UserDefaults.standard.string(forKey: "PinguPresenceFake") {
            switch fake {
            case "active": return nil
            case "idle": return .idle
            case "locked": return .locked
            default: break
            }
        }
        #endif
        // No session dictionary: can't tell, so count as away.
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return .session }
        let locked = (session["CGSSessionScreenIsLocked"] as? Bool) ?? ((session["CGSSessionScreenIsLocked"] as? Int).map { $0 != 0 } ?? false)
        // A tick trusts the system's own answer; an event may arrive before the dictionary catches up.
        if !fromEvent { lockedByNotification = locked }
        let onConsole = (session["kCGSSessionOnConsoleKey"] as? Bool) ?? ((session["kCGSSessionOnConsoleKey"] as? Int).map { $0 != 0 } ?? true)
        if systemAsleep { return .asleep }
        if screensAsleep { return .screensAsleep }
        if locked || lockedByNotification { return .locked }
        if !onConsole { return .session }
        if Self.secondsSinceInput() >= Limits.idle { return .idle }
        return nil
    }

    /// Seconds since the last keyboard, mouse or trackpad event (kCGAnyInputEventType).
    static func secondsSinceInput() -> TimeInterval {
        // Fail towards away: if the any-input event type can't be built, report "idle for ever".
        guard let anyInput = CGEventType(rawValue: ~0) else { return .infinity }
        return CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInput)
    }

    private func evaluate(fromEvent: Bool) {
        guard started else { return }
        // Nothing is reported unless the server holds this device (or the debug token override is set).
        guard store.presenceToken != nil else { return }
        if Self.isDisabled {
            // Say `away` once if we had said `active`, then report nothing.
            if announced == .active { enqueue(.away, reason: "disabled") }
            return
        }
        if blocked { return }
        let reason = awayReason(fromEvent: fromEvent)
        if let reason {
            guard announced != .away else { return }
            enqueue(.away, reason: reason.rawValue)
        } else {
            let due = lastActiveSentAt.map { Date().timeIntervalSince($0) >= Limits.heartbeat - Limits.heartbeatSlack } ?? true
            guard announced != .active || due else { return }
            enqueue(.active, reason: nil)
        }
    }

    /// Something suggests the server may have changed (SSE reconnect, push status change): allow a retry, still
    /// subject to the backoff after an old-server 404.
    private func signalMaybeChanged() {
        guard started, !reregistering else { return }
        pausedUntilSignal = false
        evaluate(fromEvent: true)
    }

    /// The server URL changed: a different server, so forget everything learned about the old one.
    private func serverChanged() {
        guard started else { return }
        pausedUntilSignal = false
        lastBlockedAt = nil
        announced = nil
        lastActiveSentAt = nil
        evaluate(fromEvent: true)
    }

    /// The server URL is about to change: tell the old server we're away.
    private func sendAwayToOldServer(api: APIClient, token: String) async {
        guard started, announced == .active, !blocked else { return }
        let before = queue
        await before?.value
        do {
            try await api.presence(token: token, state: Sent.away.rawValue)
            log.info("presence away (server-change)")
        } catch {
            // Best effort.
        }
    }

    private func pushStatusChanged() {
        guard started, !reregistering else { return }
        pausedUntilSignal = false
        // Becoming registered (first time, or again after notifications were off or the server changed):
        // report at once rather than waiting for the next tick.
        if store.pushActive {
            announced = nil
            evaluate(fromEvent: true)
        }
    }

    // MARK: Sending

    private func enqueue(_ state: Sent, reason: String?) {
        let previous = announced
        announced = state
        if state == .active { lastActiveSentAt = Date() }
        let before = queue
        queue = Task { [weak self] in
            await before?.value
            guard let self else { return }
            let sent = await self.deliver(state)
            if sent {
                // Only the transitions are worth a line; heartbeats stay quiet.
                if self.lastLogged != state {
                    self.lastLogged = state
                    self.log.info("presence \(state.rawValue, privacy: .public)\(reason.map { " (\($0))" } ?? "", privacy: .public)")
                }
            } else if self.announced == state {
                // Network trouble: forget it so the next tick tries again.
                self.announced = previous == state ? nil : previous
                if state == .active { self.lastActiveSentAt = nil }
            }
        }
    }

    /// One report; a 404 means the server doesn't know the token, so register it and try once more.
    private func deliver(_ state: Sent) async -> Bool {
        guard let token = store.presenceToken else { return false }
        do {
            try await store.sendPresence(token: token, state: state.rawValue)
            return true
        } catch let error as APIError where error.status == 404 {
            // Only the server's own "unknown device" 404 means "register and retry"; a generic 404 is an older server.
            guard error.message.contains(Self.unknownDeviceMessage) else {
                block("server has no presence endpoint")
                return false
            }
            reregistering = true
            await store.registerDevice()
            reregistering = false
            guard let token = store.presenceToken else { return false }
            do {
                try await store.sendPresence(token: token, state: state.rawValue)
                return true
            } catch {
                // Still refused after registering: don't loop.
                if (error as? APIError)?.status == 404 { block("device still unknown after registering") }
                return false
            }
        } catch {
            return false
        }
    }

    /// Stop sending (logging once) until a signal or the backoff allows a retry.
    private func block(_ why: String) {
        pausedUntilSignal = true
        lastBlockedAt = Date()
        log.info("presence paused (\(why, privacy: .public))")
    }

    /// Notifications are being switched off: the server is about to forget this device, so say `away` first.
    private func sendAwayBeforeUnregister(token: String) async {
        guard started, announced == .active else { return }
        announced = .away
        let before = queue
        await before?.value
        do {
            try await store.sendPresence(token: token, state: Sent.away.rawValue)
            log.info("presence away (notifications-off)")
        } catch {
            // Best effort: the server drops the device right after anyway.
        }
    }
}
