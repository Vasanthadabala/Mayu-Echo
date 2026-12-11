import AppKit
import SwiftUI

/// Text that can be selected across paragraphs, copied, and dragged out, like a document.
///
/// SwiftUI's own selection stops at the edge of each `Text`, so a reply drawn as separate
/// paragraphs, headings, and list items couldn't be selected in one go. This is one AppKit text
/// view for the whole run of text.
struct SelectableText: NSViewRepresentable {
    let text: NSAttributedString
    /// Takes only the width the text needs, like a chat bubble, instead of all that's offered.
    var hugsWidth = false
    @Environment(\.findHighlight) private var findHighlight

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> FittingTextView {
        let textView = FittingTextView(usingTextLayoutManager: false)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = false
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.linkTextAttributes = [
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .foregroundColor: NSColor.labelColor,
            .cursor: NSCursor.pointingHand
        ]
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.textStorage?.setAttributedString(text)
        context.coordinator.highlight(findHighlight, in: textView, textChanged: true)
        return textView
    }

    func updateNSView(_ textView: FittingTextView, context: Context) {
        // Only when it's really different, so a selection isn't cleared for nothing.
        let textChanged = textView.textStorage?.isEqual(to: text) != true

        if textChanged {
            textView.textStorage?.setAttributedString(text)
        }

        context.coordinator.highlight(findHighlight, in: textView, textChanged: textChanged)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: FittingTextView, context: Context) -> CGSize? {
        let offered = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 10_000
        let size = context.coordinator.size(of: text, width: offered)
        return CGSize(width: hugsWidth ? min(size.width, offered) : offered, height: size.height)
    }

    /// Measures without touching the view, and remembers the last answer, since SwiftUI asks
    /// often with the same width.
    final class Coordinator {
        private var last: (text: NSAttributedString, width: CGFloat, size: CGSize)?
        private var highlighted = ""

        /// Marks every place the text being looked for appears. The marks are drawn over the
        /// text without changing it, so its size and any selection stay as they are.
        func highlight(_ query: String, in textView: NSTextView, textChanged: Bool) {
            guard query != highlighted || (textChanged && !query.isEmpty) else {
                return
            }

            highlighted = query

            guard let layoutManager = textView.layoutManager, let storage = textView.textStorage else {
                return
            }

            let whole = NSRange(location: 0, length: storage.length)
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: whole)

            guard !query.isEmpty else {
                return
            }

            let string = storage.string as NSString
            var rest = whole

            while rest.length > 0 {
                let found = string.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: rest)

                guard found.location != NSNotFound, found.length > 0 else {
                    break
                }

                layoutManager.addTemporaryAttribute(
                    .backgroundColor,
                    value: NSColor.systemYellow.withAlphaComponent(0.45),
                    forCharacterRange: found
                )

                let end = found.location + found.length
                rest = NSRange(location: end, length: whole.length - end)
            }
        }

        func size(of text: NSAttributedString, width: CGFloat) -> CGSize {
            if let last, last.width == width, last.text.isEqual(to: text) {
                return last.size
            }

            let size = SelectableText.size(of: text, width: width)
            last = (text, width, size)
            return size
        }
    }

    /// The size the text takes when it wraps at `width`.
    static func size(of text: NSAttributedString, width: CGFloat) -> CGSize {
        let storage = NSTextStorage(attributedString: text)
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let layoutManager = NSLayoutManager()
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)

        let used = layoutManager.usedRect(for: container)
        return CGSize(width: ceil(used.width), height: ceil(used.height))
    }
}

/// Wraps its text at its own width, whatever width it was measured at.
final class FittingTextView: NSTextView {
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // A little extra, so rounding never pushes a word onto the next line.
        textContainer?.containerSize = NSSize(width: newSize.width + 0.5, height: .greatestFiniteMagnitude)
    }

    /// Scrolling over the text scrolls the conversation, not this view.
    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }
}

// MARK: - Markdown as one run of text

/// Paragraphs, headings, list items, and quotes, as one attributed string for `SelectableText`.
enum MarkdownText {
    static let bodySize: CGFloat = 14
    static let lineSpacing: CGFloat = 4

    /// Whether a block can join a run of selectable text. Code and tables are drawn on their own.
    static func isText(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .heading, .paragraph, .listItem, .quote: return true
        case .code, .table, .rule: return false
        }
    }

    static func attributedString(
        for blocks: [MarkdownBlock],
        spacing: (_ block: MarkdownBlock, _ previous: MarkdownBlock) -> CGFloat
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()

        for (index, block) in blocks.enumerated() where isText(block) {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = lineSpacing

            if index > 0 {
                style.paragraphSpacingBefore = spacing(block, blocks[index - 1])
            }

            let paragraph = NSMutableAttributedString()

            switch block {
            case .heading(let level, let text):
                paragraph.append(inline(text, font: headingFont(level), color: .labelColor))

            case .paragraph(let text):
                paragraph.append(inline(text, font: .systemFont(ofSize: bodySize), color: .labelColor))

            case .listItem(let marker, let depth, let text):
                let indent = CGFloat(depth) * 22
                let textStart = indent + 26
                style.firstLineHeadIndent = indent
                style.headIndent = textStart
                style.tabStops = [NSTextTab(textAlignment: .left, location: textStart)]

                paragraph.append(NSAttributedString(string: markerText(marker) + "\t", attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: bodySize, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]))
                paragraph.append(inline(text, font: .systemFont(ofSize: bodySize), color: .labelColor))

            case .quote(let text):
                style.firstLineHeadIndent = 14
                style.headIndent = 14
                paragraph.append(inline(text, font: .systemFont(ofSize: bodySize), color: .secondaryLabelColor))

            case .code, .table, .rule:
                continue
            }

            // Every paragraph but the last ends with a line break, in its own style.
            if index < blocks.count - 1 {
                paragraph.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: bodySize)]))
            }

            paragraph.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: paragraph.length))
            result.append(paragraph)
        }

        return result
    }

    /// Plain text, such as a message the user wrote.
    static func plain(_ text: String) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing

        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: bodySize),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style
        ])
    }

    private static func markerText(_ marker: MarkdownBlock.ListMarker) -> String {
        switch marker {
        case .bullet: return "•"
        case .number(let number): return "\(number)."
        case .task(let isDone): return isDone ? "☑" : "☐"
        }
    }

    private static func headingFont(_ level: Int) -> NSFont {
        switch level {
        case 1: return .systemFont(ofSize: 20, weight: .semibold)
        case 2: return .systemFont(ofSize: 17, weight: .semibold)
        case 3: return .systemFont(ofSize: 15, weight: .semibold)
        default: return .systemFont(ofSize: 14, weight: .semibold)
        }
    }

    /// Styled text by font, colour, and Markdown. While a reply streams, every paragraph of it
    /// is read again on each token. Most haven't changed, and parsing their Markdown again
    /// took most of the time.
    private static let inlineCache: NSCache<NSString, NSAttributedString> = {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.totalCostLimit = 4_000_000
        return cache
    }()

    /// Bold, italic, `code`, strikethrough, and links, in the given font.
    static func inline(_ text: String, font: NSFont, color: NSColor) -> NSAttributedString {
        let key = "\(font.fontName)\u{1}\(font.pointSize)\u{1}\(color.description)\u{1}\(text)" as NSString

        if let styled = inlineCache.object(forKey: key) {
            return styled
        }

        let styled = parseInline(text, font: font, color: color)
        inlineCache.setObject(styled, forKey: key, cost: text.utf16.count)
        return styled
    }

    private static func parseInline(_ text: String, font: NSFont, color: NSColor) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        let parsed = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        let result = NSMutableAttributedString()

        for run in parsed.runs {
            let piece = String(parsed[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color]

            if intent.contains(.code) {
                attributes[.font] = NSFont.monospacedSystemFont(
                    ofSize: font.pointSize - 1.5,
                    weight: intent.contains(.stronglyEmphasized) ? .semibold : .regular
                )
                attributes[.backgroundColor] = NSColor.quaternarySystemFill
            } else {
                var traits = font.fontDescriptor.symbolicTraits

                if intent.contains(.stronglyEmphasized) {
                    traits.insert(.bold)
                }

                if intent.contains(.emphasized) {
                    traits.insert(.italic)
                }

                attributes[.font] = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: font.pointSize) ?? font
            }

            if intent.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }

            if let link = run.link {
                attributes[.link] = link
            }

            result.append(NSAttributedString(string: piece, attributes: attributes))
        }

        return result.copy() as? NSAttributedString ?? result
    }
}
