import AppKit
import SwiftUI

/// Every measurement of the sidebar at a given width. The sidebar has no modes: each value
/// eases in over its own range of widths, so the layout follows a drag continuously.
/// Narrowest it is an icon rail; widening, labels come in, then counts, then full rows.
struct SidebarLayout {
    let width: CGFloat
    let minWidth: CGFloat
    /// 0 while the chevron sits in the sidebar, 1 once it has flown to the thread list's toolbar. It is not
    /// derived from the width: it follows the toggle animation's own progress and rests at 0 or 1.
    let collapse: CGFloat

    /// Below this width the sidebar counts as narrow: the chevron expands rather than collapses, and it lives in
    /// the thread list's toolbar.
    static let breakpoint: CGFloat = 160

    /// 0 until `start`, 1 from `end`, eased in between.
    static func ramp(_ value: CGFloat, _ start: CGFloat, _ end: CGFloat) -> CGFloat {
        guard end > start else { return value >= end ? 1 : 0 }
        let t = min(max((value - start) / (end - start), 0), 1)
        return t * t * (3 - 2 * t)
    }

    private func mix(_ narrow: CGFloat, _ wide: CGFloat, _ t: CGFloat) -> CGFloat { narrow + (wide - narrow) * t }

    /// Highlight grows from the 50pt icon tile to the full row.
    var highlight: CGFloat { Self.ramp(width, minWidth, minWidth + 40) }
    /// Names slide and fade in beside the icons.
    var labels: CGFloat { Self.ramp(width, 136, 176) }
    /// Counts sit on the icon's corner, then cross over to the row's end.
    /// They take turns rather than overlap, so no half-faded badge is ever on both.
    var corner: CGFloat { 1 - Self.ramp(width, 146, 160) }
    var trailing: CGFloat { Self.ramp(width, 162, 184) }
    /// Rows settle to the full-sidebar layout: icons move to the left and the highlight spans the row.
    var full: CGFloat { Self.ramp(width, 190, 240) }
    /// Icon and row sizes are the same at every width (one size that works as the rail and as full rows), so
    /// nothing shrinks or grows as the sidebar is dragged. Only labels and counts change with the width.
    static let avatar: CGFloat = 32
    static let rowHeight: CGFloat = 42
    static let rowSpacing: CGFloat = 4
    var avatar: CGFloat { Self.avatar }
    var rowHeight: CGFloat { Self.rowHeight }
    var rowSpacing: CGFloat { Self.rowSpacing }
    var iconCenter: CGFloat { mix(minWidth / 2, 34, full) }
    var highlightInset: CGFloat { mix((minWidth - 50) / 2, 10, highlight) }
    var labelX: CGFloat { iconCenter + avatar / 2 + 10 }
}

struct MacSidebarView: View {
    @Environment(AppStore.self) private var store
    private let metrics = SidebarMetrics.shared
    /// The rows are buttons, so the sidebar as a whole takes the keyboard (on a click, or Tab) for ↑ and ↓.
    @FocusState private var keyboardHere: Bool
    var body: some View {
        GeometryReader { geometry in
            let layout = SidebarLayout(width: geometry.size.width, minWidth: metrics.minWidth, collapse: metrics.flight)
            let fullScreen = metrics.isFullScreen
            // In full screen the system may drop the title bar's space (or bring it back for a moment when the menu bar is
            // revealed). The content starts at the same place either way: whatever the inset leaves of the title bar's
            // height is added as padding, so nothing jumps and the chevron keeps its line.
            let titleSpace = fullScreen ? max(0, metrics.titlebarHeight - geometry.safeAreaInsets.top) : 0
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: layout.rowSpacing) {
                            questionsRow(layout)
                            SidebarDivider(layout: layout)
                            if let chief = store.chiefBot { botRow(chief, layout) }
                            if !store.leadBots.isEmpty { leads(layout) }
                        }
                        .padding(.top, 6 + titleSpace)
                        .padding(.bottom, 12)
                    }
                    bottomBar(layout)
                }

                // The chevron's glyph is drawn by `SidebarChevronGlyph`, above both columns, and its click target is
                // a view in the title bar (`TitlebarChevron`). Full screen has no title bar, so there this is the
                // target: a button in a row of its own at the top.
                if fullScreen {
                    let centre = SidebarChevronGlyph.centre(metrics)
                    SidebarToggleButton(active: true)
                        .frame(width: TitlebarChevron.size, height: TitlebarChevron.size)
                        .offset(x: centre.x - TitlebarChevron.size / 2, y: centre.y - TitlebarChevron.size / 2)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .ignoresSafeArea(.container, edges: .top)
                }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($keyboardHere)
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            move(press.key == .downArrow ? 1 : -1)
            return .handled
        }
        .background(SplitViewLocator())
        .onChange(of: metrics.minWidth) { SidebarWidth.applyLimits() }
        .navigationSplitViewColumnWidth(min: metrics.minWidth, ideal: SidebarWidth.launchWidth, max: SidebarWidth.maxWidth)
        .toolbar(removing: .sidebarToggle)
    }

    /// Every open question card across the threads, at the top.
    private func questionsRow(_ layout: SidebarLayout) -> some View {
        SidebarRow(layout: layout, title: "Questions", detail: nil, selected: store.sidebarSelection == .questions,
                   count: store.questionsOpenCount, prominent: true) {
            select(.questions)
        } icon: { size in
            Image(systemName: "questionmark.bubble.fill")
                .font(.system(size: size * 0.53, weight: .medium))
                .foregroundStyle(Color.brand)
        }
    }

    private func botRow(_ bot: Bot, _ layout: SidebarLayout) -> some View {
        SidebarRow(layout: layout, title: bot.name, detail: detail(for: bot), selected: store.sidebarSelection == .bot(bot.id),
                   count: store.needsYouCount(bot: bot.id), prominent: true, running: store.isBotRunning(bot.id)) {
            select(.bot(bot.id))
        } icon: { size in
            BotAvatar(botID: bot.id, size: size)
        }
        .contextMenu { Button("Bot Settings…", systemImage: "slider.horizontal.3") { store.editBot(bot.id) } }
    }

    private func leads(_ layout: SidebarLayout) -> some View {
        let collapsed = !store.leadsExpanded
        let selectedLead: Bool = {
            if case .bot(let id) = store.sidebarSelection { return store.isLead(id) }
            return false
        }()
        return VStack(spacing: layout.rowSpacing) {
            SidebarRow(layout: layout, title: "Leads", detail: leadsDetail, selected: collapsed && selectedLead,
                       count: collapsed ? store.leadsNeedsYouCount : 0, prominent: true, running: collapsed && store.leadsRunning,
                       disclosure: store.leadsExpanded) {
                withAnimation(.snappy(duration: 0.2)) { store.setLeadsExpanded(!store.leadsExpanded) }
                keyboardHere = true
            } icon: { size in
                Image(systemName: collapsed ? "person.3" : "person.3.fill")
                    .font(.system(size: size * 0.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            if store.leadsExpanded {
                VStack(spacing: layout.rowSpacing) {
                    ForEach(store.leadBots) { bot in botRow(bot, layout) }
                }
                .padding(.vertical, 4)
                .background {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                        .padding(.horizontal, layout.highlightInset - 6)
                }
                .transition(.opacity)
            }
        }
    }

    private func bottomBar(_ layout: SidebarLayout) -> some View {
        VStack(alignment: .leading, spacing: layout.rowSpacing) {
            let routinesUnread = store.routinesHaveUnread
            SidebarRow(layout: layout, title: "Routines", detail: routinesUnread ? "Unread runs" : nil,
                       selected: store.sidebarSelection == .routines, dot: routinesUnread) {
                select(.routines)
            } icon: { size in
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: size * 0.47, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            SidebarRow(layout: layout, title: "Artifacts", selected: store.sidebarSelection == .artifacts) {
                select(.artifacts)
            } icon: { size in
                Image(systemName: "doc.richtext")
                    .font(.system(size: size * 0.47, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            SidebarRow(layout: layout, title: "Archived", selected: store.sidebarSelection == .archived) {
                select(.archived)
            } icon: { size in
                Image(systemName: "archivebox")
                    .font(.system(size: size * 0.47, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            // The card is never narrower than 220pt. Held to the sidebar's width and lined up on the leading edge with
            // the rows above, it hangs past the trailing edge instead of widening the column, so the rows keep their
            // places and the offline bolt sits under their icons.
            SidebarConnection(layout: layout)
                .frame(width: layout.width, alignment: .leading)
        }
        .padding(.bottom, 6)
    }

    private func select(_ item: SidebarItem) {
        store.selectSidebar(item)
        keyboardHere = true
    }

    /// The rows ↑ and ↓ move between, top to bottom: the Leads row only opens and closes its group, so it is skipped.
    private var destinations: [SidebarItem] {
        var items: [SidebarItem] = [.questions]
        if let chief = store.chiefBot { items.append(.bot(chief.id)) }
        if store.leadsExpanded { items += store.leadBots.map { .bot($0.id) } }
        return items + [.routines, .artifacts, .archived]
    }

    private func move(_ offset: Int) {
        let items = destinations
        let target = store.sidebarSelection.flatMap { items.firstIndex(of: $0) }.map { $0 + offset } ?? (offset > 0 ? 0 : items.count - 1)
        guard items.indices.contains(target) else { return }
        ComposerTextView.pressMovedSidebar = true
        store.selectSidebar(items[target])
    }

    private var leadsDetail: String? {
        guard !store.leadsExpanded else { return "Click to hide" }
        var parts = Self.counts(needYou: store.leadsNeedsYouCount, unread: store.leadsUnreadOnlyCount)
        if store.leadsRunning { parts.append("running") }
        parts.append("click to show")
        return parts.joined(separator: " · ")
    }

    private func detail(for bot: Bot) -> String? {
        var parts = Self.counts(needYou: store.needsYouCount(bot: bot.id), unread: store.unreadOnlyCount(bot: bot.id))
        if store.isBotRunning(bot.id) { parts.append("running") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func counts(needYou: Int, unread: Int) -> [String] {
        var parts: [String] = []
        if needYou > 0 { parts.append("\(needYou) need\(needYou == 1 ? "s" : "") you") }
        if unread > 0 { parts.append("\(unread) unread") }
        return parts
    }
}

/// One row at any width: an icon that stays put, a name that fades in beside it, and counts
/// that start on the icon's corner and move to the row's end.
private struct SidebarRow<Icon: View>: View {
    let layout: SidebarLayout
    let title: String
    var detail: String?
    var selected = false
    var count = 0
    var prominent = false
    /// Puts the running dot on the icon (see `runningBadge`).
    var running = false
    /// Set for the Leads row only: whether its group is open.
    var disclosure: Bool?
    /// An unread dot instead of a count: Routines, while one of its runs is unread.
    var dot = false
    let action: () -> Void
    let icon: (CGFloat) -> Icon
    @State private var hovering = false
    @State private var anchor = AnchorBox()

    init(layout: SidebarLayout, title: String, detail: String? = nil, selected: Bool = false, count: Int = 0,
         prominent: Bool = false, running: Bool = false, disclosure: Bool? = nil, dot: Bool = false,
         action: @escaping () -> Void, @ViewBuilder icon: @escaping (CGFloat) -> Icon) {
        self.layout = layout
        self.title = title
        self.detail = detail
        self.selected = selected
        self.count = count
        self.prominent = prominent
        self.running = running
        self.disclosure = disclosure
        self.dot = dot
        self.action = action
        self.icon = icon
    }

    private var accessibilityText: String {
        detail.map { "\(title), \($0)" } ?? title
    }

    /// Room the name leaves for what sits at the row's end, claimed early so the two never touch.
    private var reserve: CGFloat {
        ((count > 0 ? 28 : 0) + (dot ? 16 : 0) + (disclosure != nil ? 16 : 0)) * min(1, layout.trailing * 3)
    }

    /// Hover labels cover for the names while they are not visible.
    private var needsHoverLabel: Bool { layout.labels < 0.5 }

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 12 - 4 * layout.full, style: .continuous)
                    .fill(selected ? Color.primary.opacity(0.13) : hovering ? Color.primary.opacity(0.06) : Color.clear)
                    .padding(.horizontal, layout.highlightInset)
                    .background(AnchorView(box: anchor))

                icon(layout.avatar)
                    .frame(width: layout.avatar, height: layout.avatar)
                    .runningBadge(running, size: layout.avatar)
                    .overlay(alignment: .topTrailing) {
                        if layout.corner > 0 {
                            RailBadge(count: count).offset(x: 8, y: -4).compositingGroup().opacity(layout.corner)
                            if dot { UnreadDot().offset(x: 4, y: -1).opacity(layout.corner) }
                        }
                    }
                    .padding(.leading, layout.iconCenter - layout.avatar / 2)

                Text(title)
                    .lineLimit(1)
                    .padding(.leading, layout.labelX)
                    .padding(.trailing, layout.highlightInset + 10 + reserve)
                    .opacity(layout.labels)
                    .offset(x: -8 * (1 - layout.labels))

                if layout.trailing > 0 {
                    HStack(spacing: 6) {
                        CountBadge(count: count, prominent: prominent)
                        if dot { UnreadDot() }
                        if let disclosure {
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .rotationEffect(.degrees(disclosure ? 90 : 0))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, layout.highlightInset + 10)
                    .compositingGroup()
                    .opacity(layout.trailing)
                    .offset(x: 8 * (1 - layout.trailing))
                }
            }
            .frame(height: layout.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onAppear { RailHoverLabel.anchors[title] = anchor }
        .onHover { inside in
            hovering = inside
            if inside, needsHoverLabel {
                RailHoverLabel.shared.show(title: title, detail: detail, anchor: anchor.view)
            } else {
                RailHoverLabel.shared.hide()
            }
        }
        .onChange(of: detail) { _, newDetail in
            // Keep an open label current (e.g. a run finishes while hovering).
            if hovering, needsHoverLabel { RailHoverLabel.shared.show(title: title, detail: newDetail, anchor: anchor.view, delay: 0) }
        }
        .onChange(of: needsHoverLabel) { _, needed in
            if !needed { RailHoverLabel.shared.hide() }
        }
        .onDisappear { if hovering { RailHoverLabel.shared.hide() } }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(disclosure.map { $0 ? "Expanded" : "Collapsed" } ?? "")
    }
}

/// The rule between Questions and the Chief of Staff. A short rule beside the rail that grows to the width of the rows as the
/// sidebar widens, in a slot of fixed height, so everything below sits in the same place at every width.
private struct SidebarDivider: View {
    let layout: SidebarLayout

    var body: some View {
        let leading = layout.iconCenter - 16 + (layout.highlightInset + 10 - (layout.iconCenter - 16)) * layout.full
        let width = 32 + (layout.width - 2 * (layout.highlightInset + 10) - 32) * layout.full
        Rectangle()
            .fill(.separator)
            .frame(width: max(32, width), height: 1)
            .padding(.leading, leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 13)
    }
}

/// Where the chevron is, for the three views that share it. Hover is reported by whichever real
/// control is under the pointer, so the glyph (drawn elsewhere) can show it.
@Observable
@MainActor
final class SidebarChevronState {
    static let shared = SidebarChevronState()
    var hovering = false
}

/// An invisible button that expands or collapses the sidebar, for full screen, where there is no title bar to
/// hold the chevron's click target (`TitlebarChevron`) and the chevron sits in a row at the top of the sidebar.
struct SidebarToggleButton: View {
    let active: Bool
    private let state = SidebarChevronState.shared
    /// The same answer `toggle()` acts on, so the label never disagrees with the click.
    private var narrow: Bool { SidebarMetrics.shared.isNarrow }

    var body: some View {
        Button {
            // The second click of a double-click is not a second toggle.
            if let event = NSApp.currentEvent, event.type == .leftMouseUp || event.type == .leftMouseDown, event.clickCount > 1 { return }
            SidebarWidth.toggle(fromChevron: true)
        } label: {
            Color.clear.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if !inside { state.hovering = false } else if active { state.hovering = true }
        }
        .onChange(of: active) { if !active { state.hovering = false } }
        .disabled(!active)
        .allowsHitTesting(active)
        .accessibilityHidden(!active)
        .help(narrow ? "Expand sidebar (⌃⌘S)" : "Collapse sidebar (⌃⌘S)")
        .accessibilityLabel(narrow ? "Expand Sidebar" : "Collapse Sidebar")
    }
}

/// The chevron itself, drawn once for every width, above the sidebar and the thread list. It rides along the
/// title-bar line from the sidebar's right edge (wide) to the thread list's toolbar, left of the title (narrow),
/// turning as it goes.
struct SidebarChevronGlyph: View {
    private let metrics = SidebarMetrics.shared
    private let state = SidebarChevronState.shared
    @Environment(\.appearsActive) private var appearsActive

    /// Distance from the thread list's left edge (the sidebar's edge plus the divider) to the title slot, measured
    /// from the slot's real view in the toolbar (the debug hook `chevronlog` prints it).
    static let slotInset: CGFloat = 19.5
    static let slotWidth: CGFloat = 28

    /// Where the glyph's centre is, in window points from the top-left. Wide: on the title-bar line at the sidebar's
    /// right edge, opposite the window buttons. Narrow: on the same line, left of the thread list's title. In between
    /// it rides along the line. In full screen it stays in the sidebar, on its own row.
    static func centre(_ metrics: SidebarMetrics) -> CGPoint {
        let width = metrics.width
        if metrics.isFullScreen {
            // Beside the sidebar's edge, or centred over the rail once it is narrow.
            let x = (width - 24) + (width / 2 - (width - 24)) * metrics.collapse
            return CGPoint(x: x, y: metrics.lineY)
        }
        let wide = width - 24
        let narrow = width + SidebarWidth.dividerThickness + slotInset + slotWidth / 2
        return CGPoint(x: wide + (narrow - wide) * metrics.flight, y: metrics.lineY)
    }

    var body: some View {
        let centre = Self.centre(metrics)
        Image(systemName: "chevron.right")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(appearsActive ? .secondary : .tertiary)
            .rotationEffect(.degrees(180 * (1 - metrics.collapse)))
            .frame(width: 30, height: 30)
            .background(Circle().fill(state.hovering ? Color.primary.opacity(0.08) : Color.clear))
            .animation(.easeOut(duration: 0.12), value: state.hovering)
            .offset(x: centre.x - 15, y: centre.y - 15)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .ignoresSafeArea()
            .background(TitlebarChevronHost(centre: centre, active: !metrics.isFullScreen))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The brand unread dot of the thread rows, ringed in the background colour so it reads on the rail's icon.
private struct UnreadDot: View {
    var body: some View {
        Circle()
            .fill(Color.brand)
            .frame(width: 8, height: 8)
            .overlay(Circle().strokeBorder(.background, lineWidth: 1).padding(-1))
            .accessibilityHidden(true)
    }
}

private struct RailBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text(count > 99 ? "99+" : "\(count)")
                .font(.system(size: 10, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .frame(minWidth: 17, minHeight: 17)
                .background(Capsule().fill(Color.accentFill))
                .overlay(Capsule().strokeBorder(.background, lineWidth: 1.5))
                .fixedSize()
        }
    }
}

/// Offline or reconnecting: a bolt beside the rail, the full card once there is room for it.
private struct SidebarConnection: View {
    @Environment(AppStore.self) private var store
    let layout: SidebarLayout
    /// The card's own height, measured at a width where it lays out normally.
    @State private var cardHeight: CGFloat = 0

    /// A connected app shows no card, and its (empty) height is never re-measured.
    private var cardShown: Bool { store.connectionProblem != nil || store.isConnecting || store.serverUpdating }

    /// Only a confirmed problem shows beside the rail; connecting waits for the full card.
    private var compactHeight: CGFloat { store.connectionProblem == nil ? 0 : 50 }

    var body: some View {
        ZStack(alignment: .top) {
            Button {
                store.reconnectNow()
            } label: {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
                    .frame(width: 44, height: 40)
            }
            .buttonStyle(.plain)
            .help(offlineHelp)
            .accessibilityLabel("Reconnect")
            .padding(.leading, layout.iconCenter - 22)
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(compactHeight > 0 ? 1 - layout.full : 0)
            .allowsHitTesting(layout.full < 0.5)

            ConnectionFooter()
                .frame(width: max(layout.width, 220))
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(layout.full)
                .allowsHitTesting(layout.full >= 0.5)
        }
        .frame(height: compactHeight + (cardShown ? cardHeight - compactHeight : -compactHeight) * layout.full, alignment: .top)
        .clipped()
    }

    private var offlineHelp: String {
        if let problem = store.connectionProblem { return "Offline: \(problem) Click to retry." }
        return "Connecting…"
    }
}
