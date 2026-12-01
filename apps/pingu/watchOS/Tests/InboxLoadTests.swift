import Foundation

/// Logic checks for InboxLoad: a plain program, no XCTest. Prints PASS/FAIL per check and exits non-zero on a failure.
@main
struct InboxLoadTests {
    nonisolated(unsafe) static var failures = 0

    static func check(_ name: String, _ condition: Bool) {
        print(condition ? "PASS \(name)" : "FAIL \(name)")
        if !condition { failures += 1 }
    }

    static func main() {
        // (a) Activation finishes after the first request.
        do {
            var load = InboxLoad()
            check("a: request before activation does not fetch", !load.request())
            check("a: empty state is connecting", load.emptyState(companionInstalled: true, error: nil) == .connecting)
            check("a: activated reachable fetches", load.activated(reachable: true))
            check("a: empty state is loading", load.emptyState(companionInstalled: true, error: nil) == .loading)
            load.fetchSucceeded()
            check("a: nothing owed afterwards", !load.isOwed && !load.isFetching)
        }

        // (b) Reachability arrives after activation.
        do {
            var load = InboxLoad()
            _ = load.request()
            check("b: activated unreachable does not fetch", !load.activated(reachable: false))
            check("b: empty state is waitingForPhone", load.emptyState(companionInstalled: true, error: nil) == .waitingForPhone)
            check("b: reachable fetches", load.reachabilityChanged(true, hasSummary: false))
            check("b: reachable again mid-fetch does not fetch twice", !load.reachabilityChanged(true, hasSummary: false))
            load.fetchSucceeded()
            check("b: reachable once the fetch has landed does not fetch", !load.reachabilityChanged(true, hasSummary: true))
        }

        // (c) The iPhone never becomes reachable.
        do {
            var load = InboxLoad()
            _ = load.request()
            check("c: no fetch", !load.activated(reachable: false))
            check("c: waitingForPhone", load.emptyState(companionInstalled: true, error: nil) == .waitingForPhone)
            check("c: installIPhoneApp when the companion is missing", load.emptyState(companionInstalled: false, error: nil) == .installIPhoneApp)
            check("c: pull to refresh still does not fetch", !load.request())
            check("c: still waitingForPhone", load.emptyState(companionInstalled: true, error: "old") == .waitingForPhone)
        }

        // (d) A fetch fails with "not reachable".
        do {
            var load = InboxLoad()
            _ = load.request()
            check("d: starts", load.activated(reachable: true))
            load.fetchFailed(unreachable: true, reachable: false)
            check("d: owed after notReachable", load.isOwed)
            check("d: waitingForPhone", load.emptyState(companionInstalled: true, error: "iPhone not reachable") == .waitingForPhone)
            check("d: reachable again fetches", load.reachabilityChanged(true, hasSummary: true))
            load.fetchSucceeded()
            check("d: owed cleared", !load.isOwed)
        }

        // A fetch that fails for another reason is shown, not retried by itself.
        do {
            var load = InboxLoad()
            _ = load.request()
            _ = load.activated(reachable: true)
            load.fetchFailed(unreachable: false, reachable: true)
            check("error: not owed", !load.isOwed)
            check("error: shown", load.emptyState(companionInstalled: true, error: "iPhone didn't answer in time") == .error("iPhone didn't answer in time"))
            check("error: pull to try again fetches", load.request())
        }

        // (e) A summary is on screen and reachability flaps.
        do {
            var load = InboxLoad()
            _ = load.request()
            _ = load.activated(reachable: true)
            load.fetchSucceeded()
            check("e: drop does not fetch", !load.reachabilityChanged(false, hasSummary: true))
            check("e: return does not fetch", !load.reachabilityChanged(true, hasSummary: true))
            check("e: flap does not fetch", !load.reachabilityChanged(false, hasSummary: true) && !load.reachabilityChanged(true, hasSummary: true))
            check("e: a real request fetches", load.request())
            load.fetchSucceeded()
            // Asked for while away: owed, so it runs on return even with a summary.
            _ = load.reachabilityChanged(false, hasSummary: true)
            check("e: request while away does not fetch", !load.request())
            check("e: owed fetch runs on return", load.reachabilityChanged(true, hasSummary: true))
        }

        // (f) Never two fetches at once.
        do {
            var load = InboxLoad()
            _ = load.request()
            check("f: first fetch", load.activated(reachable: true))
            check("f: request mid-fetch is dropped", !load.request())
            check("f: reachability mid-fetch is dropped", !load.reachabilityChanged(true, hasSummary: false))
            check("f: activation again mid-fetch is dropped", !load.activated(reachable: true))
            load.fetchSucceeded()
            check("f: nothing left owed", !load.isOwed)
        }

        // The phone drops mid-fetch and comes back with no summary yet.
        do {
            var load = InboxLoad()
            _ = load.request()
            _ = load.activated(reachable: true)
            _ = load.reachabilityChanged(false, hasSummary: false)
            load.fetchFailed(unreachable: true, reachable: false)
            check("drop: fetches once on return", load.reachabilityChanged(true, hasSummary: false))
        }

        // "Not reachable" while the session still says reachable (a callback dropped mid-fetch): shows the error, not
        // "waiting", and doesn't retry by itself.
        do {
            var load = InboxLoad()
            _ = load.request()
            _ = load.activated(reachable: true)
            load.fetchFailed(unreachable: true, reachable: true)
            check("flap: error shown, not waiting", load.emptyState(companionInstalled: true, error: "iPhone not reachable") == .error("iPhone not reachable"))
            check("flap: pull to try again fetches", load.request())
        }

        // A reachability callback never came: pull to refresh reads the session live and fetches.
        do {
            var load = InboxLoad()
            _ = load.request()
            _ = load.activated(reachable: false)
            load.sync(reachable: true)
            check("sync: pull to refresh with the iPhone actually reachable fetches", load.request())
        }

        print(failures == 0 ? "All checks passed" : "\(failures) check(s) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
