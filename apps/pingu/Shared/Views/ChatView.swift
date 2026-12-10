import SwiftUI
#if os(macOS)
import AppKit
#endif

private struct ScrollMetrics: Equatable {
    var visibleMinY: CGFloat
    var visibleMaxY: CGFloat
    var offsetY: CGFloat
    var contentHeight: CGFloat
    /// The visible area: the window's height, less the composer (and on iPhone the keyboard).
    var viewportHeight: CGFloat
    var bottomInset: CGFloat
    var topInset: CGFloat

    init(_ geometry: ScrollGeometry) {
        visibleMinY = geometry.visibleRect.minY
        visibleMaxY = geometry.visibleRect.maxY
        offsetY = geometry.contentOffset.y
        contentHeight = geometry.contentSize.height
        viewportHeight = geometry.containerSize.height
        bottomInset = geometry.contentInsets.bottom
        topInset = geometry.contentInsets.top
    }

    var bottomGap: CGFloat { contentHeight + bottomInset - visibleMaxY }
}

private struct ScrollTrigger: Equatable {
    var count: Int
    var lastLength: Int
    var typing: Bool
    var helpers: ThreadHelpers?
}

struct ChatView: View {
    let threadID: String
    var embedded = false
    @Environment(AppStore.self) private var store
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var pinnedToBottom = true
    /// The scroll view's own width, which doesn't change when a scroll bar comes and goes.
    @State private var scrollWidth: CGFloat?
    @State private var scrollMid: CGFloat?
    @State private var columnMid: CGFloat?
    @State private var placed = false
    /// Scroll bookkeeping that shouldn't redraw the chat.
    @State private var scrollState = ChatScrollState()
    /// Opens the images in bot replies full size (Quick Look).
    @State private var previewer = ImagePreviewer()
    /// Whether every row is laid out (ChatStack), decided when the messages first arrive and kept while
    /// the chat is open: switching as a reply took the thread past the limit would rebuild every row.
    @State private var eagerRows: Bool?

    var body: some View {
        let thread = store.threads[threadID]
        let list = store.messageList(threadID)
        let messages = shownMessages
        let active = thread?.status.isActive ?? false
        let items = ChatItemBuilder.build(messages, active: active)
        #if DEBUG && os(macOS)
        let _ = ChatProbe.shared.bodyCount += 1
        #endif
        let helpers = ChatItemBuilder.shownHelpers(thread)
        let streamingID = helpers?.waiting == true ? nil : ChatItemBuilder.streamingMessageID(messages, active: active)
        let showTyping = ChatItemBuilder.showsTyping(messages, active: active)
        let botID = thread?.bot ?? ""
        let questionOwners = QuestionOwners.build(messages)
        let openCards = Self.openCardTargets(items: items, messages: messages, owners: questionOwners)
        let spacing = ChatItemBuilder.spacing(items)
        let lastIsBot = items.last?.sender == .bot

        ScrollView {
            ChatStack(eager: eagerRows ?? (items.count <= Self.eagerLimit)) {
                if messages.isEmpty, store.loadingThreadIDs.contains(threadID) {
                    ChatLoadingRow(text: "Loading messages…")
                        .padding(.top, 24)
                } else if list.hasOlder {
                    OlderMessagesRow(loading: list.loadingOlder || (list.fromCache && store.loadingThreadIDs.contains(threadID))) {
                        if list.fromCache {
                            Task { await store.loadThread(threadID) }
                        } else {
                            requestOlder(force: true)
                        }
                    }
                        .id(Self.olderID)
                }
                ForEach(items) { item in
                    ChatItemView(item: item, botID: botID, botName: store.botName(botID), streamingID: streamingID, questionOwners: questionOwners,
                                 newSender: spacing.newSender.contains(item.id), continued: spacing.continued.contains(item.id))
                        #if DEBUG && os(macOS)
                        .modifier(ChatProbeRow(id: item.id))
                        #endif
                }
                if let helpers, helpers.waiting {
                    TypingIndicator(queued: false, helpers: helpers)
                        .padding(.top, lastIsBot ? 0 : Space.m)
                } else if showTyping {
                    TypingIndicator(queued: thread?.status == .queued, helpers: helpers)
                        .padding(.top, lastIsBot ? 0 : Space.m)
                } else if let helpers {
                    HelperStatusLine(helpers: helpers)
                        .padding(.vertical, 4)
                }
                // The end of the chat, which goToBottom() scrolls to. On iPhone it leaves room for the
                // fade above the composer, so the latest message ends above it.
                Color.clear
                    .frame(height: Self.bottomSpace)
                    .id(Self.bottomID)
            }
            .frame(maxWidth: columnWidth)
            #if os(macOS)
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).midX } action: { columnMid = $0 }
            #endif
            .padding(.horizontal, Self.sidePadding)
            .padding(.top, 20)
            .frame(maxWidth: .infinity)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { scrollWidth = $0 }
        #if os(macOS)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).midX } action: { scrollMid = $0 }
        #endif
        .onChange(of: items.isEmpty, initial: true) { _, empty in
            if !empty, eagerRows == nil { eagerRows = items.count <= Self.eagerLimit }
        }
        .scrollPosition($position)
        .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.2) { ids in scrollState.visible = ids }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .alignment)
        .scrollDismissesKeyboard(.interactively)
        #if os(iOS)
        .modifier(EmojiKeyboardHost(threadID: threadID))
        #endif
        .onScrollGeometryChange(for: ScrollMetrics.self) { ScrollMetrics($0) } action: { old, new in
            #if DEBUG && os(macOS)
            ChatProbe.shared.visibleMaxY = new.visibleMaxY
            ChatProbe.shared.contentHeight = new.contentHeight
            ChatProbe.shared.bottomInset = new.bottomInset
            if ChatProbeRow.enabled, !scrollState.idle {
                ChatProbe.shared.log("geo visibleMaxY=\(Int(new.visibleMaxY)) content=\(Int(new.contentHeight)) pinned=\(pinnedToBottom)")
            }
            #endif
            let firstID = store.messageList(threadID).items.first?.id
            let prepended = firstID != scrollState.firstID
            scrollState.firstID = firstID
            scrollState.metrics = new
            #if DEBUG && os(macOS)
            if prepended || scrollState.heldGap != nil {
                ChatProbe.shared.log("hold prepended=\(prepended) idle=\(scrollState.idle) offset \(Int(old.offsetY))->\(Int(new.offsetY)) content \(Int(old.contentHeight))->\(Int(new.contentHeight)) gap \(Int(old.bottomGap))->\(Int(new.bottomGap)) held=\(scrollState.heldGap.map { Int($0.gap) } ?? -1)")
            }
            #endif
            if prepended, placed, !pinnedToBottom, let at = store.messageList(threadID).olderPageAt,
               ContinuousClock.now - at < .seconds(1) {
                scrollState.heldGap = (old.bottomGap, ContinuousClock.now + .seconds(1))
            }
            if let held = scrollState.heldGap {
                if (!scrollState.idle && !prepended) || ContinuousClock.now > held.until {
                    scrollState.heldGap = nil
                } else if old.contentHeight != new.contentHeight || abs(new.bottomGap - held.gap) > 0.5 {
                    let correction = new.bottomGap - held.gap
                    if abs(correction) > 0.5 { position.scrollTo(y: new.offsetY + new.topInset + correction) }
                    #if DEBUG && os(macOS)
                    ChatProbe.shared.log("hold correction=\(Int(correction)) to=\(Int(new.offsetY + new.topInset + correction)) topInset=\(Int(new.topInset))")
                    #endif
                    return
                }
            }
            requestOlder()
            // external: a LazyVStack estimates unmeasured rows and corrects the content height as they are measured, on
            // nearly every frame of a fast flick, so a frame whose height changed may still unpin when the view moved up.
            if placed, !scrollState.jumping, !scrollState.idle, old.contentHeight != new.contentHeight,
               new.visibleMaxY < old.visibleMaxY,
               new.bottomGap > Self.pinSlack + max(0, new.contentHeight - old.contentHeight) {
                pinnedToBottom = false
            }
            let viewportChanged = old.viewportHeight != new.viewportHeight || old.bottomInset != new.bottomInset
            if old.contentHeight != new.contentHeight || (viewportChanged && (scrollState.idle || !placed)) {
                if !placed {
                    scrollState.lastChange = .now
                    goToBottom()
                } else if pinnedToBottom, scrollState.idle {
                    goToBottom()
                }
                return
            }
            // Mid-jump the offset is still on its way down; the jump decides once it has landed.
            if !placed || scrollState.jumping { return }
            // external: SwiftUI reports even a mouse-wheel scroll as non-idle, and an idle frame can carry a stale offset
            // just before goToBottom() lands, so while idle only an upward move unpins.
            if new.bottomGap <= Self.pinSlack {
                pinnedToBottom = true
            } else if !scrollState.idle || new.visibleMaxY < old.visibleMaxY - Self.pinSlack {
                pinnedToBottom = false
            }
        }
        .onScrollPhaseChange { old, phase, context in
            #if DEBUG && os(macOS)
            ChatProbe.shared.log("phase \(old)->\(phase) gap=\(Int(ChatProbe.shared.contentHeight - ChatProbe.shared.visibleMaxY)) inset=\(Int(ChatProbe.shared.bottomInset)) bottomGap=\(Int(ChatProbe.shared.bottomGap)) pinned=\(pinnedToBottom) placed=\(placed)")
            #endif
            if phase == .idle, old != .idle, placed, !scrollState.jumping {
                let gap = ScrollMetrics(context.geometry).bottomGap
                if gap > context.geometry.containerSize.height {
                    pinnedToBottom = false
                } else if gap <= Self.pinSlack {
                    pinnedToBottom = true
                }
            }
            scrollState.idle = phase == .idle
            if phase == .interacting {
                placed = true
                scrollState.jumping = false
            }
            // Height changes while the scroll moved (rows measured during a jump to the latest, a reply
            // landing while it decelerated) didn't re-pin; catch up now. This scroll isn't animated, so
            // it doesn't come back here. Ending a manual scroll near the bottom never moves the chat:
            // pinned means within pinSlack, so this is a few points at most (or a jump, or content that
            // grew while he stayed pinned).
            if phase == .idle, old != .idle, placed, pinnedToBottom || scrollState.jumping {
                scrollState.jumping = false
                pinnedToBottom = true
                goToBottom()
            }
        }
        #if DEBUG && os(macOS)
        .onChange(of: pinnedToBottom) { _, pinned in ChatProbe.shared.log("pinned \(pinned)") }
        .onReceive(NotificationCenter.default.publisher(for: .pinguDebugJumpLatest)) { _ in jumpToBottom() }
        #endif
        .onChange(of: ScrollTrigger(count: messages.count, lastLength: messages.last?.text.count ?? 0, typing: showTyping, helpers: helpers)) {
            if pinnedToBottom, scrollState.idle { goToBottom() }
        }
        .overlay(alignment: .bottom) {
            if !pinnedToBottom {
                Button {
                    jumpToBottom()
                } label: {
                    Image(systemName: "arrow.down")
                        .roundGlyph()
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                #if os(iOS)
                .padding(.bottom, ComposerMetrics.fadeHeight + 4)
                #else
                .padding(.bottom, 10)
                #endif
                .transition(.scale.combined(with: .opacity))
                .help("Jump to latest")
            }
        }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: .pinguDebugQuestionPill)) { _ in
            nextQuestion(openCards, items: items, count: thread?.openQuestions ?? 0)
        }
        #endif
        .onChange(of: store.chatScrollTarget) { _, target in
            // The thread was already open when its card was picked in Questions: go there now. Otherwise the
            // first load below does it once the chat is placed.
            guard placed, let target, target.threadID == threadID else { return }
            store.chatScrollTarget = nil
            Task { await landOnCard(target, animated: true) }
        }
        .onChange(of: list.fromCache) { _, cached in
            #if DEBUG
            if !cached { DebugLog.note("chat.fresh", ["thread": threadID, "count": list.items.count]) }
            #endif
            if !cached { requestOlder() }
        }
        #if DEBUG
        .onChange(of: messages.isEmpty, initial: true) { _, empty in
            if !empty { DebugLog.note("chat.firstMessage", ["thread": threadID, "count": messages.count, "cached": list.fromCache]) }
        }
        #endif
        .overlay(alignment: .top) {
            if list.fromCache, !messages.isEmpty, store.loadingThreadIDs.contains(threadID) {
                ChatLoadingRow(text: "Updating…")
                    .fixedSize()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: Capsule())
                    .padding(.top, 6)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        // The pill sits in a top bar, not over the chat, so a card it (or Questions) jumps to lands below it,
        // and the chat scrolling under it blurs away as it does under the toolbar.
        .safeAreaBar(edge: .top, spacing: 0) {
            VStack(spacing: 6) {
                if let thread, let parent = store.parent(of: thread) {
                    ParentLink(parent: parent)
                }
                if let count = thread?.openQuestions, count > 0, !openCards.isEmpty || unloadedQuestion() != nil {
                    Button {
                        nextQuestion(openCards, items: items, count: count)
                    } label: {
                        Label(count == 1 ? "1 open question" : "\(count) open questions", systemImage: "questionmark.bubble.fill")
                            #if os(macOS)
                            .foregroundStyle(Color.brand)
                            #else
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            #endif
                    }
                    #if os(macOS)
                    .buttonStyle(QuietButtonStyle())
                    #else
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    #endif
                    .padding(.top, 8)
                    .padding(.bottom, 4)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .help("Go to the next open question")
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ComposerView(mode: .thread(threadID), runControls: !embedded) {
                jumpToBottom()
            }
            #if os(macOS)
            .environment(\.chatColumnWidth, columnWidth)
            .offset(x: -composerShift)
            #endif
        }
        #if os(macOS)
        .unlessEmbedded(embedded) { $0.toolbarBand() }
        #endif
        // One voice note plays at a time, and none carries on into another thread.
        .onChange(of: threadID) { _, _ in VoicePlayer.shared.stop() }
        .onDisappear { VoicePlayer.shared.stop() }
        .modifier(AttachmentDropModifier(key: ComposerMode.thread(threadID).draftKey))
        .modifier(ImagePreviewHost(previewer: previewer))
        .unlessEmbedded(embedded) { view in
            view.screenTitle(thread?.displayTitle ?? "Thread")
            #if os(macOS)
            .navigationSubtitle(subtitle(thread))
            #endif
            .toolbar {
                #if os(macOS)
                ToolbarItem(placement: .automatic) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(thread?.displayTitle ?? "Thread")
                            .font(.system(size: 14.5, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(subtitle(thread))
                            .font(.system(size: TypeScale.footnote))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.leading, 6)
                    // A toolbar item keeps its own width, so a long title would push the buttons after it
                    // into the overflow menu. The widest it may be is the detail column's less room for
                    // those buttons, and the title ends in an ellipsis inside it.
                    .frame(maxWidth: macTitleWidth(needsYou: thread?.needsYou ?? false), alignment: .leading)
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.flexible)
                #endif
                if let thread {
                    if thread.needsYou {
                        ToolbarItem(placement: .automatic) {
                            Button {
                                store.resolve(thread.id)
                            } label: {
                                // Icon only on iPhone, where the bar title needs the room.
                                #if os(macOS)
                                Label("Resolve", systemImage: "checkmark.circle")
                                    .labelStyle(.titleAndIcon)
                                    .foregroundStyle(.secondary)
                                #else
                                Label("Resolve", systemImage: "checkmark.circle")
                                #endif
                            }
                            #if os(macOS)
                            .buttonStyle(QuietButtonStyle())
                            #endif
                            .help("Mark resolved (⇧⌘D)")
                        }
                        #if os(macOS)
                        .sharedBackgroundVisibility(.hidden)
                        #endif
                    }
                    ToolbarItem(placement: .automatic) {
                        Menu {
                            ThreadMenuItems(thread: thread)
                        } label: {
                            Label("Thread", systemImage: "ellipsis")
                        }
                        #if os(macOS)
                        .menuStyle(.button)
                        .menuIndicator(.hidden)
                        .buttonStyle(PlainIconButtonStyle())
                        #endif
                        .help("Thread actions")
                    }
                    #if os(macOS)
                    .sharedBackgroundVisibility(.hidden)
                    #endif
                }
            }
        }
        // A child thread links back to the thread that started it, fetched if this device doesn't hold it.
        .task(id: thread?.parentThreadId) {
            if let thread { await store.loadParent(of: thread) }
        }
        .task(id: threadID) {
            #if DEBUG && os(macOS)
            ChatProbe.shared.reset(threadID: threadID, itemCount: items.count)
            #endif
            let store = store
            let id = threadID
            let shown = store.showStoredMessages(id) && store.chatScrollTarget?.threadID != id
            async let loading: Void = store.loadThread(id)
            if !shown {
                await loading
                if let target = store.chatScrollTarget, target.threadID == threadID {
                    await loadCard(target)
                }
            }
            // The last rows are still being measured for a moment after the messages arrive: wait
            // until the content has kept its height for 0.4 s (at most 3 s), then settle at the bottom.
            let loaded = ContinuousClock.now
            repeat {
                try? await Task.sleep(for: .milliseconds(100))
            } while !Task.isCancelled && !placed && ContinuousClock.now - scrollState.lastChange < .milliseconds(400)
                && ContinuousClock.now - loaded < .seconds(3)
            if Task.isCancelled { return }
            if let target = store.chatScrollTarget, target.threadID == threadID {
                // Opened from Questions: at the card instead of the latest message.
                store.chatScrollTarget = nil
                await landOnCard(target, animated: false)
                if Task.isCancelled { return }
            }
            if !placed {
                placed = true
                pinnedToBottom = true
                goToBottom()
            }
            requestOlder()
            #if DEBUG && os(macOS)
            ChatProbe.shared.log("placed")
            #endif
            #if os(iOS) && DEBUG
            // Screenshots: `-PinguDebugScrollUp 1500` then scrolls that far up, to show the fade.
            let up = UserDefaults.standard.double(forKey: "PinguDebugScrollUp")
            if up > 0 {
                try? await Task.sleep(for: .milliseconds(500))
                position.scrollTo(y: up)
            }
            #endif
            if shown { await loading }
        }
        .onChange(of: (thread?.unread ?? false) && store.isWindowFocused, initial: true) { _, shouldMark in
            if shouldMark { store.autoMarkRead(threadID) }
        }
        .onAppear {
            #if DEBUG
            DebugLog.note("chat.appear", ["thread": threadID])
            #endif
            previewer.attach(store: store, threadID: threadID)
        }
        .onDisappear {
            #if DEBUG
            DebugLog.note("chat.disappear", ["thread": threadID])
            #endif
            store.chatClosed(threadID)
            previewer.retire()
        }
    }

    private var shownMessages: [ChatMessage] {
        #if DEBUG
        // `-PinguDebugTruncate 44` shows only each thread's first 44 messages, to replay a thread as it was.
        let limit = UserDefaults.standard.integer(forKey: "PinguDebugTruncate")
        if limit > 0 { return Array(store.messageList(threadID).items.prefix(limit)) }
        #endif
        return store.messageList(threadID).items
    }

    /// Goes to the latest message. By the id of the view at the end of the chat rather than the
    /// bottom edge: the LazyVStack's height is an estimate until its rows are measured, and with tall
    /// rows (inline images) it can come out far taller than the rows, so the bottom edge could be an
    /// empty stretch below the last message. Scrolling to a view makes the stack lay it out where it
    /// really is.
    private func goToBottom() {
        position.scrollTo(id: Self.bottomID, anchor: .bottom)
        #if DEBUG && os(macOS)
        ChatProbe.shared.log("go to bottom")
        #endif
    }

    /// The chat rows holding an open question card, top to bottom. A message with two open cards is one stop.
    private static func openCardTargets(items: [ChatItem], messages: [ChatMessage], owners: [String: String]) -> [String] {
        let open = Set(messages.flatMap { message in
            (message.meta?.questions ?? []).filter { $0.isOpen() && owners[$0.id] == message.id }.map { _ in message.id }
        })
        return items.map(\.id).filter { open.contains($0) }
    }

    private func jumpToNextCard(_ targets: [String], items: [ChatItem]) {
        let order = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let lastShown = scrollState.visible.compactMap { order[$0] }.max() ?? -1
        let next = targets.first { (order[$0] ?? -1) > lastShown } ?? targets.first
        guard let next else { return }
        #if DEBUG
        DebugLog.note("questions.pill", ["target": next])
        #endif
        placed = true
        pinnedToBottom = false
        scrollState.jumping = false
        withAnimation(.snappy) { position.scrollTo(id: next, anchor: .top) }
    }

    /// Scrolls to the message holding a question card: the newest message with that question, else the one the server named.
    private func goToCard(_ target: ChatScrollTarget, owners: [String: String], animated: Bool) {
        guard let id = owners[target.questionID] ?? target.messageID else { return }
        pinnedToBottom = false
        scrollState.jumping = false
        scrollState.heldGap = nil
        if animated {
            withAnimation(.snappy) { position.scrollTo(id: id, anchor: .top) }
        } else {
            position.scrollTo(id: id, anchor: .top)
        }
    }

    private func nextQuestion(_ openCards: [String], items: [ChatItem], count: Int) {
        if openCards.count < count, let missing = unloadedQuestion() {
            Task { await landOnCard(missing, animated: true) }
        } else if !openCards.isEmpty {
            jumpToNextCard(openCards, items: items)
        }
    }

    private func loadCard(_ target: ChatScrollTarget) async {
        guard QuestionOwners.build(shownMessages)[target.questionID] == nil, let messageID = target.messageID else { return }
        await store.loadThrough(threadID, messageID: messageID)
    }

    private func landOnCard(_ target: ChatScrollTarget, animated: Bool) async {
        await loadCard(target)
        let owners = QuestionOwners.build(shownMessages)
        guard owners[target.questionID] != nil || shownMessages.contains(where: { $0.id == target.messageID }) else { return }
        placed = true
        goToCard(target, owners: owners, animated: animated)
    }

    private func unloadedQuestion() -> ChatScrollTarget? {
        guard store.messageList(threadID).hasOlder else { return nil }
        let loaded = Set(shownMessages.map(\.id))
        return store.questionList.questions
            .filter { item in
                guard item.threadId == threadID, item.question.isOpen(), let id = item.messageId else { return false }
                return !loaded.contains(id)
            }
            .min { ($0.askedAt ?? .distantPast) < ($1.askedAt ?? .distantPast) }
            .map { ChatScrollTarget(threadID: threadID, messageID: $0.messageId, questionID: $0.question.id) }
    }

    private func requestOlder(force: Bool = false) {
        let list = store.messageList(threadID)
        guard placed || force, list.hasOlder, !list.loadingOlder, !list.fromCache, !scrollState.olderRequested else { return }
        if !force {
            guard !list.olderBackingOff, let metrics = scrollState.metrics,
                  metrics.visibleMinY < max(600, metrics.viewportHeight) else { return }
        }
        scrollState.olderRequested = true
        Task {
            await store.loadOlder(threadID, force: force)
            scrollState.olderRequested = false
        }
    }

    /// Animated, for the jump button and sending; landing is finished in onScrollPhaseChange.
    private func jumpToBottom() {
        pinnedToBottom = true
        scrollState.jumping = true
        withAnimation(.snappy) { goToBottom() }
    }

    private static let pinSlack: CGFloat = 6

    /// Rows a chat lays out in full when it opens (ChatStack); a longer thread is lazy. `-PinguDebugEagerLimit`
    /// overrides it in Debug builds, to time how long a thread takes to open either way.
    private static var eagerLimit: Int {
        #if DEBUG
        if UserDefaults.standard.object(forKey: "PinguDebugEagerLimit") != nil {
            return UserDefaults.standard.integer(forKey: "PinguDebugEagerLimit")
        }
        #endif
        return 150
    }

    private static let bottomID = "chat-bottom"
    private static let olderID = "chat-older"
    /// Below the latest message, on top of the stack's spacing (18).
    #if os(iOS)
    private static let bottomSpace = max(1, ComposerMetrics.fadeHeight - ChatStack<EmptyView>.spacing)
    #else
    private static let bottomSpace: CGFloat = 8
    #endif

    private var columnWidth: CGFloat {
        guard let scrollWidth else { return ChatMetrics.maxColumnWidth }
        return max(0, min(ChatMetrics.maxColumnWidth, scrollWidth - 2 * Self.sidePadding - Self.scrollBarGutter))
    }

    private static let sidePadding: CGFloat = 24

    #if os(macOS)
    private var composerShift: CGFloat {
        guard let scrollMid, let columnMid else { return 0 }
        return (scrollMid - columnMid).rounded()
    }
    #endif

    #if os(macOS)
    private func macTitleWidth(needsYou: Bool) -> CGFloat {
        guard let scrollWidth else { return 360 }
        return max(80, min(520, scrollWidth - (needsYou ? 200 : 110)))
    }
    #endif

    #if os(macOS)
    /// Plus 2 pt, in case SwiftUI's clip area shrinks by slightly more than the scroller itself.
    private static let scrollBarGutter = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) + 2
    #else
    private static let scrollBarGutter: CGFloat = 0
    #endif

    private func subtitle(_ thread: ChatThread?) -> String {
        guard let thread else { return "" }
        var parts = [store.botName(thread.bot), store.modelLabel(thread.model), Labels.effort(thread.effort)]
        switch thread.status {
        case .running: parts.append("Working…")
        case .queued: parts.append("Queued")
        case .failed: parts.append("Failed")
        default: break
        }
        return parts.joined(separator: " · ")
    }
}

// external: a LazyVStack guesses the height of unmeasured rows, so its scroll bar jumps as rows are measured;
// only very long threads use one (`eager` false).
private struct ChatStack<Content: View>: View {
    static var spacing: CGFloat { Space.m }
    let eager: Bool
    @ViewBuilder let content: Content

    var body: some View {
        if eager {
            VStack(alignment: .leading, spacing: Self.spacing) { content }
                .scrollTargetLayout()
        } else {
            LazyVStack(alignment: .leading, spacing: Self.spacing) { content }
                .scrollTargetLayout()
        }
    }
}

/// A reference box, so updating these doesn't redraw the chat.
private final class ChatScrollState {
    /// When the content last changed height while the chat was being placed.
    var lastChange = ContinuousClock.now
    var idle = true
    var jumping = false
    /// The chat rows at least partly on screen, for the open-questions pill.
    var visible: [String] = []
    var firstID: String?
    var metrics: ScrollMetrics?
    var olderRequested = false
    var heldGap: (gap: CGFloat, until: ContinuousClock.Instant)?
}

private struct ChatLoadingRow: View {
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct OlderMessagesRow: View {
    let loading: Bool
    let load: () -> Void

    var body: some View {
        ZStack {
            if loading {
                ProgressView()
                    .controlSize(.small)
            } else {
                Button("Load earlier messages", action: load)
                    .buttonStyle(.borderless)
                    .font(.footnote)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 28)
    }
}

private struct ParentLink: View {
    let parent: ChatThread
    @Environment(AppStore.self) private var store

    var body: some View {
        HStack {
            Button {
                store.openThread(parent.id)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.turn.up.left")
                        .font(.caption.weight(.semibold))
                    Text("From \(store.botName(parent.bot)) · \(parent.displayTitle)")
                        .font(.footnote)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .glassEffect(.regular.interactive(), in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Open the thread that started this one")
            .accessibilityLabel("From \(store.botName(parent.bot)), \(parent.displayTitle)")
            .accessibilityHint("Opens the parent thread")
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 2)
    }
}

struct AttachmentDropModifier: ViewModifier {
    let key: String
    @Environment(AppStore.self) private var store
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .onDrop(of: [.fileURL, .image], isTargeted: $targeted) { providers in
                Task {
                    let attachments = await AttachmentLoader.load(providers: providers)
                    store.addAttachments(attachments, to: key)
                }
                return true
            }
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.brand, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                        .background(Color.brand.opacity(0.06), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay {
                            Label("Drop to attach", systemImage: "paperclip")
                                .font(.title3.weight(.medium))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .glassEffect(.regular, in: Capsule())
                        }
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
    }
}

#if DEBUG
extension Notification.Name {
    /// The `qpill` debug hook (Mac) and `pill` script step (iPhone): taps the open-questions pill.
    static let pinguDebugQuestionPill = Notification.Name("PinguDebugQuestionPill")
}
#endif

#if DEBUG && os(macOS)
extension Notification.Name {
    /// The `jumplatest` debug hook: does what the jump-to-latest button does.
    static let pinguDebugJumpLatest = Notification.Name("PinguDebugJumpLatest")
}

/// Debug builds: which chat rows exist and where, for the `chatcheck` hook (a blank pane shows as no row in view).
@MainActor
final class ChatProbe {
    static let shared = ChatProbe()
    var threadID = ""
    var openedAt = Date()
    var visibleMaxY: CGFloat = 0
    var contentHeight: CGFloat = 0
    var bottomInset: CGFloat = 0
    /// Distance from the true bottom (0 at the end of the chat), as the pin rules should measure it.
    var bottomGap: CGFloat { contentHeight + bottomInset - visibleMaxY }
    /// Each live row's frame in the scroll view's visible coordinate space.
    var rows: [String: CGRect] = [:]
    /// ChatView body evaluations since launch.
    var bodyCount = 0
    var events: [String] = []

    func reset(threadID: String, itemCount: Int) {
        self.threadID = threadID
        openedAt = Date()
        events = ["open items=\(itemCount)"]
    }

    func log(_ event: String) {
        events.append(String(format: "%.3f ", Date().timeIntervalSince(openedAt)) + event)
        if events.count > 400 { events.removeFirst(100) }
    }
}

struct ChatProbeRow: ViewModifier {
    let id: String
    /// Only with `-PinguDebugHooks YES`, so other Debug runs don't track every row.
    static let enabled = UserDefaults.standard.bool(forKey: "PinguDebugHooks")

    func body(content: Content) -> some View {
        if Self.enabled {
            content
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .scrollView) } action: { ChatProbe.shared.rows[id] = $0 }
                .onAppear { ChatProbe.shared.log("appear \(id)") }
                .onDisappear { ChatProbe.shared.rows[id] = nil; ChatProbe.shared.log("disappear \(id)") }
        } else {
            content
        }
    }
}
#endif

extension View {
    @ViewBuilder
    func unlessEmbedded<Content: View>(_ embedded: Bool, _ transform: (Self) -> Content) -> some View {
        if embedded {
            self
        } else {
            transform(self)
        }
    }
}
