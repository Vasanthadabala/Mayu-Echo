import AppKit
import SwiftUI

/// The editor's text. It hands keys to its controller first, for suggestions and edits, and
/// draws full-width tints behind lines, for an edit being reviewed.
final class CodeTextView: NSTextView {
    struct LineTint: Equatable {
        enum Kind: Equatable {
            /// Lines about to be edited.
            case target
            case added
            case removed
        }

        let range: NSRange
        let kind: Kind
    }

    weak var controller: CodeEditorController?

    var lineTints: [LineTint] = [] {
        didSet {
            if lineTints != oldValue {
                needsDisplay = true
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        if controller?.handleKeyDown(event) == true {
            return
        }

        super.keyDown(with: event)
        controller?.keyDownFinished()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Every view in the window is asked, not only the one being typed in.
        if window?.firstResponder === self, controller?.handleKeyEquivalent(event) == true {
            return true
        }

        return super.performKeyEquivalent(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        controller?.dismissSuggestion()
        super.mouseDown(with: event)
    }

    // Text can also arrive without a key or a click: from dictation, the emoji palette, an
    // input method, or a drag.

    override func insertText(_ string: Any, replacementRange: NSRange) {
        controller?.dismissSuggestion()
        super.insertText(string, replacementRange: replacementRange)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        controller?.dismissSuggestion()
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        controller?.dismissSuggestion()
        return super.draggingEntered(sender)
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()

        if resigned {
            controller?.dismissSuggestion()
        }

        return resigned
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)

        guard !lineTints.isEmpty, let layoutManager else {
            return
        }

        let origin = textContainerOrigin

        for tint in lineTints {
            let glyphs = layoutManager.glyphRange(forCharacterRange: tint.range, actualCharacterRange: nil)

            guard glyphs.length > 0 else {
                continue
            }

            Self.color(for: tint.kind).setFill()

            layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, _, _ in
                var line = fragment.offsetBy(dx: origin.x, dy: origin.y)
                line.origin.x = rect.minX
                line.size.width = rect.width

                if line.intersects(rect) {
                    line.fill()
                }
            }
        }
    }

    /// Worked out while drawing, so they follow light and dark mode.
    private static func color(for kind: LineTint.Kind) -> NSColor {
        switch kind {
        case .target:
            return NSColor(Color.mayuFillStrong)
        case .added:
            return NSColor(Color.mayuAdded).withAlphaComponent(0.16)
        case .removed:
            return NSColor(Color.mayuRemoved).withAlphaComponent(0.14)
        }
    }
}

/// Shows the controller's text view.
struct CodeEditorView: NSViewRepresentable {
    let controller: CodeEditorController

    func makeNSView(context: Context) -> NSScrollView {
        controller.scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}
