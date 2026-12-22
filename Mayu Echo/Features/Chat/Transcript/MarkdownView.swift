import AppKit
import SwiftUI

/// Shows Markdown.
///
/// Its only input is the text, so SwiftUI skips it when the text hasn't changed. While one
/// reply streams, finished messages aren't parsed and laid out again.
struct MarkdownView: View {
    let text: String

    /// Text blocks next to each other become one run, so they can be selected together. Code
    /// and tables stand on their own.
    enum Segment {
        case text([MarkdownBlock])
        case block(MarkdownBlock)

        var first: MarkdownBlock {
            switch self {
            case .text(let blocks): return blocks[0]
            case .block(let block): return block
            }
        }

        var last: MarkdownBlock {
            switch self {
            case .text(let blocks): return blocks[blocks.count - 1]
            case .block(let block): return block
            }
        }
    }

    static func segments(of blocks: [MarkdownBlock]) -> [Segment] {
        var segments: [Segment] = []

        for block in blocks {
            if MarkdownText.isText(block), case .text(let run)? = segments.last {
                segments[segments.count - 1] = .text(run + [block])
            } else {
                segments.append(MarkdownText.isText(block) ? .text([block]) : .block(block))
            }
        }

        return segments
    }

    var body: some View {
        let segments = Self.segments(of: MarkdownParser.parse(text))

        VStack(alignment: .leading, spacing: 0) {
            // Identified by position. Random IDs would rebuild every block on each update,
            // which also clears any text the user has selected.
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                Group {
                    switch segment {
                    case .text(let blocks):
                        SelectableText(text: MarkdownText.attributedString(for: blocks) { spacing(before: $0, after: $1) })
                    case .block(let block):
                        MarkdownBlockView(block: block)
                    }
                }
                .padding(.top, index == 0 ? 0 : spacing(before: segment.first, after: segments[index - 1].last))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func spacing(before block: MarkdownBlock, after previous: MarkdownBlock) -> CGFloat {
        switch (previous, block) {
        case (.listItem, .listItem): return 6
        case (_, .heading(let level, _)): return level <= 2 ? 30 : 20
        // Room for the rule under a large heading.
        case (.heading(let level, _), _): return level <= 2 ? 20 : 8
        case (_, .code), (.code, _), (_, .table), (.table, _): return 14
        case (_, .rule), (.rule, _): return 18
        default: return 12
        }
    }
}

/// A block that stands on its own. Text blocks are drawn together by `SelectableText`.
private struct MarkdownBlockView: View {
    let block: MarkdownBlock

    var body: some View {
        switch block {
        case .code(let language, let text, let isClosed):
            CodeBlockView(language: language, code: text, isComplete: isClosed)

        case .table(let headers, let rows):
            MarkdownTableView(headers: headers, rows: rows)

        case .rule:
            Hairline()

        case .heading, .paragraph, .listItem, .quote:
            EmptyView()
        }
    }
}

enum InlineMarkdown {
    /// A table's cells are read again whenever its width changes, and on every update while
    /// a reply streams.
    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 2_000
        return cache
    }()

    private final class Box {
        let value: AttributedString

        init(_ value: AttributedString) {
            self.value = value
        }
    }

    static func attributed(_ text: String) -> AttributedString {
        if let cached = cache.object(forKey: text as NSString) {
            return cached.value
        }

        let styled = parse(text)
        cache.setObject(Box(styled), forKey: text as NSString)
        return styled
    }

    private static func parse(_ text: String) -> AttributedString {
        // `<br>` is the only way to break a line inside a cell.
        let text = text.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )

        guard var result = try? AttributedString(markdown: text, options: options) else {
            return AttributedString(text)
        }

        for run in result.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                // The size `naturalWidth` measures it at. Any bigger, and names wrap mid-word.
                result[run.range].font = .system(size: 11.5, design: .monospaced)
                result[run.range].backgroundColor = .mayuFill
            }

            // Underlined, because links are the same colour as the rest of the text.
            if run.link != nil {
                result[run.range].underlineStyle = .single
                result[run.range].foregroundColor = .primary
            }
        }

        return result
    }
}

/// Uses stacks with fixed column widths instead of `Grid`, which gets row heights wrong when
/// a row mixes short cells with long, wrapped ones.
private struct MarkdownTableView: View {
    let headers: [String]
    let rows: [[String]]

    /// The width the reply offers, so the table can fill it.
    @State private var available: CGFloat = 0

    /// The columns whose "High" and "Low" are severities, going by their headings.
    private var severityColumns: Set<Int> {
        Set(headers.indices.filter { Severity.isColumn(headers[$0]) })
    }

    var body: some View {
        let widths = TableLayout.columnWidths(natural: headers.indices.map(naturalWidth), available: available)

        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                row(headers, widths: widths, isHeader: true)
                    .background { Color.mayuFill }

                ForEach(Array(rows.enumerated()), id: \.offset) { _, cells in
                    Hairline()
                    row(cells, widths: widths, isHeader: false)
                }
            }
            .fixedSize()
            .mayuCard(fill: .mayuSurface, radius: 10)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
    }

    private func row(_ cells: [String], widths: [CGFloat], isHeader: Bool) -> some View {
        // By the first line of text, because `code` is smaller than the words beside it.
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            ForEach(Array(cells.enumerated()), id: \.offset) { index, cell in
                Group {
                    if !isHeader, severityColumns.contains(index), let label = Severity.label(cell) {
                        SeverityBadge(word: label.word, severity: label.severity)
                    } else {
                        Text(InlineMarkdown.attributed(cell))
                            .font(.system(size: isHeader ? 12 : 13, weight: isHeader ? .semibold : .regular))
                            .foregroundStyle(isHeader ? Color.mayuSecondary : Color.primary)
                            .lineSpacing(3)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, Self.cellPadding)
                .padding(.vertical, isHeader ? 8 : 10)
                .frame(width: index < widths.count ? widths[index] : 120, alignment: .leading)
            }
        }
    }

    static let cellPadding: CGFloat = 12

    /// The width a column takes with every cell on one line.
    private func naturalWidth(_ column: Int) -> CGFloat {
        let cells = ([headers] + rows).compactMap { column < $0.count ? $0[column] : nil }
        let font = NSFont.systemFont(ofSize: 13)
        let isSeverity = column < headers.count && Severity.isColumn(headers[column])
        let widest = cells.map { cell -> CGFloat in
            let key = "\(isSeverity)\u{1}\(cell)" as NSString

            // Measured once: the table asks again on every change of width.
            if let width = Self.widths.object(forKey: key) {
                return CGFloat(width.doubleValue)
            }

            let text = MarkdownText.inline(cell, font: font, color: .labelColor)
            // A badge's capsule is wider than its word.
            let width = ceil(text.size().width) + (isSeverity && Severity.label(cell) != nil ? 16 : 0)
            Self.widths.setObject(NSNumber(value: Double(width)), forKey: key)
            return width
        }.max() ?? 0

        return widest + Self.cellPadding * 2
    }

    private static let widths: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = 4_000
        return cache
    }()
}

/// How wide a table's columns are.
nonisolated enum TableLayout {
    /// Fills the width offered. Columns that fit on one line keep their width, and the others
    /// share what's left, so a long column wraps instead of a short one. When even that's too
    /// wide, the table scrolls sideways.
    ///
    /// - Parameter available: Zero before the width is known.
    static func columnWidths(natural: [CGFloat], available: CGFloat) -> [CGFloat] {
        guard !natural.isEmpty else {
            return []
        }

        guard available > 0 else {
            return natural.map { min($0, 300) }
        }

        let total = natural.reduce(0, +)

        // A small table stays compact instead of spreading a few words across the reply.
        if total <= available * 0.6 {
            return natural
        }

        // Everything fits: the extra goes to the columns in proportion to their width.
        if total <= available {
            return natural.map { $0 + (available - total) * $0 / total }
        }

        // Too wide: the narrow columns keep their width and the rest share what's left, but
        // none goes below a readable width.
        var widths = natural
        var open = Set(natural.indices)
        var budget = available

        while !open.isEmpty {
            let share = budget / CGFloat(open.count)
            let fitting = open.filter { natural[$0] <= share }

            if fitting.isEmpty {
                for index in open {
                    widths[index] = max(share, min(natural[index], 140))
                }

                break
            }

            for index in fitting {
                widths[index] = natural[index]
                budget -= natural[index]
                open.remove(index)
            }
        }

        return widths
    }
}

/// "High", "Medium" or "Low" in a table, as a coloured label.
private struct SeverityBadge: View {
    let word: String
    let severity: Severity

    var body: some View {
        Text(word)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(color.opacity(severity == .high || severity == .medium ? 0.14 : 0.1), in: Capsule())
            .fixedSize()
            .accessibilityLabel("Severity: \(word)")
    }

    private var color: Color {
        switch severity {
        case .high: .mayuRemoved
        case .medium: .mayuCaution
        case .low: .mayuSecondary
        case .info: .mayuTertiary
        }
    }
}
