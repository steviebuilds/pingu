import Foundation
import MarkdownUI
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// Bot replies render as Markdown blocks (MarkdownUI) with GFM tables pulled out and drawn
// natively in a Grid. MarkdownUI's own tables measure themselves with anchors and geometry
// readers, which pinned the CPU and ate gigabytes on long tables while a reply streamed.

struct MarkdownTable {
    enum Alignment { case leading, center, trailing }
    var header: [AttributedString]
    var alignments: [Alignment]
    var rows: [[AttributedString]]
}

enum MessageBlock {
    case markdown(MarkdownContent)
    case table(MarkdownTable)
}

/// Parsed blocks per message, re-parsed only when that message's text changes.
@MainActor
final class MessageRenderCache {
    static let shared = MessageRenderCache()
    private var entries: [String: (length: Int, hash: Int, blocks: [MessageBlock])] = [:]

    func blocks(id: String, text: String) -> [MessageBlock] {
        let hash = text.hashValue
        if let entry = entries[id], entry.length == text.utf8.count, entry.hash == hash { return entry.blocks }
        let blocks = MarkdownBlockParser.parse(text)
        if entries.count > 2000 { entries.removeAll(keepingCapacity: true) }
        entries[id] = (text.utf8.count, hash, blocks)
        return blocks
    }
}

enum MarkdownBlockParser {
    static func parse(_ text: String) -> [MessageBlock] {
        let lines = text.components(separatedBy: "\n")
        var blocks: [MessageBlock] = []
        var buffer: [String] = []
        var fence: String?
        var index = 0

        func flush() {
            let chunk = buffer.joined(separator: "\n")
            if !chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                blocks.append(.markdown(MarkdownContent(chunk)))
            }
            buffer.removeAll()
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let marker = fenceMarker(trimmed) {
                if fence == nil {
                    fence = marker
                } else if let open = fence, marker.first == open.first, marker.count >= open.count,
                          trimmed.count == marker.count {
                    // Only a bare fence at least as long closes it, so a ```` block can show ``` lines.
                    fence = nil
                }
                buffer.append(line)
                index += 1
                continue
            }
            if fence == nil, index + 1 < lines.count, isRow(line),
               let alignments = delimiterRow(lines[index + 1]) {
                let header = cells(line)
                if header.count == alignments.count {
                    flush()
                    var rows: [[String]] = []
                    var next = index + 2
                    while next < lines.count, isRow(lines[next]) {
                        rows.append(cells(lines[next]))
                        next += 1
                    }
                    blocks.append(.table(makeTable(header: header, alignments: alignments, rows: rows)))
                    index = next
                    continue
                }
            }
            if fence == nil, isImageLine(line) {
                for image in line.matches(of: #/!\[[^\]\n]*\]\([^)\n]*\)/#) {
                    buffer += ["", String(image.output), ""]
                }
                index += 1
                continue
            }
            buffer.append(line)
            index += 1
        }
        flush()
        return blocks
    }

    /// A line holding only images, `![alt](url)`, indented less than a code block.
    private static func isImageLine(_ line: String) -> Bool {
        guard line.contains("![") else { return false }
        return line.wholeMatch(of: #/ {0,3}(?:!\[[^\]\n]*\]\([^)\n]*\)[ \t]*)+/#) != nil
    }

    /// The first table in a Markdown string (for MarkdownUI's table fallback).
    static func firstTable(in markdown: String) -> MarkdownTable? {
        for block in parse(markdown) {
            if case .table(let table) = block { return table }
        }
        return nil
    }

    /// The run of backticks or tildes that opens or closes a fenced code block.
    private static func fenceMarker(_ trimmed: String) -> String? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let run = trimmed.prefix { $0 == first }
        return run.count >= 3 ? String(run) : nil
    }

    private static func isRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.contains("|") else { return false }
        let indent = line.prefix { $0 == " " }.count
        return indent < 4
    }

    private static func delimiterRow(_ line: String) -> [MarkdownTable.Alignment]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|"), trimmed.contains("-") else { return nil }
        var alignments: [MarkdownTable.Alignment] = []
        for cell in cells(line) {
            guard !cell.isEmpty else { return nil }
            let left = cell.hasPrefix(":")
            let right = cell.hasSuffix(":")
            let core = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            guard !core.isEmpty, core.allSatisfy({ $0 == "-" }) else { return nil }
            alignments.append(left && right ? .center : right ? .trailing : .leading)
        }
        return alignments.isEmpty ? nil : alignments
    }

    /// Splits a pipe row into cells. `\|` is a literal pipe, as in GFM.
    private static func cells(_ line: String) -> [String] {
        var content = Substring(line.trimmingCharacters(in: .whitespaces))
        if content.hasPrefix("|") { content = content.dropFirst() }
        if content.hasSuffix("|") && !content.hasSuffix("\\|") { content = content.dropLast() }
        var result: [String] = []
        var current = ""
        var escaped = false
        for character in content {
            if escaped {
                if character != "|" { current.append("\\") }
                current.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "|" {
                result.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
        }
        if escaped { current.append("\\") }
        result.append(current.trimmingCharacters(in: .whitespaces))
        return result
    }

    private static func makeTable(header: [String], alignments: [MarkdownTable.Alignment], rows: [[String]]) -> MarkdownTable {
        let columns = alignments.count
        func normalise(_ row: [String]) -> [AttributedString] {
            (0..<columns).map { column in inline(column < row.count ? row[column] : "") }
        }
        return MarkdownTable(header: normalise(header), alignments: alignments, rows: rows.map(normalise))
    }

    private static func inline(_ text: String) -> AttributedString {
        let prepared = text
            .replacingOccurrences(of: "<br>", with: "\n")
            .replacingOccurrences(of: "<br/>", with: "\n")
            .replacingOccurrences(of: "<br />", with: "\n")
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        return (try? AttributedString(markdown: prepared, options: options)) ?? AttributedString(prepared)
    }
}

/// A bot reply: cached blocks, tables drawn natively.
struct MessageMarkdownView: View {
    let id: String
    let text: String

    var body: some View {
        let blocks = MessageRenderCache.shared.blocks(id: id, text: text)
        VStack(alignment: .leading, spacing: Space.m) {
            ForEach(blocks.indices, id: \.self) { index in
                switch blocks[index] {
                case .markdown(let content):
                    Markdown(content)
                        .markdownTheme(.pingu)
                        .markdownImageProvider(PreviewableImageProvider())
                        .markdownInlineImageProvider(ChatInlineImageProvider())
                case .table(let table):
                    MarkdownTableView(table: table)
                }
            }
        }
        .environment(\.linkedImageURLs, ImagePreviewer.linkedImageURLs(in: text))
        .textSelection(.enabled)
    }
}

struct MarkdownTableView: View {
    let table: MarkdownTable
    /// The cells' font size, which follows Dynamic Type, for measuring their words.
    @ScaledMetric(relativeTo: .body) private var bodySize = ChatMetrics.bodySize

    private let rule = Color.hairline

    var body: some View {
        #if os(iOS)
        // A table that can't fit even with wrapped cells (a large Dynamic Type size) scrolls sideways
        // instead of making the whole chat wider than the screen.
        ViewThatFits(in: .horizontal) {
            grid
            ScrollView(.horizontal) { grid }
        }
        #else
        grid
        #endif
    }

    /// iPhone: an unsized grid (ViewThatFits' test, the sideways scroller) wraps to its narrowest.
    private var narrowestWhenUnsized: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }

    @ViewBuilder private var grid: some View {
        let columns = table.alignments.count
        let rowCount = table.rows.count + 1
        TableLayout(
            columns: columns, rows: rowCount, alignments: table.alignments, minimumWidths: minimumWidths,
            narrowestWhenUnsized: narrowestWhenUnsized
        ) {
            ForEach(0..<rowCount, id: \.self) { row in
                rowBackground(row)
                ForEach(0..<columns, id: \.self) { column in
                    Text(row == 0 ? table.header[column] : table.rows[row - 1][column])
                        .font(ChatMetrics.bodyFont.weight(row == 0 ? .semibold : .regular))
                        .multilineTextAlignment(textAlignment(column))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
            }
            ForEach(0..<max(columns - 1, 0), id: \.self) { _ in
                rule
            }
        }
        .overlay(RoundedRectangle(cornerRadius: Radius.row, style: .continuous).strokeBorder(rule, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
    }

    /// A column never gets narrower than its longest word, so short columns like "Q7" don't wrap
    /// mid-word when the table is squeezed. Words are measured in the fonts the cells are drawn with:
    /// the old estimate (characters × 0.62 em) ran about a third wide, so tables that fit when wrapped
    /// scrolled sideways on iPhone.
    private var minimumWidths: [CGFloat] {
        TableWordWidths.minimums(table, size: bodySize).map { $0 + 20 } // + the cell's horizontal padding
    }

    private func rowBackground(_ row: Int) -> some View {
        let shade: Double = row == 0 ? 1 : (row % 2 == 0 ? 0.5 : 0)
        return Color.quietFill.opacity(shade)
            .overlay(alignment: .top) {
                if row > 0 { rule.frame(height: 0.5) }
            }
    }

    private func textAlignment(_ column: Int) -> TextAlignment {
        switch table.alignments[column] {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
}

/// Each column's widest word (split at whitespace, as the cells wrap), measured in the font its cell is
/// drawn with: semibold in the header, bold for **strong** runs, monospaced for `code`. Capped, so one
/// long URL can't claim the whole table.
@MainActor
enum TableWordWidths {
    #if os(macOS)
    private typealias PlatformFont = NSFont
    #else
    private typealias PlatformFont = UIFont
    #endif

    private struct Key: Hashable {
        let size: CGFloat
        let cells: [[AttributedString]]
    }

    private static var cache: [Key: [CGFloat]] = [:]

    static func minimums(_ table: MarkdownTable, size: CGFloat) -> [CGFloat] {
        let key = Key(size: size, cells: [table.header] + table.rows)
        if let hit = cache[key] { return hit }
        let cap = 24 * 0.62 * size
        let widths = (0..<table.alignments.count).map { column in
            var widest: CGFloat = 0
            for (row, cells) in key.cells.enumerated() where column < cells.count {
                widest = max(widest, widestWord(cells[column], header: row == 0, size: size))
            }
            return min(ceil(widest) + 1, cap)
        }
        if cache.count > 200 { cache.removeAll() }
        cache[key] = widths
        return widths
    }

    private static func widestWord(_ cell: AttributedString, header: Bool, size: CGFloat) -> CGFloat {
        let text = NSMutableAttributedString()
        for run in cell.runs {
            let intent = run.inlinePresentationIntent ?? []
            let weight: PlatformFont.Weight = intent.contains(.stronglyEmphasized) ? .bold : (header ? .semibold : .regular)
            let font: PlatformFont = intent.contains(.code)
                ? .monospacedSystemFont(ofSize: size, weight: weight)
                : .systemFont(ofSize: size, weight: weight)
            text.append(NSAttributedString(string: String(cell[run.range].characters), attributes: [.font: font]))
        }
        let string = text.string
        return string.ranges(of: #/\S+/#).map { range in
            text.attributedSubstring(from: NSRange(range, in: string)).size().width
        }.max() ?? 0
    }
}

/// Sizes columns to their content (wrapping when space runs out) and stretches row
/// backgrounds and column rules across the table. Subviews, in order: for each row a
/// background then one view per cell; then one rule per column boundary.
struct TableLayout: Layout {
    let columns: Int
    let rows: Int
    let alignments: [MarkdownTable.Alignment]
    let minimumWidths: [CGFloat]
    /// Given no width, use each column's minimum instead of its one-line width.
    var narrowestWhenUnsized = false

    struct Cache {
        var proposedWidth: CGFloat?
        var widths: [CGFloat] = []
        var heights: [CGFloat] = []
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) { cache = Cache() }

    private func cell(_ row: Int, _ column: Int) -> Int { row * (columns + 1) + 1 + column }
    private func background(_ row: Int) -> Int { row * (columns + 1) }
    private var firstRule: Int { rows * (columns + 1) }

    private func measure(_ proposal: ProposedViewSize, _ subviews: Subviews, _ cache: inout Cache) {
        let available = proposal.width
        if !cache.widths.isEmpty, cache.proposedWidth == available { return }
        guard columns > 0, subviews.count >= firstRule else { return }
        var ideal = [CGFloat](repeating: 0, count: columns)
        var minimum = ideal
        for row in 0..<rows {
            for column in 0..<columns {
                let view = subviews[cell(row, column)]
                ideal[column] = max(ideal[column], view.sizeThatFits(.unspecified).width)
            }
        }
        for column in 0..<columns {
            // Narrow columns (IDs, numbers, short labels) never wrap.
            let floor = column < minimumWidths.count ? max(minimumWidths[column], 80) : 80
            minimum[column] = ideal[column] <= 120 ? ideal[column] : min(ideal[column], floor)
        }
        var widths = ideal
        let totalIdeal = ideal.reduce(0, +)
        if narrowestWhenUnsized, !(available?.isFinite ?? false) {
            widths = minimum
        } else if let available, available.isFinite, totalIdeal > available {
            let totalMinimum = minimum.reduce(0, +)
            if totalMinimum >= available {
                widths = minimum.map { $0 * available / max(totalMinimum, 1) }
            } else {
                // Like a browser's auto table layout: everyone gets their minimum, then the
                // spare width goes to the columns that want the most extra.
                let wants = (0..<columns).map { ideal[$0] - minimum[$0] }
                let totalWant = wants.reduce(0, +)
                let spare = available - totalMinimum
                widths = (0..<columns).map { column in
                    minimum[column] + (totalWant > 0 ? spare * wants[column] / totalWant : spare / CGFloat(columns))
                }
            }
        }
        var heights = [CGFloat](repeating: 0, count: rows)
        for row in 0..<rows {
            for column in 0..<columns {
                let size = subviews[cell(row, column)].sizeThatFits(ProposedViewSize(width: widths[column], height: nil))
                heights[row] = max(heights[row], size.height)
            }
        }
        cache.proposedWidth = available
        cache.widths = widths
        cache.heights = heights
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        measure(proposal, subviews, &cache)
        return CGSize(width: cache.widths.reduce(0, +), height: cache.heights.reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        measure(proposal, subviews, &cache)
        guard cache.widths.count == columns, cache.heights.count == rows else { return }
        var y = bounds.minY
        for row in 0..<rows {
            let height = cache.heights[row]
            subviews[background(row)].place(
                at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: height)
            )
            var x = bounds.minX
            for column in 0..<columns {
                let width = cache.widths[column]
                let cellProposal = ProposedViewSize(width: width, height: nil)
                switch alignments[column] {
                case .leading:
                    subviews[cell(row, column)].place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: cellProposal)
                case .center:
                    subviews[cell(row, column)].place(at: CGPoint(x: x + width / 2, y: y), anchor: .top, proposal: cellProposal)
                case .trailing:
                    subviews[cell(row, column)].place(at: CGPoint(x: x + width, y: y), anchor: .topTrailing, proposal: cellProposal)
                }
                x += width
            }
            y += height
        }
        var x = bounds.minX
        for column in 0..<max(columns - 1, 0) {
            x += cache.widths[column]
            subviews[firstRule + column].place(
                at: CGPoint(x: x, y: bounds.minY), anchor: .top,
                proposal: ProposedViewSize(width: 0.5, height: bounds.height)
            )
        }
    }
}

/// MarkdownUI fallback for any table the splitter didn't catch (e.g. inside a list):
/// same native view, never MarkdownUI's anchor-based table.
struct MarkdownTableFallback: View {
    let markdown: String

    var body: some View {
        if let table = MarkdownBlockParser.firstTable(in: markdown) {
            MarkdownTableView(table: table)
        } else {
            Text(markdown)
                .font(.system(size: ChatMetrics.bodySize * 0.9, design: .monospaced))
        }
    }
}
