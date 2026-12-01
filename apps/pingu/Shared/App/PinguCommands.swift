import SwiftUI

/// The menu bar. It reads only `store.commandState`, so SwiftUI rebuilds it when something the menus show changes
/// (the open thread, its state, the sidebar item, the bots), not on every event for a thread in the background.
/// The actions read the store when they run.
struct PinguCommands: Commands {
    let store: AppStore
    #if DEBUG
    /// How many times SwiftUI has rebuilt the menu bar commands (the Mac `navstate` hook reports it).
    nonisolated(unsafe) static var debugBodyCount = 0
    #endif

    var body: some Commands {
        #if DEBUG
        let _ = Self.debugBodyCount += 1
        #endif
        let state = store.commandState
        CommandGroup(replacing: .newItem) {
            Button("New Thread") { store.startNewThread() }
                .keyboardShortcut("n")
        }
        #if os(macOS)
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Find Threads…") { store.searchFocusRequest += 1 }
                .keyboardShortcut("f")
                .disabled(!state.showsThreadList)
        }
        CommandGroup(after: .sidebar) {
            Button(SidebarMetrics.shared.isNarrow ? "Expand Sidebar" : "Collapse Sidebar") {
                SidebarWidth.toggle()
            }
            .keyboardShortcut("s", modifiers: [.command, .control])
        }
        #endif
        CommandMenu("Thread") {
            #if os(macOS)
            // ⌥⌘ arrows: a text view binds none of them, so ⌘ and ⌥ arrows keep moving the caret in the composer.
            Button("Next Thread") { store.selectAdjacentThread(1) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                .disabled(!state.showsThreadList)
            Button("Previous Thread") { store.selectAdjacentThread(-1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                .disabled(!state.showsThreadList)
            Button("Next Unread Thread") { store.selectNextUnread() }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option, .shift])
            Divider()
            Button("Write Message") { store.composerFocusRequest += 1 }
                .keyboardShortcut("l")
                .disabled(!state.hasComposer)
            Divider()
            #endif
            Button("Stop") { store.stopSelected() }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!state.isActive)
            #if os(macOS)
            Button(state.unread ? "Mark as Read" : "Mark as Unread") { store.toggleReadSelected() }
                .keyboardShortcut("u", modifiers: [.command, .shift])
                .disabled(state.threadID == nil)
            #else
            Button("Mark as Unread") {
                if let id = store.selectedThreadID { store.markUnread(id) }
            }
            .keyboardShortcut("u", modifiers: [.command, .shift])
            .disabled(state.threadID == nil)
            #endif
            Button("Mark Resolved") {
                if let id = store.selectedThreadID { store.resolve(id) }
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(!state.needsYou)
            #if os(macOS)
            Button(state.archived ? "Unarchive" : "Archive") { store.toggleArchiveSelected() }
                .keyboardShortcut("a", modifiers: [.command, .control])
                .disabled(state.threadID == nil)
            #endif
            Divider()
            Button("Refresh") { Task { await store.refreshAll() } }
                .keyboardShortcut("r")
        }
        CommandMenu("Go") {
            // ⌘7: the bots take ⌘1 to ⌘6, Routines ⌘8 and Archived ⌘9.
            Button("Questions") { store.selectSidebar(.questions) }
                .keyboardShortcut("7")
            Divider()
            ForEach(Array(state.bots.enumerated()), id: \.element.id) { index, bot in
                Button(bot.name) { store.selectBot(at: index) }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
            }
            Divider()
            // Digits, as the bots have, so neither shares a letter with ⌘R Refresh or ⌘A Select All.
            Button("Routines") { store.selectSidebar(.routines) }
                .keyboardShortcut("8")
            Button("Archived") { store.selectSidebar(.archived) }
                .keyboardShortcut("9")
        }
    }
}
