import Foundation

/// What the menu bar commands show. The commands read only this, so SwiftUI rebuilds the menu bar when one of
/// these values changes, not on every event for a thread in the background.
struct CommandState: Equatable {
    struct BotEntry: Equatable {
        var id: String
        var name: String
    }

    /// The open thread, if a saved thread is open (not New Thread).
    var threadID: String?
    var isActive = false
    var needsYou = false
    var unread = false
    var archived = false
    /// A thread or New Thread is open, so there is a composer to type in.
    var hasComposer = false
    /// The middle column is a thread list (a bot or Archived), so there is somewhere to move
    /// and search.
    var showsThreadList = false
    /// The first six bots, for Go ▸ ⌘1–⌘6.
    var bots: [BotEntry] = []
}

// MARK: Keyboard navigation and search
extension AppStore {
    func refreshCommandState() {
        var state = CommandState()
        if let id = selectedThreadID {
            state.threadID = id
            if let thread = threads[id] {
                state.isActive = thread.status.isActive
                state.needsYou = thread.needsYou
                state.unread = thread.unread
                state.archived = thread.archived
            }
        }
        state.hasComposer = selection != nil
        switch sidebarSelection {
        case .bot, .archived: state.showsThreadList = true
        case .questions, .routines, .artifacts, nil: state.showsThreadList = false
        }
        state.bots = bots.prefix(6).map { CommandState.BotEntry(id: $0.id, name: $0.name) }
        // Observation reports every set, even of an equal value; this one is set only when something changed.
        if state != commandState { commandState = state }
    }

    var listedThreads: [ChatThread] {
        let list: [ChatThread]
        switch sidebarSelection {
        case .bot(let botID): list = threadsNeedingYouFirst(for: botID)
        case .archived: list = archivedList
        case .questions, .routines, .artifacts, nil: return []
        }
        return threadSearch.isEmpty ? list : list.filter(matchesSearch)
    }

    /// Whether a thread's title, latest preview or bot name contains the search, ignoring case and accents.
    func matchesSearch(_ thread: ChatThread) -> Bool {
        let query = threadSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return [thread.title, thread.preview ?? "", botName(thread.bot)].contains { $0.localizedStandardContains(query) }
    }

    /// Opens the thread `offset` rows from the open one in the list (⌥⌘↓ and ⌥⌘↑). With none open in the list,
    /// down opens the first and up the last. Returns false at either end.
    @discardableResult
    func selectAdjacentThread(_ offset: Int) -> Bool {
        let list = listedThreads
        guard !list.isEmpty else { return false }
        let target: Int
        if let id = selectedThreadID, let current = list.firstIndex(where: { $0.id == id }) {
            target = current + offset
        } else {
            target = offset > 0 ? 0 : list.count - 1
        }
        guard list.indices.contains(target) else { return false }
        selection = .thread(list[target].id)
        return true
    }

    @discardableResult
    func selectNextUnread() -> Bool {
        let list = listedThreads
        let current = selectedThreadID
        let start = current.flatMap { id in list.firstIndex { $0.id == id } }
        let after = start.map { Array(list[($0 + 1)...] + list[..<$0]) } ?? list
        if let next = after.first(where: { $0.hasNews && $0.id != current }) {
            selection = .thread(next.id)
            return true
        }
        let elsewhere = threads.values.filter { $0.hasNews && $0.id != current && $0.isListed }.sorted(by: Self.order)
        guard let next = elsewhere.first else { return false }
        threadSearch = ""
        openThread(next.id)
        return true
    }

    /// Marks the open thread read, or unread if it's read (⇧⌘U, as in Mail).
    func toggleReadSelected() {
        guard let id = selectedThreadID, let thread = threads[id] else { return }
        if thread.unread { markRead(id) } else { markUnread(id) }
    }

    /// Archives the open thread and opens the one below it (or above, at the end), so the keyboard can carry on
    /// through the list, as Mail does. In Archived it unarchives the thread instead, through the same store call
    /// as the context menu.
    func toggleArchiveSelected() {
        guard let id = selectedThreadID, let thread = threads[id] else { return }
        guard !thread.archived else {
            setArchived(id, false)
            return
        }
        let list = listedThreads
        var neighbour: String?
        if let index = list.firstIndex(where: { $0.id == id }) {
            neighbour = index + 1 < list.count ? list[index + 1].id : index > 0 ? list[index - 1].id : nil
        }
        setArchived(id, true)
        if let neighbour { selection = .thread(neighbour) }
    }
}
