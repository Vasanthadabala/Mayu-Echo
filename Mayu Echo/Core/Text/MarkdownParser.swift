import Foundation

/// A block of Markdown. Inline styles, like bold and links, stay in the text and are styled
/// when it's shown.
nonisolated enum MarkdownBlock: Equatable, Sendable {
    enum ListMarker: Equatable, Sendable {
        case bullet
        case number(Int)
        case task(isDone: Bool)
        /// A further paragraph of the item above, with no marker of its own.
        case continued
    }

    case heading(level: Int, text: String)
    case paragraph(String)
    case listItem(marker: ListMarker, depth: Int, text: String)
    case quote(String)
    /// `isClosed` is false while the block is still being written.
    case code(language: String, text: String, isClosed: Bool)
    case table(headers: [String], rows: [[String]])
    case rule
}

/// Parses the Markdown that models write. It works line by line, so it also handles a reply
/// that's still streaming.
nonisolated enum MarkdownParser {
    static func parse(_ text: String) -> [MarkdownBlock] {
        var parser = LineParser(lines: text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n"))
        return parser.parse()
    }

    private struct LineParser {
        let lines: [String]
        private var index = 0
        private var blocks: [MarkdownBlock] = []
        private var paragraph: [String] = []
        /// How far each open level of the list is indented.
        private var listIndents: [Int] = [] {
            didSet {
                if listIndents.isEmpty {
                    lastNumbers = [:]
                }
            }
        }
        /// The last number at each level of the list: as written, and as shown.
        private var lastNumbers: [Int: (written: Int, shown: Int)] = [:]

        init(lines: [String]) {
            self.lines = lines
        }

        mutating func parse() -> [MarkdownBlock] {
            while index < lines.count {
                parseLine()
            }

            endParagraph()
            return blocks
        }

        private mutating func parseLine() {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let indent = Self.indentation(of: line)

            if trimmed.isEmpty {
                endParagraph()
                index += 1
            } else if let fence = Self.openingFence(trimmed) {
                endParagraph()
                parseCode(fence: fence.marker, language: fence.language, indent: indent)
            } else if let heading = Self.heading(trimmed) {
                endBlock(with: heading)
            } else if Self.isRule(trimmed) {
                endBlock(with: .rule)
            } else if trimmed.hasPrefix(">") {
                endParagraph()
                parseQuote()
            } else if trimmed.contains("|"), index + 1 < lines.count,
                      Self.isTableSeparator(lines[index + 1]) {
                endParagraph()
                parseTable()
            } else if let item = Self.listItem(trimmed) {
                endParagraph()
                let depth = listDepth(forIndent: indent)
                blocks.append(.listItem(marker: numbered(item.marker, depth: depth), depth: depth, text: item.text))
                index += 1
            } else if indent > 0, paragraph.isEmpty, index > 0,
                      lines[index - 1].trimmingCharacters(in: .whitespaces).isEmpty,
                      blocks.last?.isInList ?? false,
                      let depth = listIndents.lastIndex(where: { $0 < indent }) {
                // An indented paragraph after a blank line is still part of the item above.
                blocks.append(.listItem(marker: .continued, depth: min(depth, 5), text: trimmed))
                index += 1
            } else if indent > 0, paragraph.isEmpty,
                      case .listItem(let marker, let depth, let text)? = blocks.last,
                      index > 0, !lines[index - 1].trimmingCharacters(in: .whitespaces).isEmpty {
                // An indented line right after a list item continues it.
                blocks[blocks.count - 1] = .listItem(marker: marker, depth: depth, text: text + " " + trimmed)
                index += 1
            } else {
                // Two spaces at the end of a line mean a line break.
                paragraph.append(line.hasSuffix("  ") ? trimmed + "\n" : trimmed)
                index += 1
            }
        }

        private mutating func endBlock(with block: MarkdownBlock) {
            endParagraph()
            listIndents = []
            blocks.append(block)
            index += 1
        }

        private mutating func endParagraph() {
            guard !paragraph.isEmpty else {
                return
            }

            let text = paragraph
                .reduce(into: "") { result, line in
                    result += (result.isEmpty || result.hasSuffix("\n") ? "" : " ") + line
                }
                .trimmingCharacters(in: .whitespacesAndNewlines)

            blocks.append(.paragraph(text))
            paragraph = []
            listIndents = []
        }

        private mutating func listDepth(forIndent indent: Int) -> Int {
            // Models indent by 2, 3, or 4 spaces, so compare with the items above instead of
            // expecting a particular amount.
            if !(blocks.last?.isListItem ?? false), indent == 0 {
                listIndents = []
            }

            while let last = listIndents.last, indent < last {
                listIndents.removeLast()
            }

            if listIndents.last.map({ indent > $0 + 1 }) ?? true {
                listIndents.append(indent)
            }

            return min(listIndents.count - 1, 5)
        }

        /// A list written "1. 1. 1." counts up, as Markdown means it to.
        private mutating func numbered(_ marker: MarkdownBlock.ListMarker, depth: Int) -> MarkdownBlock.ListMarker {
            // A deeper list starts again under each item.
            lastNumbers = lastNumbers.filter { $0.key <= depth }

            guard case .number(let written) = marker else {
                return marker
            }

            let shown = lastNumbers[depth].map { $0.written == written ? $0.shown + 1 : written } ?? written
            lastNumbers[depth] = (written, shown)
            return .number(shown)
        }

        private mutating func parseCode(fence: String, language: String, indent: Int) {
            var body: [String] = []
            var isClosed = false
            index += 1

            while index < lines.count {
                let line = lines[index]
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                index += 1

                // The closing fence has nothing after it and is at least as long, so a code
                // block can contain shorter fences.
                if trimmed.hasPrefix(fence), trimmed.allSatisfy({ $0 == fence.first }) {
                    isClosed = true
                    break
                }

                // Code inside a list is indented along with it.
                body.append(Self.removingIndentation(indent, from: line))
            }

            blocks.append(.code(
                language: language,
                text: body.joined(separator: "\n"),
                isClosed: isClosed
            ))
        }

        private mutating func parseQuote() {
            // Each line stays a line: models quote logs, verse and lists of points this way.
            var quote: [String] = []

            while index < lines.count {
                let trimmed = lines[index].trimmingCharacters(in: .whitespaces)

                guard trimmed.hasPrefix(">") else {
                    break
                }

                quote.append(trimmed.dropFirst().trimmingCharacters(in: .whitespaces))
                index += 1
            }

            listIndents = []
            blocks.append(.quote(quote.joined(separator: "\n").trimmingCharacters(in: .newlines)))
        }

        private mutating func parseTable() {
            let headers = Self.tableCells(lines[index])
            var rows: [[String]] = []
            index += 2

            while index < lines.count, lines[index].contains("|") {
                let cells = Self.tableCells(lines[index])
                // Give every row the same number of cells, so the columns line up.
                rows.append(headers.indices.map { cells.indices.contains($0) ? cells[$0] : "" })
                index += 1
            }

            listIndents = []
            blocks.append(.table(headers: headers, rows: rows))
        }

        // MARK: Recognizing lines

        private static func indentation(of line: String) -> Int {
            line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        }

        /// Removes up to `columns` of leading indentation, counting a tab as 4 like
        /// `indentation(of:)`. A tab is one character but 4 columns, so dropping `columns`
        /// characters would eat into the code itself.
        private static func removingIndentation(_ columns: Int, from line: String) -> String {
            var removed = 0
            var start = line.startIndex

            while start < line.endIndex, line[start] == " " || line[start] == "\t" {
                let width = line[start] == "\t" ? 4 : 1

                guard removed + width <= columns else {
                    break
                }

                removed += width
                start = line.index(after: start)
            }

            return String(line[start...])
        }

        private static func openingFence(_ line: String) -> (marker: String, language: String)? {
            guard let first = line.first, first == "`" || first == "~" else {
                return nil
            }

            let marker = String(line.prefix { $0 == first })
            let info = line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)

            // Text like ```code``` on a single line is inline code.
            guard marker.count >= 3, !info.contains("`") else {
                return nil
            }

            return (marker, info.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? "")
        }

        private static func heading(_ line: String) -> MarkdownBlock? {
            let level = line.prefix { $0 == "#" }.count
            let rest = line.dropFirst(level)

            guard (1...6).contains(level), rest.first?.isWhitespace == true else {
                return nil
            }

            return .heading(level: level, text: rest.trimmingCharacters(in: .whitespaces))
        }

        private static func isRule(_ line: String) -> Bool {
            let marks = line.filter { !$0.isWhitespace }

            guard marks.count >= 3, let first = marks.first, "-*_".contains(first) else {
                return false
            }

            return marks.allSatisfy { $0 == first }
        }

        private static func listItem(_ line: String) -> (marker: MarkdownBlock.ListMarker, text: String)? {
            for bullet in ["- ", "* ", "+ ", "• "] where line.hasPrefix(bullet) {
                let text = line.dropFirst(bullet.count).trimmingCharacters(in: .whitespaces)

                for (box, isDone) in [("[ ] ", false), ("[x] ", true), ("[X] ", true)] where text.hasPrefix(box) {
                    return (.task(isDone: isDone), String(text.dropFirst(box.count)))
                }

                return (.bullet, text)
            }

            let digits = line.prefix { $0.isASCII && $0.isNumber }
            let rest = line.dropFirst(digits.count)

            // More than three digits is more likely a year that starts a sentence.
            guard (1...3).contains(digits.count), let number = Int(digits),
                  rest.hasPrefix(". ") || rest.hasPrefix(") ") else {
                return nil
            }

            return (.number(number), rest.dropFirst(2).trimmingCharacters(in: .whitespaces))
        }

        /// The `|---|:--:|` line under a table's headers.
        private static func isTableSeparator(_ line: String) -> Bool {
            line.contains("-") && line.contains("|") && line.allSatisfy { "|-: \t".contains($0) }
        }

        private static func tableCells(_ line: String) -> [String] {
            var row = Substring(line.trimmingCharacters(in: .whitespaces))

            if row.hasPrefix("|") {
                row.removeFirst()
            }

            if row.hasSuffix("|"), !row.hasSuffix("\\|") {
                row.removeLast()
            }

            // A pipe inside a cell is written as \| or appears in `code`.
            var cells = [""]
            var isEscaped = false
            var isInCode = false

            for character in row {
                if isEscaped {
                    cells[cells.count - 1] += character == "|" ? "|" : "\\\(character)"
                    isEscaped = false
                } else if character == "\\" {
                    isEscaped = true
                } else if character == "|", !isInCode {
                    cells.append("")
                } else {
                    if character == "`" {
                        isInCode.toggle()
                    }

                    cells[cells.count - 1].append(character)
                }
            }

            if isEscaped {
                cells[cells.count - 1] += "\\"
            }

            return cells.map { $0.trimmingCharacters(in: .whitespaces) }
        }
    }
}

private nonisolated extension MarkdownBlock {
    var isListItem: Bool {
        if case .listItem = self {
            return true
        }

        return false
    }

    /// A list item, or code that follows one: what an indented paragraph can continue.
    var isInList: Bool {
        switch self {
        case .listItem, .code: true
        default: false
        }
    }
}
