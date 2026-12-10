import SwiftUI
#if os(macOS)
import AppKit
#endif

struct RootView: View {
    @Environment(AppStore.self) private var store
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var compactColumn: NavigationSplitViewColumn = Self.initialColumn
    @State private var renameText = ""
    #if os(macOS)
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.openWindow) private var openWindow
    #if DEBUG
    @Environment(\.openSettings) private var openSettings
    #endif
    #else
    @Environment(\.scenePhase) private var scenePhase
    #endif

    private static var initialColumn: NavigationSplitViewColumn {
        #if DEBUG
        // Screenshots: `-PinguDebugColumn sidebar|detail` starts the iPhone on that column.
        switch UserDefaults.standard.string(forKey: "PinguDebugColumn") {
        case "sidebar": return .sidebar
        case "detail": return .detail
        default: break
        }
        #endif
        // A tapped notification can open a thread before this view exists (cold launch): start on it.
        if AppStore.shared.detailRequest > 0, AppStore.shared.selection != nil { return .detail }
        return .content
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility, preferredCompactColumn: $compactColumn) {
            #if os(macOS)
            MacSidebarView()
            #else
            SidebarView()
            #endif
        } content: {
            ThreadListView()
        } detail: {
            DetailView()
                #if os(macOS)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .scrollEdgeEffectHidden(true, for: .top)
                .overlay(alignment: .top) { Color.hairline.frame(height: 1).allowsHitTesting(false) }
                .background(Color.chatSurface.ignoresSafeArea())
                #endif
        }
        .overlay(alignment: .top) { ToastView() }
        #if os(macOS)
        .overlay(alignment: .topLeading) { SidebarChevronGlyph() }
        #endif
        .onChange(of: store.sidebarSelection) { _, _ in store.sidebarChanged() }
        // On iPhone the split view shows one column at a time and doesn't always follow
        // selections made in code (notification taps, New Thread, Open last thread), so push
        // the detail column ourselves. Every such path bumps `detailRequest`, which also fires when
        // the selection ends up unchanged (the same thread again, New Thread twice). The selection
        // observer stays for selections made elsewhere in code, such as a thread just created.
        .onChange(of: store.detailRequest, initial: true) { _, request in
            if request > 0, store.selection != nil { compactColumn = .detail }
        }
        .onChange(of: store.selection) { _, selection in
            if selection != nil { compactColumn = .detail }
        }
        .onChange(of: store.routineSelection) { _, id in
            if id != nil, store.sidebarSelection == .routines { compactColumn = .detail }
        }
        .onChange(of: store.artifacts.selection) { _, id in
            if id != nil, store.sidebarSelection == .artifacts { compactColumn = .detail }
        }
        #if DEBUG && os(iOS)
        .onChange(of: compactColumn, initial: true) { _, column in
            DebugLog.note("compactColumn", ["column": "\(column)"])
        }
        // With `-PinguDebugLog YES` a link is logged instead of opened, so a check stays in the app.
        .environment(\.openURL, OpenURLAction { url in
            DebugLog.note("openURL", ["url": url.absoluteString])
            return DebugLog.enabled ? .handled : .systemAction
        })
        #endif
        .task { store.start() }
        // One poller for the Routines destination: it loads on opening and every minute after.
        // While the window isn't the one in use it rests, except for the very first load.
        .task(id: store.sidebarSelection == .routines) {
            guard store.sidebarSelection == .routines else { return }
            while !Task.isCancelled {
                if store.isWindowFocused || !store.routinesLoaded { await store.loadRoutines() }
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .onChange(of: store.isWindowFocused) { _, focused in
            if focused, store.sidebarSelection == .routines { Task { await store.loadRoutines() } }
        }
        #if os(macOS)
        .onChange(of: columnVisibility) { _, visibility in
            // The sidebar never hides on the Mac (it narrows to its minimum width instead), so undo
            // any visibility change AppKit makes, e.g. around minimising.
            if visibility != .all { columnVisibility = .all }
        }
        // Questions uses the whole window right of the sidebar: its column takes the detail column's space.
        .onChange(of: store.sidebarSelection, initial: true) { _, selection in
            ContentColumn.set(wide: selection == .questions)
        }
        .onChange(of: appearsActive, initial: true) { _, active in store.setWindowFocused(active) }
        .onAppear {
            #if DEBUG
            DebugHooks.openSettings = { openSettings() }
            #endif
            let open = openWindow
            store.showMainWindow = {
                open(id: "main")
                NSApplication.shared.activate()
            }
        }
        .onDisappear { store.setWindowFocused(false) }
        #else
        .onChange(of: scenePhase, initial: true) { _, phase in store.setWindowFocused(phase == .active) }
        #endif
        .alert("Rename thread", isPresented: renameBinding) {
            TextField("Title", text: $renameText)
            Button("Rename") {
                if let thread = store.renamingThread { store.rename(thread.id, to: renameText) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: store.renamingThread?.id) { _, _ in
            renameText = store.renamingThread?.title ?? ""
        }
        .confirmationDialog(
            deleteTitle,
            isPresented: deleteBinding,
            titleVisibility: .visible
        ) {
            Button("Delete Thread", role: .destructive) {
                if let thread = store.deletingThread { store.deleteThread(thread.id) }
            }
        } message: {
            Text("This removes the thread and its messages from the server.")
        }
        #if os(iOS)
        // Settings: one sheet above the whole stack, opened from the profile button on the home (and on iPhone, the thread list).
        .sheet(isPresented: settingsBinding) {
            NavigationStack {
                SettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { store.showingSettings = false }
                        }
                    }
            }
        }
        #endif
        .sheet(isPresented: botSettingsBinding) {
            if let id = store.editingBotID, let bot = store.bot(id) {
                BotSettingsView(bot: bot).id(id)
            } else {
                // The bot isn't known (yet): close rather than show a blank sheet.
                Color.clear.onAppear { store.editingBotID = nil }
            }
        }
    }

    private var settingsBinding: Binding<Bool> {
        Binding(get: { store.showingSettings }, set: { store.showingSettings = $0 })
    }

    private var botSettingsBinding: Binding<Bool> {
        Binding(get: { store.editingBotID != nil }, set: { if !$0 { store.editingBotID = nil } })
    }

    private var renameBinding: Binding<Bool> {
        Binding(get: { store.renamingThread != nil }, set: { if !$0 { store.renamingThread = nil } })
    }

    private var deleteBinding: Binding<Bool> {
        Binding(get: { store.deletingThread != nil }, set: { if !$0 { store.deletingThread = nil } })
    }

    /// Its own property: inline in the modifier chain, Xcode 26.6 gave up type-checking `body`.
    private var deleteTitle: String {
        let title = store.deletingThread?.displayTitle ?? ""
        return "Delete “\(title)”?"
    }
}

struct DetailView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        #if os(macOS)
        if store.sidebarSelection == .questions {
            // Folded away while the Questions page fills the window (`ContentColumn`): nothing to show, and no
            // thread kept open out of sight.
            Color.clear
        } else {
            routinesOrThread
        }
        #else
        routinesOrThread
        #endif
    }

    @ViewBuilder
    private var routinesOrThread: some View {
        if store.sidebarSelection == .artifacts {
            if let id = store.artifacts.selection {
                ArtifactDetailView(artifactID: id).id("artifact-\(id)")
            } else {
                ArtifactsPlaceholderView()
            }
        } else if store.sidebarSelection == .routines {
            if let id = store.routineSelection {
                routineDetail(id)
            } else {
                RoutinesPlaceholderView()
            }
        } else {
            threadDetail
        }
    }

    @ViewBuilder
    private func routineDetail(_ id: String) -> some View {
        #if os(iOS)
        NavigationStack(path: runPath) {
            RoutineDetailView(routineID: id)
                .navigationDestination(for: RoutineRunRoute.self) { route in
                    ChatView(threadID: route.threadID).id(route.threadID)
                }
        }
        .id("routine-\(id)")
        #else
        if case .thread(let threadID) = store.selection {
            ChatView(threadID: threadID)
                .id(threadID)
                .toolbar {
                    ToolbarItem(placement: .navigation) {
                        let name = store.routines.first { $0.id == id }?.name ?? "Routine"
                        Button {
                            store.selection = nil
                        } label: {
                            Label("Back to \(name)", systemImage: "chevron.backward")
                        }
                        .help("Back to \(name) (⌘[)")
                        .keyboardShortcut("[", modifiers: .command)
                    }
                }
        } else {
            RoutineDetailView(routineID: id).id("routine-\(id)")
        }
        #endif
    }

    #if os(iOS)
    /// The run open on the routine's page, as its navigation path: pushing a run opens it, going back closes it.
    private var runPath: Binding<[RoutineRunRoute]> {
        Binding(
            get: {
                if case .thread(let threadID) = store.selection { return [RoutineRunRoute(threadID: threadID)] }
                return []
            },
            set: { path in
                let next: ThreadSelection? = path.last.map { .thread($0.threadID) }
                if store.selection != next { store.selection = next }
            }
        )
    }
    #endif

    @ViewBuilder
    private var threadDetail: some View {
        switch store.selection {
        case .thread(let id):
            ChatView(threadID: id).id(id)
        case .new(let botID):
            NewThreadView(botID: botID).id("new-\(botID)")
        case nil:
            if case .bot(let botID) = store.sidebarSelection {
                NewThreadView(botID: botID).id("new-\(botID)")
            } else {
                EmptyDetailView()
            }
        }
    }
}

struct EmptyDetailView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        VStack(spacing: 14) {
            PinguMarkView(size: 96)
                .shadow(color: .black.opacity(0.08), radius: 12, y: 6)
            Text(store.inboxCount == 0 ? "All caught up" : "Pick a thread")
                #if os(macOS)
                .font(.system(size: TypeScale.title, weight: .semibold))
                #else
                .font(.title2.weight(.semibold))
                #endif
            Text(detail)
                .foregroundStyle(.secondary)
            Button {
                store.startNewThread()
            } label: {
                Label("New Thread", systemImage: "square.and.pencil")
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.glass)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var detail: String {
        let count = store.inboxCount
        return count == 0 ? "Nothing needs you. Start a thread with ⌘N." : "\(count) thread\(count == 1 ? "" : "s") need\(count == 1 ? "s" : "") you."
    }
}

struct ToastView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        if let toast = store.toast {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(toast).lineLimit(3)
                Button {
                    store.toast = nil
                } label: {
                    Image(systemName: "xmark").font(.caption.weight(.bold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: Capsule())
            .padding(.top, 10)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}
