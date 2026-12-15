import AppKit
import PDFKit

/// Lays out a document the agent wrote in Markdown, for `create_document`: a paginated PDF,
/// a Word file, a web page, or Markdown. The styling is a clean report style: a title and
/// date, a clear hierarchy of headings, real tables, shaded code and quotes, and page numbers.
@MainActor
enum DocumentRenderer {
    struct Rendered: Equatable {
        let data: Data
        /// For a PDF.
        let pageCount: Int?
    }

    enum RenderError: LocalizedError {
        case couldNotRender

        var errorDescription: String? {
            "The document couldn’t be laid out."
        }
    }

    static func render(_ request: DocumentTools.Request, date: Date = Date()) throws -> Rendered {
        let (title, blocks) = titleAndBlocks(of: request)

        switch request.format {
        case .pdf:
            return try pdf(from: attributedDocument(title: title, blocks: blocks, date: date), title: title)
        case .docx:
            let text = attributedDocument(title: title, blocks: blocks, date: date)
            let data = try text.data(
                from: NSRange(location: 0, length: text.length),
                documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML, .title: title]
            )
            return Rendered(data: data, pageCount: nil)
        case .html:
            return Rendered(data: Data(html(title: title, blocks: blocks, date: date).utf8), pageCount: nil)
        case .markdown:
            return Rendered(data: Data(markdown(title: title, content: request.content).utf8), pageCount: nil)
        }
    }

    /// The title, and the content without a first heading that only repeats it. Headings are
    /// renumbered so the highest one used is level 1, the document's main sections, whether
    /// they were written with `#` or `##`.
    static func titleAndBlocks(of request: DocumentTools.Request) -> (String, [MarkdownBlock]) {
        var blocks = MarkdownParser.parse(request.content)

        if case .heading(1, let text)? = blocks.first,
           text.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(request.title) == .orderedSame {
            blocks.removeFirst()
        }

        let highest = blocks.compactMap { block -> Int? in
            if case .heading(let level, _) = block { return level }
            return nil
        }.min() ?? 1

        blocks = blocks.map { block in
            if case .heading(let level, let text) = block {
                return .heading(level: level - highest + 1, text: text)
            }

            return block
        }

        return (request.title, blocks)
    }

    // MARK: - Style

    private enum Style {
        static let text = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1)
        static let secondary = NSColor(srgbRed: 0.42, green: 0.42, blue: 0.45, alpha: 1)
        static let quoteText = NSColor(srgbRed: 0.24, green: 0.24, blue: 0.26, alpha: 1)
        static let link = NSColor(srgbRed: 0.0, green: 0.38, blue: 0.78, alpha: 1)
        static let fill = NSColor(srgbRed: 0.965, green: 0.965, blue: 0.972, alpha: 1)
        static let headerFill = NSColor(srgbRed: 0.93, green: 0.93, blue: 0.95, alpha: 1)
        static let stripe = NSColor(srgbRed: 0.982, green: 0.982, blue: 0.987, alpha: 1)
        static let line = NSColor(srgbRed: 0.83, green: 0.83, blue: 0.86, alpha: 1)
        static let accent = NSColor(srgbRed: 0.20, green: 0.20, blue: 0.24, alpha: 1)

        static let bodySize: CGFloat = 10.5

        /// Helvetica Neue reads well in print, and Word everywhere knows a stand-in for it.
        static func font(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
            let name: String

            switch weight {
            case .bold, .heavy, .black: name = "HelveticaNeue-Bold"
            case .semibold, .medium: name = "HelveticaNeue-Medium"
            default: name = "HelveticaNeue"
            }

            return NSFont(name: name, size: size) ?? .systemFont(ofSize: size, weight: weight)
        }

        static func monospaced(_ size: CGFloat) -> NSFont {
            NSFont(name: "Menlo-Regular", size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
        }

        static func paragraph(
            before: CGFloat = 0,
            after: CGFloat = 7,
            lineHeight: CGFloat = 1.32,
            headIndent: CGFloat = 0,
            firstLineIndent: CGFloat = 0,
            tabStops: [CGFloat] = [],
            blocks: [NSTextBlock] = [],
            lists: [NSTextList] = []
        ) -> NSParagraphStyle {
            let style = NSMutableParagraphStyle()
            style.paragraphSpacingBefore = before
            style.paragraphSpacing = after
            style.lineHeightMultiple = lineHeight
            style.headIndent = headIndent
            style.firstLineHeadIndent = firstLineIndent
            style.tabStops = tabStops.map { NSTextTab(textAlignment: .left, location: $0) }
            style.textBlocks = blocks
            style.textLists = lists
            return style
        }
    }

    // MARK: - Rich text

    /// The whole document as rich text, for PDF and Word.
    static func attributedDocument(title: String, blocks: [MarkdownBlock], date: Date) -> NSAttributedString {
        let result = NSMutableAttributedString()

        func append(_ text: String, font: NSFont, color: NSColor? = nil, style: NSParagraphStyle) {
            result.append(NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: color ?? Style.text,
                .paragraphStyle: style,
                .ligature: 0
            ]))
        }

        // The title, the date under it, and a line.
        let titleBlock = fullWidthBlock()
        titleBlock.setWidth(1, type: .absoluteValueType, for: .border, edge: .maxY)
        titleBlock.setBorderColor(Style.line, for: .maxY)
        titleBlock.setWidth(12, type: .absoluteValueType, for: .padding, edge: .maxY)
        titleBlock.setWidth(16, type: .absoluteValueType, for: .margin, edge: .maxY)

        append(title + "\n", font: Style.font(24, weight: .bold), color: Style.accent, style: Style.paragraph(after: 4, lineHeight: 1.1, blocks: [titleBlock]))
        append(date.formatted(date: .long, time: .omitted) + "\n", font: Style.font(9.5), color: Style.secondary, style: Style.paragraph(after: 0, blocks: [titleBlock]))

        var listsByDepth: [Int: NSTextList] = [:]
        var extraSpace: CGFloat = 0

        for block in blocks {
            if case .listItem = block {} else {
                if !listsByDepth.isEmpty {
                    listsByDepth = [:]
                    extraSpace = 5
                }
            }

            switch block {
            case .heading(let level, let text):
                let size: CGFloat = [1: 17, 2: 14, 3: 12, 4: 11][level] ?? 10.5
                let before: CGFloat = [1: 16, 2: 13, 3: 10][level] ?? 8
                let style = Style.paragraph(before: before + extraSpace, after: 5, lineHeight: 1.15)
                let font = Style.font(size, weight: level <= 2 ? .bold : .semibold)
                result.append(inline(text, font: font, color: Style.accent, style: style))
                append("\n", font: font, style: style)

            case .paragraph(let text):
                let style = Style.paragraph(before: extraSpace)
                result.append(inline(text, font: Style.font(Style.bodySize), style: style))
                append("\n", font: Style.font(Style.bodySize), style: style)

            case .listItem(let marker, let depth, let text):
                let indent = 4 + CGFloat(depth) * 18
                let markerText: String
                let format: NSTextList.MarkerFormat

                switch marker {
                case .bullet:
                    markerText = ["•", "◦", "▪"][depth % 3]
                    format = [.disc, .circle, .square][depth % 3]
                case .number(let number):
                    markerText = "\(number)."
                    format = .decimal
                case .task(let isDone):
                    markerText = isDone ? "☑" : "☐"
                    format = .box
                case .continued:
                    markerText = ""
                    format = .disc
                }

                let list = listsByDepth[depth] ?? NSTextList(markerFormat: format, options: 0)
                listsByDepth[depth] = list
                listsByDepth = listsByDepth.filter { $0.key <= depth }
                let lists = (0...depth).compactMap { listsByDepth[$0] }

                let style = Style.paragraph(
                    before: extraSpace,
                    after: 3,
                    headIndent: indent + 16,
                    firstLineIndent: indent,
                    tabStops: [indent + 16],
                    lists: lists
                )
                append("\(markerText)\t", font: Style.font(Style.bodySize), color: Style.secondary, style: style)
                result.append(inline(text, font: Style.font(Style.bodySize), style: style))
                append("\n", font: Style.font(Style.bodySize), style: style)

            case .quote(let text):
                let quote = fullWidthBlock()
                quote.backgroundColor = Style.fill
                quote.setWidth(3, type: .absoluteValueType, for: .border, edge: .minX)
                quote.setBorderColor(Style.line, for: .minX)
                quote.setWidth(12, type: .absoluteValueType, for: .padding, edge: .minX)
                quote.setWidth(10, type: .absoluteValueType, for: .padding, edge: .maxX)
                quote.setWidth(7, type: .absoluteValueType, for: .padding, edge: .minY)
                quote.setWidth(7, type: .absoluteValueType, for: .padding, edge: .maxY)
                // Its background would also fill margins, so the space around it is
                // the paragraphs' around it.
                addSpace(before: 10, in: result)

                let lines = text.components(separatedBy: "\n").filter { !$0.isEmpty }
                for (index, line) in lines.enumerated() {
                    let style = Style.paragraph(after: index == lines.count - 1 ? 0 : 4, blocks: [quote])
                    result.append(inline(line, font: Style.font(Style.bodySize), color: Style.quoteText, style: style))
                    append("\n", font: Style.font(Style.bodySize), style: style)
                }

            case .code(_, let text, _):
                let code = fullWidthBlock()
                code.backgroundColor = Style.fill
                code.setWidth(0.5, type: .absoluteValueType, for: .border)
                code.setBorderColor(Style.line)
                code.setWidth(10, type: .absoluteValueType, for: .padding)
                addSpace(before: 6, in: result)

                var lines = text.components(separatedBy: "\n")
                while lines.count > 1, lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                    lines.removeLast()
                }

                for line in lines {
                    append(line + "\n", font: Style.monospaced(8.8), style: Style.paragraph(after: 0, lineHeight: 1.18, blocks: [code]))
                }

            case .table(let headers, let rows):
                appendTable(headers: headers, rows: rows, extraSpace: extraSpace, to: result)

            case .rule:
                let rule = fullWidthBlock()
                rule.setWidth(0.75, type: .absoluteValueType, for: .border, edge: .maxY)
                rule.setBorderColor(Style.line, for: .maxY)
                rule.setWidth(6 + extraSpace, type: .absoluteValueType, for: .margin, edge: .minY)
                rule.setWidth(12, type: .absoluteValueType, for: .margin, edge: .maxY)
                append(" \n", font: Style.font(2), style: Style.paragraph(after: 0, lineHeight: 1, blocks: [rule]))
            }

            switch block {
            case .listItem:
                break
            case .quote, .code:
                extraSpace = 10
            default:
                extraSpace = 0
            }
        }

        return result
    }

    /// Makes sure there's at least this much space under the last paragraph so far.
    private static func addSpace(before space: CGFloat, in result: NSMutableAttributedString) {
        guard result.length > 0 else {
            return
        }

        let text = result.string as NSString
        let last = text.paragraphRange(for: NSRange(location: max(text.length - 1, 0), length: 0))

        guard let style = result.attribute(.paragraphStyle, at: last.location, effectiveRange: nil) as? NSParagraphStyle,
              style.paragraphSpacing < space,
              style.textBlocks.isEmpty else {
            return
        }

        let roomier = style.mutableCopy() as! NSMutableParagraphStyle
        roomier.paragraphSpacing = space
        result.addAttribute(.paragraphStyle, value: roomier, range: last)
    }

    /// A block as wide as the page. Without a width, its background and borders aren't drawn.
    private static func fullWidthBlock() -> NSTextBlock {
        let block = NSTextBlock()
        block.setContentWidth(100, type: .percentageValueType)
        return block
    }

    private static func appendTable(headers: [String], rows: [[String]], extraSpace: CGFloat, to result: NSMutableAttributedString) {
        let columns = max(headers.count, rows.map(\.count).max() ?? 0)

        guard columns > 0 else {
            return
        }

        let table = NSTextTable()
        table.numberOfColumns = columns
        table.collapsesBorders = true
        table.hidesEmptyCells = false
        table.setContentWidth(100, type: .percentageValueType)
        table.setWidth(4 + extraSpace, type: .absoluteValueType, for: .margin, edge: .minY)
        table.setWidth(10, type: .absoluteValueType, for: .margin, edge: .maxY)

        let allRows = (headers.isEmpty ? [] : [headers]) + rows

        for (rowIndex, row) in allRows.enumerated() {
            let isHeader = rowIndex == 0 && !headers.isEmpty

            for column in 0..<columns {
                let cell = NSTextTableBlock(table: table, startingRow: rowIndex, rowSpan: 1, startingColumn: column, columnSpan: 1)
                cell.setWidth(0.5, type: .absoluteValueType, for: .border)
                cell.setBorderColor(Style.line)
                cell.setWidth(5, type: .absoluteValueType, for: .padding, edge: .minY)
                cell.setWidth(5, type: .absoluteValueType, for: .padding, edge: .maxY)
                cell.setWidth(7, type: .absoluteValueType, for: .padding, edge: .minX)
                cell.setWidth(7, type: .absoluteValueType, for: .padding, edge: .maxX)
                cell.backgroundColor = isHeader ? Style.headerFill : (rowIndex.isMultiple(of: 2) ? Style.stripe : nil)

                let style = Style.paragraph(after: 0, lineHeight: 1.2, blocks: [cell])
                let text = column < row.count ? row[column] : ""
                let font = Style.font(9.5, weight: isHeader ? .semibold : .regular)

                result.append(inline(text, font: font, color: isHeader ? Style.accent : Style.text, style: style))
                result.append(NSAttributedString(string: "\n", attributes: [.font: font, .paragraphStyle: style]))
            }
        }
    }

    /// Bold, italic, code, strikethrough and links within a line.
    static func inline(_ text: String, font: NSFont, color: NSColor? = nil, style: NSParagraphStyle) -> NSAttributedString {
        let color = color ?? Style.text
        let parsed = (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(text)
        let result = NSMutableAttributedString()
        let fonts = NSFontManager.shared

        for run in parsed.runs {
            var runFont = font
            // Without ligatures, so "offline" can be found and copied from the PDF as it's written.
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color, .paragraphStyle: style, .ligature: 0]

            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    runFont = Style.monospaced(font.pointSize * 0.88)
                    attributes[.backgroundColor] = Style.fill
                }

                if intent.contains(.stronglyEmphasized) {
                    runFont = fonts.convert(runFont, toHaveTrait: .boldFontMask)
                }

                if intent.contains(.emphasized) {
                    runFont = fonts.convert(runFont, toHaveTrait: .italicFontMask)
                }

                if intent.contains(.strikethrough) {
                    attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
            }

            if let link = run.link {
                attributes[.link] = link
                attributes[.foregroundColor] = Style.link
            }

            attributes[.font] = runFont
            result.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }

        return result
    }

    // MARK: - PDF

    /// Lays the text out on pages of the Mac's paper size, breaking only between lines, with
    /// the page number at the foot of each. Drawn directly, without the print system.
    static func pdf(from text: NSAttributedString, title: String) throws -> Rendered {
        let paper = NSPrintInfo.shared.paperSize.width > 0 ? NSPrintInfo.shared.paperSize : NSSize(width: 612, height: 792)
        let margins = NSEdgeInsets(top: 54, left: 58, bottom: 58, right: 58)
        let width = paper.width - margins.left - margins.right
        let pageHeight = paper.height - margins.top - margins.bottom

        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        layout.ensureLayout(for: container)

        let pages = pageRanges(in: layout, container: container, pageHeight: pageHeight)
        let data = NSMutableData()
        var mediaBox = CGRect(origin: .zero, size: paper)

        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, [
                  kCGPDFContextTitle as String: title,
                  kCGPDFContextCreator as String: "Mayu Echo"
              ] as CFDictionary) else {
            throw RenderError.couldNotRender
        }

        let previous = NSGraphicsContext.current
        defer { NSGraphicsContext.current = previous }

        for (index, page) in pages.enumerated() {
            context.beginPDFPage(nil)
            context.saveGState()
            // Top-down, as text is laid out.
            context.translateBy(x: 0, y: paper.height)
            context.scaleBy(x: 1, y: -1)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)

            let content = NSRect(x: margins.left, y: margins.top, width: width, height: page.height)
            context.saveGState()
            context.clip(to: content.insetBy(dx: -2, dy: -1))

            let origin = NSPoint(x: margins.left, y: margins.top - page.top)
            let glyphs = layout.glyphRange(
                forBoundingRect: NSRect(x: 0, y: page.top, width: width, height: page.height),
                in: container
            )
            layout.drawBackground(forGlyphRange: glyphs, at: origin)
            layout.drawGlyphs(forGlyphRange: glyphs, at: origin)
            context.restoreGState()

            if pages.count > 1 {
                let footer = NSMutableParagraphStyle()
                footer.alignment = .center
                NSAttributedString(string: "\(index + 1) / \(pages.count)", attributes: [
                    .font: Style.font(8.5),
                    .foregroundColor: Style.secondary,
                    .paragraphStyle: footer
                ]).draw(in: NSRect(x: margins.left, y: paper.height - margins.bottom / 2 - 6, width: width, height: 12))
            }

            context.restoreGState()
            context.endPDFPage()
        }

        context.closePDF()
        return Rendered(data: data as Data, pageCount: pages.count)
    }

    /// Where each page starts and how tall its text is. A page ends before a line that wouldn't
    /// fit whole, so no line is cut in half, even beside other cells of a table.
    static func pageRanges(in layout: NSLayoutManager, container: NSTextContainer, pageHeight: CGFloat) -> [(top: CGFloat, height: CGFloat)] {
        var lines: [(minY: CGFloat, maxY: CGFloat)] = []
        let all = layout.glyphRange(for: container)

        layout.enumerateLineFragments(forGlyphRange: all) { rect, _, _, _, _ in
            lines.append((rect.minY, rect.maxY))
        }

        let total = max(layout.usedRect(for: container).maxY, lines.map(\.maxY).max() ?? 0)
        var pages: [(top: CGFloat, height: CGFloat)] = []
        var top: CGFloat = 0

        while top < total - 0.5 || pages.isEmpty {
            var end = top + pageHeight

            // Move the end up above any line it would cut through.
            var moved = true
            while moved {
                moved = false
                for line in lines where line.minY < end && line.maxY > end + 0.5 && line.minY > top + 0.5 {
                    end = line.minY
                    moved = true
                }
            }

            // A line taller than a page can only be cut.
            if end <= top + 1 {
                end = top + pageHeight
            }

            pages.append((top, min(end, max(total, top + 1)) - top))
            top = end

            if pages.count > 2_000 {
                break
            }
        }

        return pages
    }

    // MARK: - Web page

    static func html(title: String, blocks: [MarkdownBlock], date: Date) -> String {
        var body = ""
        var openLists: [String] = []

        func closeLists(to depth: Int) {
            while openLists.count > depth {
                body += "</\(openLists.removeLast())>\n"
            }
        }

        for block in blocks {
            if case .listItem = block {} else {
                closeLists(to: 0)
            }

            switch block {
            case .heading(let level, let text):
                let tag = "h\(min(max(level + 1, 2), 6))"
                body += "<\(tag)>\(inlineHTML(text))</\(tag)>\n"
            case .paragraph(let text):
                body += "<p>\(inlineHTML(text))</p>\n"
            case .listItem(let marker, let depth, let text):
                let tag: String

                switch marker {
                case .number: tag = "ol"
                case .bullet, .task: tag = "ul"
                // In whatever list it continues.
                case .continued: tag = openLists.indices.contains(depth) ? openLists[depth] : "ul"
                }

                closeLists(to: depth + 1)

                while openLists.count < depth + 1 {
                    let start: String

                    if case .number(let number) = marker, number != 1, openLists.count == depth {
                        start = " start=\"\(number)\""
                    } else {
                        start = ""
                    }

                    body += "<\(tag)\(start)>\n"
                    openLists.append(tag)
                }

                switch marker {
                case .task(let isDone):
                    body += "<li class=\"task\"><input type=\"checkbox\" disabled\(isDone ? " checked" : "")> \(inlineHTML(text))</li>\n"
                case .continued:
                    body += "<li style=\"list-style: none\">\(inlineHTML(text))</li>\n"
                default:
                    body += "<li>\(inlineHTML(text))</li>\n"
                }
            case .quote(let text):
                body += "<blockquote>\(text.components(separatedBy: "\n").filter { !$0.isEmpty }.map { "<p>\(inlineHTML($0))</p>" }.joined())</blockquote>\n"
            case .code(let language, let text, _):
                let className = language.isEmpty ? "" : " class=\"language-\(escape(language))\""
                body += "<pre><code\(className)>\(escape(text.trimmingCharacters(in: .newlines)))</code></pre>\n"
            case .table(let headers, let rows):
                body += "<table>\n"
                if !headers.isEmpty {
                    body += "<thead><tr>" + headers.map { "<th>\(inlineHTML($0))</th>" }.joined() + "</tr></thead>\n"
                }
                body += "<tbody>\n" + rows.map { "<tr>" + $0.map { "<td>\(inlineHTML($0))</td>" }.joined() + "</tr>" }.joined(separator: "\n") + "\n</tbody>\n</table>\n"
            case .rule:
                body += "<hr>\n"
            }
        }

        closeLists(to: 0)

        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(title))</title>
        <style>
        :root { color-scheme: light dark; --text: #1d1d1f; --muted: #6e6e73; --line: #d2d2d7; --fill: #f5f5f7; --head: #ececf0; --link: #0062c4; }
        @media (prefers-color-scheme: dark) { :root { --text: #f2f2f4; --muted: #a1a1a6; --line: #3a3a3e; --fill: #1f1f22; --head: #2a2a2e; --link: #5aa6ff; } body { background: #141416; } }
        body { font: 16px/1.6 -apple-system, BlinkMacSystemFont, "Helvetica Neue", "Segoe UI", Roboto, sans-serif; color: var(--text); max-width: 760px; margin: 56px auto; padding: 0 24px; }
        header { border-bottom: 1px solid var(--line); padding-bottom: 14px; margin-bottom: 28px; }
        header h1 { font-size: 34px; line-height: 1.15; margin: 0 0 6px; letter-spacing: -0.02em; }
        header time { color: var(--muted); font-size: 14px; }
        h2 { font-size: 24px; margin: 36px 0 10px; letter-spacing: -0.01em; }
        h3 { font-size: 19px; margin: 28px 0 8px; }
        h4, h5, h6 { font-size: 16px; margin: 22px 0 6px; }
        p { margin: 0 0 12px; }
        a { color: var(--link); text-decoration: none; } a:hover { text-decoration: underline; }
        ul, ol { padding-left: 24px; margin: 0 0 14px; } li { margin: 3px 0; }
        li.task { list-style: none; margin-left: -22px; }
        code { font: 0.88em ui-monospace, Menlo, Consolas, monospace; background: var(--fill); padding: 0.1em 0.35em; border-radius: 4px; }
        pre { background: var(--fill); border: 1px solid var(--line); border-radius: 8px; padding: 14px 16px; overflow-x: auto; margin: 0 0 16px; }
        pre code { background: none; padding: 0; font-size: 13px; line-height: 1.5; }
        blockquote { margin: 0 0 16px; padding: 10px 16px; border-left: 3px solid var(--line); background: var(--fill); border-radius: 0 8px 8px 0; color: var(--muted); }
        blockquote p:last-child { margin-bottom: 0; }
        table { border-collapse: collapse; width: 100%; margin: 0 0 18px; font-size: 14.5px; }
        th, td { border: 1px solid var(--line); padding: 8px 10px; text-align: left; vertical-align: top; }
        th { background: var(--head); font-weight: 600; }
        tbody tr:nth-child(even) td { background: var(--fill); }
        hr { border: none; border-top: 1px solid var(--line); margin: 28px 0; }
        @media print { body { margin: 0; max-width: none; } pre, blockquote, table { break-inside: avoid; } }
        </style>
        </head>
        <body>
        <header><h1>\(escape(title))</h1><time>\(escape(date.formatted(date: .long, time: .omitted)))</time></header>
        <main>
        \(body)</main>
        </body>
        </html>
        """
    }

    /// Bold, italic, code, strikethrough and links within a line, as HTML.
    static func inlineHTML(_ text: String) -> String {
        guard let parsed = try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else {
            return escape(text)
        }

        var html = ""

        for run in parsed.runs {
            var piece = escape(String(parsed[run.range].characters))

            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) { piece = "<code>\(piece)</code>" }
                if intent.contains(.emphasized) { piece = "<em>\(piece)</em>" }
                if intent.contains(.stronglyEmphasized) { piece = "<strong>\(piece)</strong>" }
                if intent.contains(.strikethrough) { piece = "<del>\(piece)</del>" }
            }

            if let link = run.link {
                piece = "<a href=\"\(escape(link.absoluteString))\">\(piece)</a>"
            }

            html += piece
        }

        return html
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: - Markdown

    static func markdown(title: String, content: String) -> String {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = trimmed.prefix { $0 != "\n" }

        // It already starts with its title.
        if firstLine.hasPrefix("# "),
           firstLine.dropFirst(2).trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(title) == .orderedSame {
            return trimmed + "\n"
        }

        return "# \(title)\n\n\(trimmed)\n"
    }
}
