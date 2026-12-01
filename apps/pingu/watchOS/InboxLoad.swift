import Foundation

/// The rule: a fetch that was asked for but couldn't run (session not activated, iPhone not reachable, or it failed
/// with "not reachable") is owed, and runs as soon as the session is activated and the iPhone is reachable. Nothing
/// here waits on a timer: it only reacts to the calls the store makes from WatchConnectivity callbacks and scenePhase.
struct InboxLoad: Equatable {
    private(set) var isActivated = false
    private(set) var isReachable = false
    /// A fetch was asked for and hasn't run yet.
    private(set) var isOwed = false
    /// One fetch at a time: triggers that arrive while it is in flight are dropped (it brings the latest anyway).
    private(set) var isFetching = false

    /// Pull to refresh, the first fetch, and a return from the background. True when the fetch should run now.
    mutating func request() -> Bool {
        if isFetching { return false }
        isOwed = true
        return startIfOwed()
    }

    /// The session as it is right now, without starting anything: pull to refresh reads it live, in case a
    /// reachability callback never came.
    mutating func sync(reachable: Bool) {
        isActivated = true
        isReachable = reachable
    }

    /// The session finished activating. True when an owed fetch can run now.
    mutating func activated(reachable: Bool) -> Bool {
        isActivated = true
        isReachable = reachable
        return startIfOwed()
    }

    /// The iPhone came into or out of reach. True when a fetch should run now: one is owed, or there is no summary yet.
    mutating func reachabilityChanged(_ reachable: Bool, hasSummary: Bool) -> Bool {
        isReachable = reachable
        guard reachable, isActivated, !isFetching else { return false }
        if !hasSummary { isOwed = true }
        return startIfOwed()
    }

    mutating func fetchSucceeded() {
        isFetching = false
    }

    /// A fetch that failed because the iPhone wasn't reachable is owed again; any other failure is shown, not retried.
    /// `reachable` is the session's own view now: a reachability callback may have been dropped mid-fetch, so a
    /// "not reachable" error alone doesn't mean the iPhone is away.
    mutating func fetchFailed(unreachable: Bool, reachable: Bool) {
        isFetching = false
        isReachable = reachable
        if unreachable { isOwed = true }
    }

    private mutating func startIfOwed() -> Bool {
        guard isOwed, isActivated, isReachable, !isFetching else { return false }
        isOwed = false
        isFetching = true
        return true
    }

    /// What a page shows when there is no summary yet, so the screen is never blank.
    func emptyState(companionInstalled: Bool, error: String?) -> InboxEmptyState {
        if !isActivated { return .connecting }
        if isFetching { return .loading }
        if !isReachable { return companionInstalled ? .waitingForPhone : .installIPhoneApp }
        if let error { return .error(error) }
        return .loading
    }
}

enum InboxEmptyState: Equatable {
    /// The session isn't activated yet.
    case connecting
    /// A fetch is running (or about to).
    case loading
    /// The iPhone isn't reachable: the pages load by themselves when it is.
    case waitingForPhone
    /// The iPhone app isn't installed or hasn't connected yet.
    case installIPhoneApp
    /// The last fetch failed with this message.
    case error(String)
}
