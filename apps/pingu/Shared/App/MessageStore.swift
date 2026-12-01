import Foundation
import Observation

/// One observable list per thread, so text streaming into one thread only re-renders that
/// thread's chat, not every open view that touches messages.
@Observable
@MainActor
final class ThreadMessages {
    var items: [ChatMessage] = []
    var hasOlder = false
    var loadingOlder = false
    var fromCache = false
    @ObservationIgnored var olderPageAt: ContinuousClock.Instant?
    @ObservationIgnored var olderFailedAt: ContinuousClock.Instant?
    @ObservationIgnored var dropOlder = false
    @ObservationIgnored var cachedIDs: Set<String> = []
    @ObservationIgnored var heldMessages: [String: ChatMessage] = [:]

    static let olderRetryDelay: Duration = .seconds(15)

    var olderBackingOff: Bool {
        olderFailedAt.map { ContinuousClock.now - $0 < Self.olderRetryDelay } ?? false
    }
    /// False until the store has messages for this thread (from a load or the event stream).
    @ObservationIgnored var isPresent = false
}

@MainActor
final class MessageStore {
    private var lists: [String: ThreadMessages] = [:]

    func list(_ threadID: String) -> ThreadMessages {
        if let existing = lists[threadID] { return existing }
        let created = ThreadMessages()
        lists[threadID] = created
        return created
    }

    subscript(threadID: String) -> [ChatMessage]? {
        get {
            guard let list = lists[threadID], list.isPresent else { return nil }
            return list.items
        }
        set {
            if let newValue = newValue?.filter({ !$0.isBareNoReply }) {
                let target = list(threadID)
                target.isPresent = true
                if target.items != newValue { target.items = newValue }
            } else if let existing = lists[threadID] {
                existing.isPresent = false
                if !existing.items.isEmpty { existing.items = [] }
                if existing.hasOlder { existing.hasOlder = false }
                if existing.loadingOlder { existing.loadingOlder = false }
                if existing.fromCache { existing.fromCache = false }
                existing.olderFailedAt = nil
                existing.dropOlder = false
                existing.cachedIDs = []
                existing.heldMessages = [:]
            }
        }
    }

    subscript(threadID: String, default defaultValue: [ChatMessage]) -> [ChatMessage] {
        get { self[threadID] ?? defaultValue }
        set { self[threadID] = newValue }
    }

    func removeAll() {
        for threadID in Array(lists.keys) { self[threadID] = nil }
    }
}
