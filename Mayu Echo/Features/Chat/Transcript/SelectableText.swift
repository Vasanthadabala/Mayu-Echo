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
        let textView = Self.makeTextView()
        context.coordinator.show(text, in: textView)
        context.coordinator.highlight(findHighlight, in: textView, textChanged: true)
        return textView
    }

    static func makeTextView() -> FittingTextView {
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
        return textView
    }

    func updateNSView(_ textView: FittingTextView, context: Context) {
        let textChanged = context.coordinator.show(text, in: textView)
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
        /// The text as it was given to the view. The view's own copy can't be compared with:
        /// AppKit changes the font of emoji and other scripts in it, so it never matched, and
        /// text with any was laid out again, and lost its selection, on every update.
        private var shown = NSAttributedString()

        /// Puts the text in the view, if it's really different.
        ///
        /// - Returns: Whether it was.
        @discardableResult
        func show(_ text: NSAttributedString, in textView: FittingTextView) -> Bool {
            guard !shown.isEqual(to: text) else {
                return false
            }

            let unchanged = textView.textStorage?.update(from: shown, to: text) ?? 0
            shown = text
            textView.redraw(fromCharacter: unchanged)
            return true
        }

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
        TextMeasurer.shared.size(of: text, width: width)
    }
}

/// Lays text out to find its size, away from any view.
///
/// It keeps the last text it measured. While a reply streams that's the same text a little
/// shorter, so only what was added is laid out. Laying out all of a long reply on every update
/// took most of the main thread's time.
final class TextMeasurer {
    static let shared = TextMeasurer()

    private let storage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
    private var measured = NSAttributedString()

    init() {
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
    }

    func size(of text: NSAttributedString, width: CGFloat) -> CGSize {
        if container.size.width != width {
            container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        }

        storage.update(from: measured, to: text)
        measured = text
        layoutManager.ensureLayout(for: container)

        let used = layoutManager.usedRect(for: container)
        return CGSize(width: ceil(used.width), height: ceil(used.height))
    }
}

extension NSTextStorage {
    /// Changes the text from `old`, which is what was last put in, to `new`. What the two start
    /// with in common is left alone, so it keeps its layout and any selection.
    ///
    /// - Returns: How much was left alone, in UTF-16 units.
    @discardableResult
    func update(from old: NSAttributedString, to new: NSAttributedString) -> Int {
        // Not what was last put in after all, so nothing is known to be in common.
        let shared = length == old.length ? old.sharedPrefixLength(with: new) : 0

        guard shared < length || shared < new.length else {
            return shared
        }

        beginEditing()
        replaceCharacters(
            in: NSRange(location: shared, length: length - shared),
            with: new.attributedSubstring(from: NSRange(location: shared, length: new.length - shared))
        )
        endEditing()
        return shared
    }
}

extension NSAttributedString {
    /// How much this and `other` start with that's the same, in both text and style, in UTF-16
    /// units. Never ends inside a character, like an emoji still being written.
    func sharedPrefixLength(with other: NSAttributedString) -> Int {
        let first = string as NSString
        let second = other.string as NSString
        let limit = min(first.length, second.length)
        var shared = 0
        let chunk = 1_024
        var firstUnits = [unichar](repeating: 0, count: chunk)
        var secondUnits = [unichar](repeating: 0, count: chunk)

        while shared < limit {
            let count = min(chunk, limit - shared)
            first.getCharacters(&firstUnits, range: NSRange(location: shared, length: count))
            second.getCharacters(&secondUnits, range: NSRange(location: shared, length: count))

            if let difference = (0..<count).first(where: { firstUnits[$0] != secondUnits[$0] }) {
                shared += difference
                break
            }

            shared += count
        }

        // Run by run. Through Core Foundation, because making Swift dictionaries of every run's
        // attributes takes longer than the rest of this together.
        var position = 0

        while position < shared {
            var firstRun = CFRange()
            var secondRun = CFRange()
            let firstStyle = CFAttributedStringGetAttributes(self, position, &firstRun)
            let secondStyle = CFAttributedStringGetAttributes(other, position, &secondRun)

            guard CFEqual(firstStyle, secondStyle) else {
                shared = position
                break
            }

            position = min(firstRun.location + firstRun.length, secondRun.location + secondRun.length)
        }

        for text in [first, second] where shared > 0 && shared < text.length {
            shared = min(shared, text.rangeOfComposedCharacterSequence(at: shared).location)
        }

        return shared
    }
}

/// Wraps its text at its own width, whatever width it was measured at.
final class FittingTextView: NSTextView {
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // A little extra, so rounding never pushes a word onto the next line.
        let size = NSSize(width: newSize.width + 0.5, height: .greatestFiniteMagnitude)

        // Only for another width. Setting it lays all the text out again, and the view grows with
        // nearly every line while a reply streams.
        if let textContainer, textContainer.containerSize != size {
            textContainer.containerSize = size
        }
    }

    /// How far a decoration can reach outside the lines of its text, with room to spare.
    private static let decorationReach: CGFloat = 40

    /// Scrolling over the text scrolls the conversation, not this view.
    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }

    /// Draws again from the line that `location` is on to the end. The decorations around text
    /// that changed aren't part of the text, so AppKit doesn't know to draw them again.
    func redraw(fromCharacter location: Int) {
        guard location > 0, let layoutManager, let length = textStorage?.length, length > 0 else {
            needsDisplay = true
            return
        }

        let glyph = layoutManager.glyphIndexForCharacter(at: min(location, length) - 1)
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let top = max(0, line.minY + textContainerOrigin.y - Self.decorationReach)
        setNeedsDisplay(NSRect(x: 0, y: top, width: bounds.width, height: max(bounds.height - top, 0)))
    }

    /// Draws what attributes can't: rounded backgrounds behind `code`, a rule under large
    /// headings, and the bar beside a quote.
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)

        guard let layoutManager, let storage = textStorage, storage.length > 0 else {
            return
        }

        let origin = textContainerOrigin
        let whole = NSRange(location: 0, length: storage.length)

        // Separate attributes, so `code` in a heading or a quote keeps its own background.
        for key in [NSAttributedString.Key.mayuBlockDecoration, .mayuDecoration] {
            storage.enumerateAttribute(key, in: whole) { value, range, _ in
                guard let raw = value as? String, let decoration = TextDecoration(rawValue: raw) else {
                    return
                }

                let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)

                guard glyphs.length > 0 else {
                    return
                }

                // Only what's in the part being drawn. While a reply streams that's its end.
                let top = layoutManager.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil).minY
                let bottom = layoutManager.lineFragmentRect(forGlyphAt: NSMaxRange(glyphs) - 1, effectiveRange: nil).maxY

                guard bottom + origin.y + Self.decorationReach >= rect.minY,
                      top + origin.y - Self.decorationReach <= rect.maxY else {
                    return
                }

                let font = storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
                    ?? .systemFont(ofSize: MarkdownText.bodySize)

                draw(decoration, glyphs: glyphs, font: font, layoutManager: layoutManager, origin: origin)
            }
        }
    }

    private func draw(
        _ decoration: TextDecoration,
        glyphs: NSRange,
        font: NSFont,
        layoutManager: NSLayoutManager,
        origin: NSPoint
    ) {
        switch decoration {
        case .codeSpan:
            layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { line, _, container, lineGlyphs, _ in
                let part = NSIntersectionRange(lineGlyphs, glyphs)

                guard part.length > 0 else {
                    return
                }

                let bounds = layoutManager.boundingRect(forGlyphRange: part, in: container)
                let baseline = line.minY + layoutManager.location(forGlyphAt: part.location).y
                // The space added after the code's last character isn't part of the box.
                let trailing = NSMaxRange(part) == NSMaxRange(glyphs) ? TextDecoration.codeKern : 0
                let box = NSRect(
                    x: bounds.minX - TextDecoration.codePadding + origin.x,
                    y: baseline - font.ascender - 2 + origin.y,
                    width: bounds.width + TextDecoration.codePadding * 2 - trailing,
                    height: font.ascender - font.descender + 4
                )
                let path = NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4)
                NSColor.mayuCodeSpan.setFill()
                path.fill()
                NSColor.mayuCodeSpanEdge.setStroke()
                path.lineWidth = 0.5
                path.stroke()
            }

        case .ruleBelow:
            let last = NSMaxRange(glyphs) - 1
            let line = layoutManager.lineFragmentRect(forGlyphAt: last, effectiveRange: nil)
            let baseline = line.minY + layoutManager.location(forGlyphAt: last).y
            let y = (baseline - font.descender + 8 + origin.y).rounded() + 0.5
            let path = NSBezierPath()
            path.move(to: NSPoint(x: origin.x, y: y))
            path.line(to: NSPoint(x: bounds.width, y: y))
            path.lineWidth = 1
            NSColor.mayuHairline.setStroke()
            path.stroke()

        case .quoteBar:
            let firstLine = layoutManager.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            let top = firstLine.minY + layoutManager.location(forGlyphAt: glyphs.location).y - font.ascender
            let last = NSMaxRange(glyphs) - 1
            let lastLine = layoutManager.lineFragmentRect(forGlyphAt: last, effectiveRange: nil)
            let bottom = lastLine.minY + layoutManager.location(forGlyphAt: last).y - font.descender
            let bar = NSRect(x: origin.x, y: top + origin.y, width: 3, height: bottom - top)
            NSColor.mayuHairline.setFill()
            NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
        }
    }
}

extension NSAttributedString.Key {
    /// A `TextDecoration`'s raw value, for `FittingTextView` to draw: one within a line.
    static let mayuDecoration = NSAttributedString.Key("mayu.decoration")
    /// One that belongs to a whole block, like a heading's rule or a quote's bar.
    static let mayuBlockDecoration = NSAttributedString.Key("mayu.blockDecoration")
}

enum TextDecoration: String {
    case codeSpan
    case ruleBelow
    case quoteBar

    /// Room between `code` and its rounded background, on each side.
    static let codePadding: CGFloat = 3
    /// Space added after the code and before it, so the background doesn't touch the text
    /// around it.
    static let codeKern: CGFloat = codePadding + 2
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
                let heading = NSMutableAttributedString(attributedString: inline(text, font: headingFont(level), color: .labelColor))

                // "3. Performance issues": the number is quieter than the name.
                // Not "3 ways to fix it" or "2024 roadmap": only a number with a dot.
                if let number = heading.string.range(of: #"^\d+(\.\d+)*\.(?=\s)|^\d+(\.\d+)+(?=\s)"#, options: .regularExpression) {
                    heading.addAttribute(.foregroundColor, value: NSColor.mayuTertiary, range: NSRange(number, in: heading.string))
                }

                if level <= 2 {
                    heading.addAttribute(.mayuBlockDecoration, value: TextDecoration.ruleBelow.rawValue, range: NSRange(location: 0, length: heading.length))
                }

                paragraph.append(heading)

            case .paragraph(let text):
                paragraph.append(inline(text, font: .systemFont(ofSize: bodySize), color: .labelColor))

            case .listItem(let marker, let depth, let text):
                let indent = CGFloat(depth) * 22
                let textStart = indent + 26
                style.firstLineHeadIndent = indent
                style.headIndent = textStart
                style.tabStops = [NSTextTab(textAlignment: .left, location: textStart)]

                paragraph.append(NSAttributedString(string: markerText(marker, depth: depth) + "\t", attributes: [
                    .font: markerFont(marker),
                    .foregroundColor: NSColor.mayuTertiary
                ]))
                paragraph.append(inline(text, font: .systemFont(ofSize: bodySize), color: .labelColor))

            case .quote(let text):
                style.firstLineHeadIndent = 16
                style.headIndent = 16
                let quote = NSMutableAttributedString(attributedString: inline(text, font: .systemFont(ofSize: bodySize), color: .mayuSecondary))
                quote.addAttribute(.mayuBlockDecoration, value: TextDecoration.quoteBar.rawValue, range: NSRange(location: 0, length: quote.length))
                paragraph.append(quote)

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

    private static func markerText(_ marker: MarkdownBlock.ListMarker, depth: Int) -> String {
        switch marker {
        // A different bullet at each level, so nesting reads at a glance.
        case .bullet: return ["•", "◦", "▪"][depth % 3]
        case .number(let number): return "\(number)."
        case .task(let isDone): return isDone ? "☑" : "☐"
        case .continued: return ""
        }
    }

    /// The system font only has the ticked box, so an empty one came from another font, at
    /// another size. Apple Symbols has both.
    private static func markerFont(_ marker: MarkdownBlock.ListMarker) -> NSFont {
        if case .task = marker, let symbols = NSFont(name: "AppleSymbols", size: bodySize + 3) {
            return symbols
        }

        return .monospacedDigitSystemFont(ofSize: bodySize, weight: .regular)
    }

    private static func headingFont(_ level: Int) -> NSFont {
        switch level {
        case 1: return .systemFont(ofSize: 22, weight: .semibold)
        case 2: return .systemFont(ofSize: 18, weight: .semibold)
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
        // `<br>` is how models break a line where Markdown has no other way, as in a table.
        let text = text.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
        let parsed = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        let result = NSMutableAttributedString()

        for run in parsed.runs {
            // A line break within a block is a line separator. A newline would start a new
            // paragraph, with the block's spacing before it.
            let piece = String(parsed[run.range].characters).replacingOccurrences(of: "\n", with: "\u{2028}")
            let intent = run.inlinePresentationIntent ?? []
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color]

            if intent.contains(.code) {
                attributes[.font] = NSFont.monospacedSystemFont(
                    ofSize: font.pointSize - 1.5,
                    weight: intent.contains(.stronglyEmphasized) ? .semibold : .regular
                )
                attributes[.mayuDecoration] = TextDecoration.codeSpan.rawValue

                // Room for the rounded background: after the text before it, and after the code.
                if result.length > 0 {
                    result.addAttribute(.kern, value: TextDecoration.codeKern, range: NSRange(location: result.length - 1, length: 1))
                }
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

            if let link = run.link ?? run.imageURL {
                // An image shows as its description, which opens it.
                attributes[.link] = link
            }

            let styled = NSMutableAttributedString(string: piece, attributes: attributes)

            if intent.contains(.code), styled.length > 0 {
                styled.addAttribute(.kern, value: TextDecoration.codeKern, range: NSRange(location: styled.length - 1, length: 1))
            }

            // "**7.1 High — …**": the label takes its severity's colour.
            if intent.contains(.stronglyEmphasized), !intent.contains(.code), let label = Severity.leadingLabel(in: piece) {
                styled.addAttribute(.foregroundColor, value: label.severity.textColor, range: NSRange(label.range, in: piece))
            }

            result.append(styled)
        }

        return result.copy() as? NSAttributedString ?? result
    }
}

extension Severity {
    /// Serious findings in the palette's colours for errors and risks; the rest stay gray.
    var textColor: NSColor {
        switch self {
        case .high: .mayuRemoved
        case .medium: .mayuCaution
        case .low: .mayuSecondary
        case .info: .mayuTertiary
        }
    }
}
