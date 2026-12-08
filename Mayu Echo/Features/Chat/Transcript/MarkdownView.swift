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
        case (_, .heading(let level, _)): return level <= 2 ? 24 : 18
        case (.heading, _): return 8
        case (_, .code), (.code, _), (_, .table), (.table, _): return 14
        case (_, .rule), (.rule, _): return 18
        default: return 12
        }
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownBlock

    var body: some View {
        switch block {
        case .heading(let level, let text):
            InlineText(text, font: headingFont(level))
                .padding(.bottom, level == 1 ? 2 : 0)
                .accessibilityAddTraits(.isHeader)

        case .paragraph(let text):
            InlineText(text)

        case .listItem(let marker, let depth, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                ListMarkerView(marker: marker)
                    .frame(minWidth: 18, alignment: .trailing)

                InlineText(text)
            }
            .padding(.leading, CGFloat(depth) * 22)

        case .quote(let text):
            InlineText(text)
                .foregroundStyle(Color.mayuSecondary)
                .padding(.leading, 14)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(Color.mayuOutline)
                        .frame(width: 3)
                }

        case .code(let language, let text, let isClosed):
            CodeBlockView(language: language, code: text, isComplete: isClosed)

        case .table(let headers, let rows):
            MarkdownTableView(headers: headers, rows: rows)

        case .rule:
            Hairline()
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .system(size: 20, weight: .semibold)
        case 2: return .system(size: 17, weight: .semibold)
        case 3: return .system(size: 15, weight: .semibold)
        default: return .system(size: 14, weight: .semibold)
        }
    }
}

private struct ListMarkerView: View {
    let marker: MarkdownBlock.ListMarker

    var body: some View {
        switch marker {
        case .bullet:
            Text("•")
                .foregroundStyle(Color.mayuSecondary)
        case .number(let number):
            Text("\(number).")
                .monospacedDigit()
                .foregroundStyle(Color.mayuSecondary)
        case .task(let isDone):
            Image(systemName: isDone ? "checkmark.square.fill" : "square")
                .font(.system(size: 12))
                .foregroundStyle(Color.mayuSecondary)
                .accessibilityLabel(isDone ? "Done" : "Not done")
        }
    }
}

/// Text with bold, italic, `code`, and links.
private struct InlineText: View {
    let text: String
    let font: Font

    init(_ text: String, font: Font = .mayuBody) {
        self.text = text
        self.font = font
    }

    var body: some View {
        Text(InlineMarkdown.attributed(text))
            .font(font)
            .lineSpacing(4)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

enum InlineMarkdown {
    static func attributed(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )

        guard var result = try? AttributedString(markdown: text, options: options) else {
            return AttributedString(text)
        }

        for run in result.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                result[run.range].font = .system(size: 12.5, design: .monospaced)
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

    var body: some View {
        let widths = headers.indices.map(columnWidth)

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
    }

    private func row(_ cells: [String], widths: [CGFloat], isHeader: Bool) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(cells.enumerated()), id: \.offset) { index, cell in
                Text(InlineMarkdown.attributed(cell))
                    .font(.system(size: 13, weight: isHeader ? .semibold : .regular))
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(width: widths[index], alignment: .leading)
            }
        }
    }

    /// Based on the longest cell, within limits.
    private func columnWidth(_ column: Int) -> CGFloat {
        let longest = ([headers] + rows).map { $0[column].count }.max() ?? 0
        return min(max(CGFloat(longest) * 7 + 28, 96), 300)
    }
}
