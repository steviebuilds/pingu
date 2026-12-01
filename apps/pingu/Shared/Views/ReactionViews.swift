import SwiftUI
#if os(iOS)
import UIKit
#endif

enum ReactionEmoji {
    static let quick = ["👍", "❤️", "😂", "😮", "😬", "🔥", "🙏", "👀"]

    /// `text` when it is exactly one emoji: a single character with an emoji-presentation scalar, or an emoji scalar
    /// made one by U+FE0F, a skin tone, a keycap or a ZWJ. Letters, arrows and maths symbols give nil.
    static func single(_ text: String) -> String? {
        guard text.count == 1, let scalars = text.first?.unicodeScalars else { return nil }
        if scalars.contains(where: \.properties.isEmojiPresentation) { return text }
        // An emoji newer than Swift's tables: anything in the emoji planes passes, and the server decides.
        if scalars.contains(where: { (0x1F000...0x1FAFF).contains($0.value) }) { return text }
        let joins = scalars.contains { [0xFE0F, 0x20E3, 0x200D].contains($0.value) || (0x1F3FB...0x1F3FF).contains($0.value) }
        return joins && scalars.contains(where: \.properties.isEmoji) ? text : nil
    }

    /// Whether two spellings are the same emoji. The server stores ⭐ bare and ❤️ with U+FE0F, whichever was sent.
    static func same(_ a: String, _ b: String) -> Bool {
        a == b || a.unicodeScalars.filter { $0.value != 0xFE0F }.elementsEqual(b.unicodeScalars.filter { $0.value != 0xFE0F })
    }
}

/// Sizes that keep every reaction control a comfortable target: 28 pt on the Mac, 44 pt on the iPhone.
enum ReactionMetrics {
    #if os(iOS)
    static let target: CGFloat = 44
    static let pillHeight: CGFloat = 32
    static let emojiSize: CGFloat = 17
    #else
    static let target: CGFloat = 28
    static let pillHeight: CGFloat = 28
    static let emojiSize: CGFloat = 15
    #endif
}

/// "You and Chief of Staff": who reacted with one emoji, oldest first.
@MainActor
func reactionNames(_ reaction: MessageReaction, store: AppStore) -> String {
    let names = reaction.by.map { $0 == MessageReaction.owner ? "You" : store.botName($0) }
    return ListFormatter.localizedString(byJoining: names.isEmpty ? ["\(reaction.count)"] : names)
}

/// The reactions under a message: a pill per emoji, then the add button. Wraps onto more lines when they don't fit.
struct ReactionBar: View {
    let message: ChatMessage
    var trailing = false
    @Environment(AppStore.self) private var store

    var body: some View {
        ReactionFlow(spacing: 6, trailing: trailing) {
            ForEach(message.reactions, id: \.emoji) { reaction in
                ReactionPill(reaction: reaction, names: reactionNames(reaction, store: store)) {
                    store.toggleReaction(reaction.emoji, messageID: message.id, in: message.threadId)
                }
            }
            AddReactionButton(message: message)
        }
    }
}

private struct ReactionPill: View {
    let reaction: MessageReaction
    let names: String
    let action: () -> Void
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(reaction.emoji)
                    .font(.system(size: ReactionMetrics.emojiSize))
                Text(reaction.count, format: .number)
                    .font(.subheadline.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(reaction.mine ? Color.brand : Color.secondary)
            }
            .padding(.horizontal, 10)
            .frame(height: ReactionMetrics.pillHeight)
            .background(reaction.mine ? Color.brand.opacity(0.16) : Color.primary.opacity(0.04), in: Capsule())
            .overlay(
                Capsule().strokeBorder(reaction.mine ? Color.brand.opacity(0.75) : Color.primary.opacity(0.18),
                                       lineWidth: max(1 / displayScale, 0.5))
            )
            .frame(minHeight: ReactionMetrics.target)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(names)
        .accessibilityLabel("\(reaction.emoji) \(reaction.count), \(names)")
        .accessibilityAddTraits(reaction.mine ? .isSelected : [])
    }
}

extension AppStore {
    /// Whether a message's add button, which waits for the pointer on the Mac, shows: on hover or while its picker is open.
    func showsAddReaction(on messageID: String, hovering: Bool) -> Bool {
        #if DEBUG
        if debugReactionHover { return true }
        #endif
        return hovering || reactionPicker == messageID
    }
}

/// The smiley with a plus that opens Apple's emoji picker: the palette at the button on the Mac, the emoji keyboard on
/// the iPhone.
struct AddReactionButton: View {
    let message: ChatMessage
    var glyph: CGFloat = 17
    @Environment(AppStore.self) private var store

    var body: some View {
        Button {
            store.openReactionPicker(message.id)
        } label: {
            SmileyPlus(size: glyph)
                .frame(width: ReactionMetrics.target, height: ReactionMetrics.target)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help("Add reaction")
        .accessibilityLabel("Add reaction")
        #if os(macOS)
        .background(EmojiPaletteAnchor(messageID: message.id, open: store.reactionPicker == message.id,
                                       press: store.reactionPickerPress) { emoji in
            store.pickReaction(emoji, messageID: message.id, in: message.threadId)
        } closed: {
            if store.reactionPicker == message.id { store.reactionPicker = nil }
        })
        #endif
    }
}

extension AppStore {
    /// An add-reaction button pressed: its picker opens, or opens again if it is already open.
    func openReactionPicker(_ messageID: String) {
        reactionPicker = messageID
        reactionPickerPress += 1
    }

    func pickReaction(_ text: String, messageID: String, in threadID: String) {
        guard let emoji = ReactionEmoji.single(text) else { return }
        if reactionPicker == messageID { reactionPicker = nil }
        toggleReaction(emoji, messageID: messageID, in: threadID)
    }
}

/// SF Symbols has no smiley with a plus: `face.smiling` with its top-right corner cut away and a small plus there.
private struct SmileyPlus: View {
    let size: CGFloat

    var body: some View {
        let cut = size * 0.62
        let shift = size * 0.2
        Image(systemName: "face.smiling")
            .font(.system(size: size, weight: .regular))
            .mask {
                Rectangle()
                    .overlay(alignment: .topTrailing) {
                        Circle()
                            .frame(width: cut, height: cut)
                            .offset(x: shift, y: -shift)
                            .blendMode(.destinationOut)
                    }
                    .compositingGroup()
            }
            .overlay(alignment: .topTrailing) {
                Image(systemName: "plus")
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .offset(x: shift, y: -shift)
            }
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }
}

/// Lays its views out in rows from the leading or the trailing edge, starting a new row when the next doesn't fit.
private struct ReactionFlow: Layout {
    var spacing: CGFloat
    var trailing: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(for: subviews, width: proposal.width ?? .infinity)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(for: subviews, width: bounds.width) {
            var x = trailing ? bounds.maxX - row.width : bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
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

/// A reply streaming in may start with the bot's `REACT: <emoji>` line, which the server takes out once the reply is
/// done. Hidden from the live text, along with a first line that could still become one.
enum ReactLine {
    static func hidingLeading(_ text: String) -> String {
        let body = text.drop { $0.isWhitespace }
        guard let first = body.first, first == "R" || first == "*" else { return text }
        let lineEnd = body.firstIndex(of: "\n")
        let line = body[..<(lineEnd ?? body.endIndex)].replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard let lineEnd else {
            return line.isEmpty || "REACT:".hasPrefix(line) || (line.hasPrefix("REACT:") && emoji(after: line).count <= 1) ? "" : text
        }
        let rest = emoji(after: line)
        guard line.hasPrefix("REACT:"), rest.count == 1, rest.unicodeScalars.contains(where: { $0.properties.isEmoji }) else { return text }
        return String(body[body.index(after: lineEnd)...])
    }

    private static func emoji(after line: String) -> String {
        String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
    }
}

#if os(iOS)
extension View {
    /// Long-press a message: the quick reactions in a row, All Emoji… for the emoji keyboard, Copy, and who reacted.
    func reactionMenu(_ message: ChatMessage, copyText: String? = nil) -> some View {
        modifier(ReactionMenu(message: message, copyText: copyText ?? message.text))
    }
}

private struct ReactionMenu: ViewModifier {
    let message: ChatMessage
    let copyText: String
    @Environment(AppStore.self) private var store

    func body(content: Content) -> some View {
        if message.takesReactions {
            content.contextMenu {
                ControlGroup {
                    ForEach(ReactionEmoji.quick, id: \.self) { emoji in
                        Button {
                            store.toggleReaction(emoji, messageID: message.id, in: message.threadId)
                        } label: {
                            // The palette draws only the icon; the title is what VoiceOver reads.
                            Label {
                                Text(emoji)
                            } icon: {
                                Image(uiImage: EmojiImage.image(emoji))
                                    .renderingMode(.original)
                            }
                        }
                    }
                }
                .controlGroupStyle(.palette)
                Button("All Emoji…", systemImage: "face.smiling") {
                    // The emoji keyboard can't come up while the menu is still going away.
                    Task {
                        try? await Task.sleep(for: .milliseconds(450))
                        store.reactionPicker = message.id
                    }
                }
                if !copyText.isEmpty {
                    Button("Copy", systemImage: "doc.on.doc") { Clipboard.copy(copyText) }
                }
                if !message.reactions.isEmpty {
                    Section {
                        ForEach(message.reactions, id: \.emoji) { reaction in
                            Text("\(reaction.emoji)  \(reactionNames(reaction, store: store))")
                        }
                    }
                }
            }
        } else {
            content
        }
    }
}

/// Emoji drawn into images for the menu's row, which shows images rather than text.
@MainActor
private enum EmojiImage {
    private static var cache: [String: UIImage] = [:]

    static func image(_ emoji: String) -> UIImage {
        if let cached = cache[emoji] { return cached }
        let text = NSAttributedString(string: emoji, attributes: [.font: UIFont.systemFont(ofSize: 26)])
        let size = text.size()
        let image = UIGraphicsImageRenderer(size: CGSize(width: ceil(size.width), height: ceil(size.height)))
            .image { _ in text.draw(at: .zero) }
            .withRenderingMode(.alwaysOriginal)
        cache[emoji] = image
        return image
    }
}

#else
extension View {
    func reactionMenu(_ message: ChatMessage, copyText: String? = nil) -> some View { self }
}
#endif
