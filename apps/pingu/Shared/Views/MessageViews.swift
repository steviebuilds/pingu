import MarkdownUI
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct UserMessageView: View {
    let message: ChatMessage
    @Environment(AppStore.self) private var store
    @State private var hovering = false

    var body: some View {
        TrailingFraction(fraction: 0.78) {
            VStack(alignment: .trailing, spacing: 6) {
                bubble
                    .reactionMenu(message)
                    #if os(macOS)
                    .overlay(alignment: .bottomLeading) {
                        // With no reactions yet, the add button waits beside the bubble until the pointer is over it.
                        if message.reactions.isEmpty, message.takesReactions {
                            AddReactionButton(message: message)
                                .offset(x: -(ReactionMetrics.target + 4))
                                .opacity(store.showsAddReaction(on: message.id, hovering: hovering) ? 1 : 0)
                                .animation(.easeOut(duration: 0.15), value: hovering)
                        }
                    }
                    #endif
                if !message.reactions.isEmpty {
                    ReactionBar(message: message, trailing: true)
                }
            }
            .opacity(message.isPending ? 0.65 : 1)
        }
        #if os(macOS)
        .onHover { hovering = $0 }
        #endif
    }

    @ViewBuilder
    private var bubble: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if let attachments = message.meta?.attachments, !attachments.isEmpty {
                let files = attachments.filter { $0.voice == nil && $0.video == nil }
                ForEach(Array(attachments.filter { $0.video != nil }.enumerated()), id: \.offset) { _, video in
                    SentVideoTile(message: message, ref: video)
                }
                // Pictures as thumbnails that open full size; other files as name chips.
                let pictures = files.compactMap { ref in
                    ref.isImage ? store.attachmentURL(ref, threadID: message.threadId).map { (url: $0, name: ref.name) } : nil
                }
                if !pictures.isEmpty {
                    SentImageRow(pictures: pictures)
                }
                let others = files.filter { ref in !pictures.contains { $0.name == ref.name } }
                if !others.isEmpty {
                    FlowChips(names: others.map(\.name))
                }
                ForEach(Array(attachments.filter { $0.voice != nil }.enumerated()), id: \.offset) { _, note in
                    VoiceNoteBubble(message: message, note: note)
                }
            }
            if !message.text.isEmpty {
                Text(message.text)
                    .font(ChatMetrics.bodyFont)
                    .lineSpacing(ChatMetrics.bodyLineSpacing)
                    .textSelection(.enabled)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.userBubble, in: RoundedRectangle(cornerRadius: Radius.bubble, style: .continuous))
            }
        }
    }
}

struct CollapsiblePill<Leading: View, Extra: View>: View {
    let messageID: String
    let text: String
    let label: String
    let hint: String
    var reactable: ChatMessage? = nil
    @ViewBuilder var leading: Leading
    @ViewBuilder var extra: Extra
    @State private var expanded = debugExpanded
    @State private var hovering = false
    @Environment(AppStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            pill
            #if os(macOS)
                .overlay(alignment: .trailing) {
                    if let message = reactable, message.reactions.isEmpty, message.takesReactions {
                        AddReactionButton(message: message)
                            .offset(x: ReactionMetrics.target + 4)
                            .opacity(store.showsAddReaction(on: message.id, hovering: hovering) ? 1 : 0)
                            .animation(.easeOut(duration: 0.15), value: hovering)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
            #endif

            if expanded {
                VStack(alignment: .leading, spacing: 10) {
                    MessageMarkdownView(id: messageID, text: text)
                    extra
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.cardSurface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(Color.cardEdge))
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var pill: some View {
        Button {
            withAnimation(.snappy(duration: 0.25)) { expanded.toggle() }
        } label: {
            HStack(spacing: 7) {
                leading
                Text(label)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.bold))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
            }
            .pillStyle()
            .padding(.leading, 7)
            .padding(.trailing, 10)
            .padding(.vertical, 6)
            .outlinedCard()
        }
        .buttonStyle(.plain)
        .accessibilityHint(expanded ? "Hides the \(hint)" : "Shows the full \(hint)")
    }
}

struct ReportMessageView: View, Equatable {
    let message: ChatMessage
    @Environment(AppStore.self) private var store

    nonisolated static func == (lhs: ReportMessageView, rhs: ReportMessageView) -> Bool {
        lhs.message == rhs.message
    }

    var body: some View {
        let sender = message.botSender ?? ""
        let report = message.reportBody
        let childID = message.meta?.childThreadId
        let failed = report.text.hasPrefix("FAILED:")
        CollapsiblePill(
            messageID: message.id,
            text: report.text,
            label: summary(sender: sender, title: report.title, failed: failed, isReport: childID != nil),
            hint: "report",
            reactable: message
        ) {
            BotAvatar(botID: sender, size: 16)
            if failed {
                Image(systemName: "exclamationmark.triangle.fill")
                    .imageScale(.small)
                    .foregroundStyle(.red)
            }
        } extra: {
            if let childID {
                Button {
                    store.openThread(childID)
                } label: {
                    Label("Open thread", systemImage: "arrow.up.right.square")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.brand)
            }
        }
    }

    private func summary(sender: String, title: String?, failed: Bool, isReport: Bool) -> String {
        let name = sender.isEmpty ? "A bot" : store.botName(sender)
        let verb = failed ? "failed" : isReport ? "reported back" : "sent a message"
        guard let title, !title.isEmpty else { return "\(name) \(verb)" }
        return "\(name) \(verb) · \(title)"
    }
}

struct SystemMessageView: View, Equatable {
    let message: ChatMessage
    let kind: SystemMessageKind

    nonisolated static func == (lhs: SystemMessageView, rhs: SystemMessageView) -> Bool {
        lhs.message == rhs.message && lhs.kind == rhs.kind
    }

    var body: some View {
        CollapsiblePill(
            messageID: message.id,
            text: message.text,
            label: kind.label,
            hint: "message",
            reactable: message
        ) {
            Image(systemName: kind.symbol)
                .imageScale(.small)
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
        } extra: {
            EmptyView()
        }
    }
}

private struct SentImageRow: View {
    let pictures: [(url: URL, name: String)]

    var body: some View {
        TrailingFlowLayout(spacing: 6) {
            ForEach(Array(pictures.enumerated()), id: \.offset) { _, picture in
                SentImageThumbnail(url: picture.url, name: picture.name)
            }
        }
    }
}

private struct SentImageThumbnail: View {
    let url: URL
    let name: String
    @State private var bitmap: ChatBitmap?
    @State private var failed = false

    static let height: CGFloat = 120

    init(url: URL, name: String) {
        self.url = url
        self.name = name
        _bitmap = State(initialValue: ChatImageLoader.shared.cached(url))
    }

    var body: some View {
        if failed {
            FlowChips(names: [name])
        } else {
            // The image's own shape, clamped so a panorama or a long screenshot stays a thumbnail.
            let size = bitmap?.pixelSize ?? ImageSizeMemory.size(for: url)
            let width = Self.height * min(2.4, max(0.5, size.map { $0.width / $0.height } ?? 1))
            PreviewableImage(url: url, image: picture(width: width), label: "Preview \(name)")
                .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                        .strokeBorder(Color.hairline, lineWidth: 0.5)
                )
                .task(id: url) {
                    guard bitmap == nil else { return }
                    // Three tries, as a reply's image gets.
                    for attempt in 0..<3 {
                        if attempt > 0 { try? await Task.sleep(for: .seconds(4 * attempt)) }
                        if Task.isCancelled { return }
                        if let loaded = await ChatImageLoader.shared.load(url) {
                            if !Task.isCancelled { bitmap = loaded }
                            return
                        }
                    }
                    if !Task.isCancelled { failed = true }
                }
        }
    }

    /// Filled and cropped to the thumbnail's box, so the tap target is the box and nothing more.
    private func picture(width: CGFloat) -> some View {
        Group {
            if let bitmap {
                Image(decorative: bitmap.cgImage, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else {
                Color.secondary.opacity(0.08)
            }
        }
        .frame(width: width, height: Self.height)
        .clipped()
    }
}

/// Lays its views out in rows, right-aligned, starting a new row when the next doesn't fit.
private struct TrailingFlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(for: subviews, width: proposal.width ?? .infinity)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(for: subviews, width: bounds.width) {
            var x = bounds.maxX - row.width
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private func rows(for subviews: Subviews, width: CGFloat) -> [(indices: [Int], width: CGFloat, height: CGFloat)] {
        var rows: [(indices: [Int], width: CGFloat, height: CGFloat)] = []
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            if var last = rows.last, last.width + spacing + size.width <= width {
                last.indices.append(index)
                last.width += spacing + size.width
                last.height = max(last.height, size.height)
                rows[rows.count - 1] = last
            } else {
                rows.append((indices: [index], width: size.width, height: size.height))
            }
        }
        return rows
    }
}

private struct FlowChips: View {
    let names: [String]

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(names.enumerated()), id: \.offset) { _, name in
                Label(name, systemImage: name.lowercased().hasSuffix(".png") || name.lowercased().hasSuffix(".jpg") || name.lowercased().hasSuffix(".jpeg") ? "photo" : "doc")
                    .font(.caption)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.userBubble, in: Capsule())
            }
        }
    }
}

struct AssistantMessageView: View, Equatable {
    let message: ChatMessage
    let streaming: Bool
    var continued = false
    /// Question ids this reply asks that a later message asks again: their cards shrink to one line.
    var supersededQuestions: Set<String> = []
    @Environment(AppStore.self) private var store
    @State private var hovering = false
    @State private var copied = false

    /// Finished replies skip re-rendering when other messages change.
    nonisolated static func == (lhs: AssistantMessageView, rhs: AssistantMessageView) -> Bool {
        lhs.streaming == rhs.streaming && lhs.continued == rhs.continued && lhs.message == rhs.message
            && lhs.supersededQuestions == rhs.supersededQuestions
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let questions = message.meta?.questions, !questions.isEmpty {
                // Only a finished reply carries `meta.questions` (a run that goes on can still count as streaming).
                // The reply without its question blocks, then a card per question (`text` keeps them as fallback
                // markdown for older apps, previews and Copy).
                let prose = message.meta?.body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !prose.isEmpty {
                    MessageMarkdownView(id: message.id, text: prose)
                        .reactionMenu(message, copyText: prose)
                }
                QuestionCardList(questions: questions, threadID: message.threadId, superseded: supersededQuestions)
                    .padding(.top, prose.isEmpty ? 0 : 6)
            } else if streaming {
                let shown = QuestionFence.streamingText(ReactLine.hidingLeading(message.text))
                if !shown.text.isEmpty {
                    MessageMarkdownView(id: message.id, text: shown.text)
                }
                if shown.writing {
                    Label("Writing a question…", systemImage: "questionmark.bubble")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                MessageMarkdownView(id: message.id, text: message.text)
                    .reactionMenu(message)
            }
            if !message.reactions.isEmpty {
                ReactionBar(message: message)
            }
            if floatsFooter {
                if let note = message.meta?.fast?.unavailableNote {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            } else {
                footer
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(macOS)
        .overlay(alignment: .topTrailing) {
            if floatsFooter {
                HStack(spacing: 10) { footerItems }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Color.raisedSurface, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.hairline))
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                    .offset(y: -15)
                    .opacity(copied || store.showsAddReaction(on: message.id, hovering: hovering) ? 1 : 0)
                    .animation(.easeOut(duration: 0.15), value: hovering)
            }
        }
        #endif
        .onHover { hovering = $0 }
    }

    private var floatsFooter: Bool {
        #if os(macOS)
        continued && !streaming
        #else
        false
        #endif
    }

    @ViewBuilder
    private var footer: some View {
        if streaming {
            TypingDots()
                .padding(.top, 2)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                footerActions
                #if os(macOS)
                .opacity(copied || store.showsAddReaction(on: message.id, hovering: hovering) ? 1 : 0)
                #endif
                .animation(.easeOut(duration: 0.15), value: hovering)
                if let note = message.meta?.fast?.unavailableNote {
                    // Secondary, not tertiary: tertiary is under 2:1 on a light background.
                    Text(note).foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .foregroundStyle(.tertiary)
        }
    }

    /// Copy, the model line and the fast badge. On one row when they fit; stacked when a large
    /// Dynamic Type size would otherwise make the row wider than the screen.
    @ViewBuilder
    private var footerActions: some View {
        #if os(iOS)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { footerItems }
            VStack(alignment: .leading, spacing: 6) { footerItems }
        }
        #else
        HStack(spacing: 10) { footerItems }
        #endif
    }

    @ViewBuilder
    private var footerItems: some View {
        Button {
            Clipboard.copy(message.text)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        } label: {
            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(.borderless)
        #if os(macOS)
        // Once the reply has reactions, the add button follows its pills instead.
        if message.reactions.isEmpty {
            AddReactionButton(message: message, glyph: 13)
                .frame(height: 16)
        }
        #endif
        if let meta = metaLine {
            Text(meta)
        }
        fastBadge
    }

    /// "Fast" when the reply really ran fast.
    @ViewBuilder
    private var fastBadge: some View {
        if message.meta?.fast?.ranFast == true {
            Label("Fast", systemImage: "bolt.fill")
                .foregroundStyle(Color.brand)
        }
    }

    private var metaLine: String? {
        guard let meta = message.meta else { return nil }
        var parts: [String] = []
        if let model = meta.model { parts.append(Labels.model(model, options: ModelOption.fallback)) }
        if let ms = meta.durationMs { parts.append(Labels.duration(ms: ms)) }
        if let account = meta.account { parts.append(account) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

struct ActivityGroupView: View {
    let activities: [ChatMessage]
    let live: Bool
    @State private var expanded = debugExpanded

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.snappy(duration: 0.25)) { expanded.toggle() }
            } label: {
                HStack(spacing: 7) {
                    if live {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "wrench.and.screwdriver")
                            .imageScale(.small)
                    }
                    Text(summary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .pillStyle()
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .outlinedCard()
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(activities) { activity in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: Self.icon(for: activity))
                                .frame(width: 14)
                                .foregroundStyle(.tertiary)
                            Text(activity.text)
                                .lineLimit(4)
                                .textSelection(.enabled)
                        }
                    }
                }
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.quietFill, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var summary: String {
        let count = activities.count
        if live, let last = activities.last {
            return "Working · \(last.text)"
        }
        return "Ran \(count) tool\(count == 1 ? "" : "s")"
    }

    static func icon(for activity: ChatMessage) -> String {
        let tool = activity.meta?.tool ?? String(activity.text.prefix { $0 != ":" && $0 != " " })
        switch tool.lowercased() {
        case "bash": return "terminal"
        case "read": return "doc.text"
        case "edit", "write", "multiedit", "notebookedit": return "pencil"
        case "grep", "glob": return "magnifyingglass"
        case "agent", "task": return "person.2"
        case "webfetch", "websearch": return "globe"
        case "todowrite": return "checklist"
        default: return activity.text.lowercased().contains("account") ? "person.crop.circle.badge.exclamationmark" : "wrench"
        }
    }
}

struct ErrorMessageView: View {
    let message: ChatMessage

    var body: some View {
        let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text == "Stopped" {
            Label("Stopped", systemImage: "stop.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.callout)
            .padding(12)
            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(Color.red.opacity(0.22)))
        }
    }
}

struct TypingDots: View {
    var body: some View {
        TypingDotsLayers()
            .frame(width: 26, height: 10)
            .accessibilityElement()
            .accessibilityLabel("Writing")
    }
}

/// Three dots fading in turn, drawn by Core Animation. The fade runs in the render server; a `TimelineView` here
/// re-rendered SwiftUI 30 times a second for as long as a bot was thinking.
private struct TypingDotsLayers {}

#if os(macOS)
extension TypingDotsLayers: NSViewRepresentable {
    func makeNSView(context: Context) -> TypingDotsView { TypingDotsView() }
    func updateNSView(_ view: TypingDotsView, context: Context) {}
}

private final class TypingDotsView: NSView {
    private let dots = (0..<3).map { index in
        let dot = CALayer()
        dot.frame = TypingDotsFade.frame(index)
        dot.cornerRadius = TypingDotsFade.frame(index).width / 2
        // A change of appearance recolours the dot at once, as it did in SwiftUI.
        dot.actions = ["backgroundColor": NSNull()]
        return dot
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        dots.forEach { layer?.addSublayer($0) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // Clicks go to whatever is underneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var wantsUpdateLayer: Bool { true }

    // Runs in the view's appearance, on first display and when light, dark or Increase Contrast changes.
    override func updateLayer() {
        let colour = NSColor.secondaryLabelColor.cgColor
        dots.forEach { $0.backgroundColor = colour }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { TypingDotsFade.start(dots) }
    }
}
#else
extension TypingDotsLayers: UIViewRepresentable {
    func makeUIView(context: Context) -> TypingDotsView { TypingDotsView() }
    func updateUIView(_ view: TypingDotsView, context: Context) {}
}

private final class TypingDotsView: UIView {
    private let dots = (0..<3).map { index in
        let dot = UIView(frame: TypingDotsFade.frame(index))
        // A dynamic colour, so UIKit follows light, dark and Increase Contrast itself.
        dot.backgroundColor = .secondaryLabel
        dot.layer.cornerRadius = TypingDotsFade.frame(index).width / 2
        return dot
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        dots.forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { TypingDotsFade.start(dots.map(\.layer)) }
    }
}
#endif

/// The fade, the same on Mac and iPhone: each dot rises from a quarter strength and back on half of a sine wave,
/// rests for the other half, and follows the dot before it by a fifth of a second.
private enum TypingDotsFade {
    static let period: CFTimeInterval = .pi / 2
    static let lag: CFTimeInterval = 0.2

    /// Six-point dots four points apart, in the middle of the 26 by 10 box. The same either way up.
    static func frame(_ index: Int) -> CGRect {
        CGRect(x: CGFloat(index) * 10, y: 2, width: 6, height: 6)
    }

    /// Starts each dot's fade unless it is already going.
    static func start(_ dots: [CALayer]) {
        let steps = 24
        let values = (0...steps).map { step in
            0.25 + 0.75 * max(0, sin(2 * .pi * Double(step) / Double(steps)))
        }
        // Whole periods back from now, so every set of dots on screen keeps the same beat.
        let now = CACurrentMediaTime()
        let start = now - now.truncatingRemainder(dividingBy: period) - period
        for (index, dot) in dots.enumerated() where dot.animation(forKey: "pulse") == nil {
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = values
            fade.duration = period
            fade.repeatCount = .infinity
            // A slow fade on a small dot looks the same at 20 frames a second, and the compositor does less work.
            fade.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 20, preferred: 20)
            // Kept when the app goes to the background, which otherwise strips running animations.
            fade.isRemovedOnCompletion = false
            fade.beginTime = dot.convertTime(start + Double(index) * lag, from: nil)
            dot.add(fade, forKey: "pulse")
        }
    }
}

struct TypingIndicator: View {
    let queued: Bool
    var helpers: ThreadHelpers? = nil

    var body: some View {
        if let helpers {
            let headline = helpers.waiting ? "Waiting on \(helpers.summary)" : queued ? "Queued, waiting for a free slot" : "Thinking…"
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(verbatim: " ")
                        .hidden()
                        .frame(width: 26)
                        .overlay { TypingDots() }
                    Text(verbatim: headline)
                        .lineLimit(HelperStatusLine.lineLimit)
                        .truncationMode(.tail)
                }
                #if os(macOS)
                .help(helpers.waiting ? headline : helpers.summary)
                #endif
                if !helpers.waiting {
                    HelperStatusLine(helpers: helpers)
                        .padding(.leading, 36)
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.vertical, 4)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(helpers.waiting ? headline : "\(queued ? "Queued, waiting for a free slot" : "Thinking"). \(helpers.summary)")
        } else {
            HStack(spacing: 10) {
                TypingDots()
                Text(queued ? "Queued, waiting for a free slot" : "Thinking…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
    }
}

struct HelperStatusLine: View {
    let helpers: ThreadHelpers

    #if os(macOS)
    static let lineLimit = 1
    #else
    static let lineLimit = 2
    #endif

    var body: some View {
        Text(verbatim: helpers.summary)
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(Self.lineLimit)
            .truncationMode(.tail)
            #if os(macOS)
            .help(helpers.summary)
            #endif
    }
}

#if DEBUG
/// Screenshots: `-PinguDebugExpand YES` opens report cards and tool activity.
private let debugExpanded = UserDefaults.standard.bool(forKey: "PinguDebugExpand")
#else
private let debugExpanded = false
#endif

struct TrailingFraction: Layout {
    var fraction: CGFloat

    private func childProposal(_ width: CGFloat?) -> ProposedViewSize {
        ProposedViewSize(width: width.map { $0.isFinite ? $0 * fraction : $0 }, height: nil)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let size = child.sizeThatFits(childProposal(proposal.width))
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? size.width
        return CGSize(width: width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let size = child.sizeThatFits(childProposal(bounds.width))
        child.place(at: CGPoint(x: bounds.maxX, y: bounds.minY), anchor: .topTrailing, proposal: ProposedViewSize(size))
    }
}

extension View {
    func outlinedCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        #if os(macOS)
        return overlay(shape.strokeBorder(Color.primary.opacity(0.12))).hoverFill(shape)
        #else
        return background(Color.quietFill, in: shape).overlay(shape.strokeBorder(Color.hairline)).contentShape(shape)
        #endif
    }

    func pillStyle() -> some View {
        #if os(macOS)
        font(.system(size: TypeScale.body)).foregroundStyle(.secondary)
        #else
        font(.callout).foregroundStyle(.secondary)
        #endif
    }
}
