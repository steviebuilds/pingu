import SwiftUI

struct ThreadListView: View {
    @Environment(AppStore.self) private var store
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    #if os(macOS)
    @FocusState private var listFocused: Bool
    @FocusState private var searchFocused: Bool
    /// The search field shows from ⌘F until it is empty and loses the keyboard.
    @State private var searchShown = false
    #endif

    var body: some View {
        Group {
            switch store.sidebarSelection {
            case .bot(let botID):
                list(threads: store.listedThreads, showBot: false)
                    .loginBanners()
                    .columnTitle(store.botName(botID))
                    .task(id: botID) { await store.loadThreads(bot: botID) }
            case .archived:
                list(threads: store.listedThreads, showBot: true)
                    .loginBanners()
                    .columnTitle("Archived")
                    .task { await store.loadArchived() }
            case .questions:
                // On the Mac this column fills the window right of the sidebar while Questions is selected (`ContentColumn`).
                QuestionsView()
                    .loginBanners()
                    .columnTitle("Questions", surface: .chatSurface)
            case .routines:
                RoutinesListView()
                    .loginBanners()
                    .columnTitle("Routines")
            case .artifacts:
                ArtifactsListView()
                    .loginBanners()
                    .columnTitle("Artifacts")
            case nil:
                #if os(macOS)
                ContentUnavailableView("Pick a bot", systemImage: "sidebar.left")
                    .loginBanners()
                    // The chevron's slot lives in the title, so even this screen needs one.
                    .columnTitle("Pingu")
                #else
                ContentUnavailableView("Pick a bot", systemImage: "sidebar.left")
                    .loginBanners()
                #endif
            }
        }
        #if os(macOS)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectHidden(true, for: .top)
        .overlay(alignment: .top) { Color.hairline.frame(height: 1).allowsHitTesting(false) }
        .overlay(alignment: .leading) { Color.hairline.frame(width: 1).ignoresSafeArea().allowsHitTesting(false) }
        .background((store.sidebarSelection == .questions ? Color.chatSurface : Color.listSurface).ignoresSafeArea())
        // While Questions fills the window (`ContentColumn`) the column may take any width, so SwiftUI doesn't put
        // the list's maximum back over it.
        .navigationSplitViewColumnWidth(min: ContentColumn.listMin, ideal: ContentColumn.listIdeal,
                                        max: store.sidebarSelection == .questions ? ContentColumn.wideMax : ContentColumn.listMax)
        #endif
        .toolbar {
            #if os(macOS)
            // The system title used to fill the space before this button; the Mac's own title view does not.
            ToolbarSpacer(.flexible, placement: .primaryAction)
            #endif
            ToolbarItem(placement: .primaryAction) {
                Group {
                    if store.sidebarSelection == .artifacts {
                        Button {
                            store.artifacts.naming = true
                        } label: {
                            Label("New Artifact", systemImage: "plus")
                        }
                        .help("New artifact")
                    } else {
                        Button {
                            store.startNewThread()
                        } label: {
                            Label("New Thread", systemImage: "square.and.pencil")
                        }
                        .help("New thread (⌘N)")
                    }
                }
                #if os(macOS)
                .buttonStyle(PlainIconButtonStyle())
                #endif
            }
            #if os(macOS)
            .sharedBackgroundVisibility(.hidden)
            #endif
            #if os(iOS)
            // On iPhone the home's profile button is a back tap away, so the list carries its own.
            if sizeClass == .compact {
                ToolbarSpacer(.fixed, placement: .primaryAction)
                ToolbarItem(placement: .primaryAction) {
                    SettingsProfileButton()
                }
                .sharedBackgroundVisibility(.hidden)
            }
            #endif
        }
    }

    @ViewBuilder
    private func list(threads: [ChatThread], showBot: Bool) -> some View {
        @Bindable var store = store
        List(selection: $store.selection) {
            let needYou = threads.prefix(while: store.headsList).count
            Section {
                rows(threads[..<needYou], showBot: showBot)
            } header: {
                if needYou > 0 {
                    Text("Needs you")
                        #if os(macOS)
                        .font(.system(size: TypeScale.caption, weight: .semibold))
                        .foregroundStyle(.secondary)
                        #endif
                }
            }
            Section {
                rows(threads[needYou...], showBot: showBot)
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
        .animation(.snappy, value: threads.map(\.id))
        .overlay {
            if threads.isEmpty { emptyState }
        }
        #if os(iOS)
        // On the iPhone the list is the first thing on screen, and the sidebar's connection card is a swipe away.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !threads.isEmpty || store.hasLoadedOnce { ConnectionStrip() }
        }
        #endif
        .refreshable {
            await store.refreshAll()
        }
        #if os(macOS)
        .background(PlainListSelection())
        .focused($listFocused)
        // Return opens the thread for typing, as ⌘L does; Esc clears a search.
        .onKeyPress(.return) {
            guard store.selection != nil else { return .ignored }
            store.composerFocusRequest += 1
            return .handled
        }
        .onExitCommand { if !store.threadSearch.isEmpty { closeSearch() } }
        .safeAreaInset(edge: .top, spacing: 0) {
            if searchShown || !store.threadSearch.isEmpty { searchField }
        }
        .onChange(of: store.searchFocusRequest) { _, _ in
            searchShown = true
            // The field has to be on screen before it can take the keyboard.
            DispatchQueue.main.async { searchFocused = true }
        }
        .onChange(of: store.listFocusRequest) { _, _ in listFocused = true }
        .onChange(of: searchFocused) { _, focused in
            if !focused, store.threadSearch.isEmpty { searchShown = false }
        }
        #endif
    }

    @ViewBuilder
    private func row(_ thread: ChatThread, showBot: Bool) -> some View {
        #if os(macOS)
        ThreadListRow(thread: thread, showBot: showBot)
        #else
        ThreadRow(thread: thread, showBot: showBot)
        #endif
    }

    private func rows(_ threads: ArraySlice<ChatThread>, showBot: Bool) -> some View {
        ForEach(threads) { thread in
            row(thread, showBot: showBot)
                .selectableRow(ThreadSelection.thread(thread.id))
                #if os(macOS)
                .listRowSeparator(.hidden)
                #endif
                .contextMenu { ThreadMenuItems(thread: thread, showsShortcuts: true) }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        store.deletingThread = thread
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                    Button {
                        store.setArchived(thread.id, !thread.archived)
                    } label: {
                        Label(thread.archived ? "Unarchive" : "Archive", systemImage: thread.archived ? "tray.and.arrow.up" : "archivebox")
                    }
                    .tint(.indigo)
                }
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    Button {
                        if thread.unread { store.markRead(thread.id) } else { store.markUnread(thread.id) }
                    } label: {
                        Label(thread.unread ? "Read" : "Unread", systemImage: thread.unread ? "envelope.open" : "envelope.badge")
                    }
                    .tint(.blue)
                    Button {
                        store.togglePin(thread.id)
                    } label: {
                        Label(thread.pinned ? "Unpin" : "Pin", systemImage: thread.pinned ? "pin.slash" : "pin")
                    }
                    .tint(.orange)
                }
        }
    }

    #if os(macOS)
    /// Narrows the list by title, latest preview and bot name, on this Mac. Return goes to the first result, Esc
    /// clears the search.
    private var searchField: some View {
        @Bindable var store = store
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search threads", text: $store.threadSearch)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit { showFirstResult() }
                .onExitCommand { closeSearch() }
            if !store.threadSearch.isEmpty {
                Button {
                    closeSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Clear the search (Esc)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    /// Return in the search field: opens the first result unless the open thread is one, and puts the keyboard in
    /// the list, where ↑ and ↓ move through the results.
    private func showFirstResult() {
        let results = store.listedThreads
        if let first = results.first, !results.contains(where: { $0.id == store.selectedThreadID }) {
            store.selection = .thread(first.id)
        }
        listFocused = true
    }

    private func closeSearch() {
        store.threadSearch = ""
        searchShown = false
        listFocused = true
    }
    #endif

    @ViewBuilder
    private var emptyState: some View {
        if store.needsServerURL {
            ServerAddressPrompt()
        } else if !store.hasLoadedOnce {
            // Nothing live yet and nothing cached: a loader, and the error only once it is certain.
            if let problem = store.connectionProblem {
                ContentUnavailableView {
                    Label("Can't reach Pingu", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(problem)
                    Text(store.serverURLString)
                } actions: {
                    Button("Retry") { store.reconnectNow() }
                }
            } else {
                LoadingStateView(title: store.serverUpdating ? "Server updating…" : "Connecting…")
            }
        } else if !store.threadSearch.isEmpty {
            ContentUnavailableView.search(text: store.threadSearch)
        } else if store.sidebarSelection == .archived {
            if store.archivedLoaded {
                ContentUnavailableView("Nothing archived", systemImage: "archivebox", description: Text("Archived threads show up here."))
            } else {
                LoadingStateView()
            }
        } else {
            ContentUnavailableView {
                Label("No threads yet", systemImage: "bubble.left.and.bubble.right")
            } description: {
                Text("Start one with ⌘N.")
            } actions: {
                Button("New Thread") { store.startNewThread() }
            }
        }
    }
}

#if os(iOS)
/// A small note at the foot of a thread list that is showing saved or older threads: connecting, or offline.
struct ConnectionStrip: View {
    @Environment(AppStore.self) private var store
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        // The wide layout has the sidebar's own card beside the list.
        if sizeClass == .compact {
            Group {
                if store.serverUpdating {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Server updating…").font(.footnote).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .glassEffect(.regular, in: Capsule())
                } else if let problem = store.connectionProblem {
                    HStack(spacing: 8) {
                        Image(systemName: "bolt.horizontal.circle.fill").foregroundStyle(.orange)
                        Text(problem).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                        Button("Retry") { store.reconnectNow() }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 6)
                    .padding(.vertical, 5)
                    .glassEffect(.regular, in: Capsule())
                } else if store.isConnecting {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Connecting…").font(.footnote).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .glassEffect(.regular, in: Capsule())
                }
            }
            .padding(.bottom, 6)
            .animation(.snappy, value: store.connectionProblem)
            .animation(.snappy, value: store.isConnecting)
            .animation(.snappy, value: store.serverUpdating)
        }
    }
}
#endif

#if os(macOS)
private struct ThreadListRow: View {
    let thread: ChatThread
    let showBot: Bool
    @Environment(AppStore.self) private var store
    @State private var hovering = false

    var body: some View {
        let selected = store.selection == .thread(thread.id)
        ThreadRow(thread: thread, showBot: showBot)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .listRowBackground(
                RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
                    .fill(selected ? Color.rowSelection : hovering ? Color.rowHover : Color.clear)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 1)
            )
    }
}
#endif

struct ThreadRow: View {
    let thread: ChatThread
    let showBot: Bool
    @Environment(AppStore.self) private var store
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// At accessibility text sizes the avatar goes and the time moves under the title, so the title
    /// keeps the width.
    private var large: Bool { dynamicTypeSize.isAccessibilitySize }

    private var timeLabel: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            Text(RelativeTime.short(thread.updatedAt, now: context.date))
        }
        #if os(macOS)
        .font(.system(size: TypeScale.caption + 0.5))
        .foregroundStyle(Color.dimText)
        #else
        .font(.caption)
        .foregroundStyle(.secondary)
        #endif
        .monospacedDigit()
    }

    private var marker: some View {
        ZStack {
            if thread.needsYou {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.orange)
                    .help("Needs you")
            } else if thread.unread {
                Circle().fill(Color.brand).frame(width: 7, height: 7)
            } else if thread.pinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .help("Pinned")
            }
        }
        #if os(macOS)
        .frame(width: 12, height: 18)
        #else
        .frame(width: 14, height: 22)
        #endif
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            marker
            if showBot, !large {
                #if os(iOS)
                RowAvatar(botID: thread.bot)
                    .padding(.top, 1)
                #else
                BotAvatar(botID: thread.bot, size: 28)
                    .padding(.top, 1)
                #endif
            }
            // Fixed height per mode: macOS List doesn't re-measure rows whose content grows later, so
            // nothing a thread's state can change (icons, spinner, bold title) may alter the height.
            VStack(alignment: .leading, spacing: 3) {
                titleLine
                #if os(macOS)
                // Two lines tall whatever the text (even none yet): `reservesSpace` loses the space for an
                // empty preview, and a row measured short is not re-measured when the preview arrives. A hidden
                // two-line text sets the height, so taller lines (CJK, emoji) truncate instead of being cut.
                Text(verbatim: "A\nA")
                    .font(.system(size: 12.5))
                    .lineLimit(2)
                    .hidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .topLeading) { preview }
                #else
                preview
                #endif
                if large {
                    VStack(alignment: .leading, spacing: 2) {
                        if showBot {
                            Text(store.botName(thread.bot))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        timeLabel
                    }
                } else if showBot {
                    Text(store.botName(thread.bot))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        #if os(macOS)
        .padding(.vertical, 5)
        .padding(.trailing, 4)
        #endif
    }

    /// The title, its icons and the time. In the normal layout the line is exactly one text line tall: a hidden
    /// line of text sets the height and the content is laid over it, so a symbol, the spinner or a
    /// semibold weight can never make the row taller than it was measured.
    @ViewBuilder
    private var titleLine: some View {
        if large {
            titleContent
        } else {
            Text(" ")
                .lineLimit(1)
                .hidden()
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: Alignment(horizontal: .leading, vertical: .firstTextBaseline)) { titleContent }
        }
    }

    /// The preview, led by "N questions" in Pingu's indigo while the thread has open question cards. Inline, so the
    /// row keeps its measured height.
    private var preview: some View {
        let line = Labels.previewLine(thread.preview)
        let count = thread.openQuestions
        return Group {
            if count > 0 {
                // On the Mac the symbol is a size down: at the preview's size it is taller than a text line,
                // and the fixed two-line row would then drop the preview to one line.
                #if os(macOS)
                let icon = Text(Image(systemName: "questionmark.bubble")).font(.caption)
                #else
                let icon = Text(Image(systemName: "questionmark.bubble"))
                #endif
                let label = Text("\(icon) \(count) question\(count == 1 ? "" : "s")")
                    .foregroundStyle(Color.brand)
                    .fontWeight(.medium)
                // Its own height, so the symbol's line can't squeeze the preview to one line; it is laid over
                // the row's hidden two lines, so the row's height doesn't change.
                (line.isEmpty ? label : Text("\(label) · \(line)"))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(line)
            }
        }
        #if os(macOS)
        .font(.system(size: 12.5))
        #else
        .font(.callout)
        #endif
        .foregroundStyle(.secondary)
        .lineLimit(2)
    }

    private var titleContent: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(thread.displayTitle)
                #if os(macOS)
                .font(.system(size: 13.5, weight: thread.unread || thread.needsYou ? .semibold : .regular))
                .foregroundStyle(thread.unread || thread.needsYou || store.selection == .thread(thread.id) ? Color.primary : Color.mutedText)
                #else
                .fontWeight(thread.unread || thread.needsYou ? .semibold : .regular)
                #endif
                .lineLimit(large ? 3 : 1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            statusAccessory
            if !large { timeLabel }
        }
    }

    @ViewBuilder
    private var statusAccessory: some View {
        switch thread.status {
        case .running:
            RowSpinner().help("Running")
        case .queued:
            Image(systemName: "clock").foregroundStyle(.secondary).help("Queued")
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).help("Failed")
        default:
            EmptyView()
        }
    }
}

struct RowSpinner: View {
    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 18
    #else
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 14
    #endif

    var body: some View {
        ProgressView()
            .controlSize(.small)
            .scaleEffect(Self.scale)
            .frame(width: size, height: size)
            .alignmentGuide(.firstTextBaseline) { $0.height / 2 + size * 0.36 }
            .alignmentGuide(.lastTextBaseline) { $0.height / 2 + size * 0.36 }
            .accessibilityLabel("Running")
    }

    #if os(iOS)
    private static let scale: CGFloat = 0.85
    #else
    private static let scale: CGFloat = 0.8
    #endif
}

struct ThreadMenuItems: View {
    let thread: ChatThread
    /// Shows the menu bar's shortcuts beside the items (the list's context menu on the Mac). Off in menus that stay
    /// built, such as the chat title's, where a second copy of a shortcut could be the one that answers.
    var showsShortcuts = false
    @Environment(AppStore.self) private var store

    var body: some View {
        Button {
            store.togglePin(thread.id)
        } label: {
            Label(thread.pinned ? "Unpin" : "Pin", systemImage: thread.pinned ? "pin.slash" : "pin")
        }
        Button {
            store.renamingThread = thread
        } label: {
            Label("Rename…", systemImage: "pencil")
        }
        if thread.unread {
            Button {
                store.markRead(thread.id)
            } label: {
                Label("Mark as Read", systemImage: "envelope.open")
            }
            .menuShortcut("u", [.command, .shift], shown: showsShortcuts)
        } else {
            Button {
                store.markUnread(thread.id)
            } label: {
                Label("Mark as Unread", systemImage: "envelope.badge")
            }
            .menuShortcut("u", [.command, .shift], shown: showsShortcuts)
        }
        if thread.needsYou {
            Button {
                store.resolve(thread.id)
            } label: {
                Label("Mark Resolved", systemImage: "checkmark.circle")
            }
            .menuShortcut("d", [.command, .shift], shown: showsShortcuts)
        }
        Divider()
        Button {
            store.setArchived(thread.id, !thread.archived)
        } label: {
            Label(thread.archived ? "Unarchive" : "Archive", systemImage: thread.archived ? "tray.and.arrow.up" : "archivebox")
        }
        .menuShortcut("a", [.command, .control], shown: showsShortcuts)
        Button(role: .destructive) {
            store.deletingThread = thread
        } label: {
            Label("Delete…", systemImage: "trash")
        }
    }
}

private extension View {
    /// The menu bar's shortcut for an item, shown beside it in the list's context menu on the Mac.
    @ViewBuilder
    func menuShortcut(_ key: KeyEquivalent, _ modifiers: EventModifiers, shown: Bool) -> some View {
        #if os(macOS)
        if shown { keyboardShortcut(key, modifiers: modifiers) } else { self }
        #else
        self
        #endif
    }
}
