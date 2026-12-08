import AppKit
import SwiftUI

/// Keys the composer handles before the text view does.
enum ComposerKey {
    case up
    case down
    case tab
    case enter
    case escape
    /// ⇧Tab.
    case cycleMode
}

struct ChatInputTextView: NSViewRepresentable {
    static let minimumHeight: CGFloat = 20
    static let maximumHeight: CGFloat = 200

    @Binding var text: String
    @Binding var height: CGFloat
    let focusRequest: Int
    let onSubmit: () -> Void
    let onKey: (ComposerKey) -> Bool
    let onPaste: (NSPasteboard) -> Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, height: $height)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        let textView = SubmitTextView()

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = height >= Self.maximumHeight
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.documentView = textView

        textView.delegate = context.coordinator
        textView.onSubmit = onSubmit
        textView.onKey = onKey
        textView.onPaste = onPaste
        textView.allowsUndo = true
        textView.setAccessibilityLabel("Message")
        context.coordinator.handledFocusRequest = focusRequest
        textView.string = text
        textView.drawsBackground = false
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.font = .systemFont(ofSize: 15)
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.minSize = NSSize(width: 0, height: Self.minimumHeight)
        // The text grows as long as it needs to, and the box, which stops at `maximumHeight`,
        // scrolls. Capping the text itself cut off what was past it, so the cursor went out of
        // sight below.
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]

        context.coordinator.updateHeight(for: textView)

        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? SubmitTextView else {
            return
        }

        // Each chat has its own draft, so typing must go to the one on screen now.
        context.coordinator.follow(text: $text, height: $height)
        textView.onSubmit = onSubmit
        textView.onKey = onKey
        textView.onPaste = onPaste
        nsView.hasVerticalScroller = height >= Self.maximumHeight

        if textView.string != text {
            textView.string = text
            // The old undo steps refer to text that's no longer there.
            textView.undoManager?.removeAllActions(withTarget: textView)
        }

        if context.coordinator.handledFocusRequest != focusRequest {
            context.coordinator.handledFocusRequest = focusRequest

            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }

        context.coordinator.updateHeight(for: textView)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        @Binding private var text: String
        @Binding private var height: CGFloat
        var handledFocusRequest = 0

        init(text: Binding<String>, height: Binding<CGFloat>) {
            _text = text
            _height = height
        }

        func follow(text: Binding<String>, height: Binding<CGFloat>) {
            _text = text
            _height = height
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else {
                return
            }

            text = textView.string
            updateHeight(for: textView)
        }

        /// Keeps the cursor in sight when it moves past the top or bottom of the box, with the
        /// arrow keys or a click.
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else {
                return
            }

            textView.scrollRangeToVisible(textView.selectedRange())
        }

        func updateHeight(for textView: NSTextView) {
            guard let layoutManager = textView.layoutManager,
                  let textContainer = textView.textContainer else {
                return
            }

            layoutManager.ensureLayout(for: textContainer)

            let measuredHeight = ceil(layoutManager.usedRect(for: textContainer).height)
            let nextHeight = min(
                max(measuredHeight, ChatInputTextView.minimumHeight),
                ChatInputTextView.maximumHeight
            )

            guard abs(height - nextHeight) > 0.5 else {
                return
            }

            DispatchQueue.main.async {
                self.height = nextHeight
            }
        }
    }
}

private final class SubmitTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onKey: ((ComposerKey) -> Bool)?
    var onPaste: ((NSPasteboard) -> Bool)?

    override func keyDown(with event: NSEvent) {
        // While an input method is composing (Japanese or Chinese, for example), these keys
        // belong to it.
        guard !hasMarkedText() else {
            super.keyDown(with: event)
            return
        }

        let modifiers = event.modifierFlags.intersection([.shift, .command, .option, .control])

        if let key = composerKey(for: event.keyCode, modifiers: modifiers), onKey?(key) == true {
            return
        }

        let isReturn = event.keyCode == 36 || event.keyCode == 76

        if isReturn, !modifiers.contains(.shift) {
            onSubmit?()
            return
        }

        super.keyDown(with: event)
    }

    private func composerKey(for keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> ComposerKey? {
        switch (keyCode, modifiers) {
        case (126, []): return .up
        case (125, []): return .down
        case (48, []): return .tab
        case (48, .shift): return .cycleMode
        case (36, []), (76, []): return .enter
        case (53, []): return .escape
        default: return nil
        }
    }

    override func paste(_ sender: Any?) {
        if onPaste?(.general) != true {
            pasteAsPlainText(sender)
        }
    }

    /// A plain text view turns off Paste when the clipboard only has an image.
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)),
           NSPasteboard.general.availableType(from: [.png, .tiff, .fileURL]) != nil {
            return isEditable
        }

        return super.validateUserInterfaceItem(item)
    }

    /// Text views insert a dropped file's path. Leave files to the composer so they're
    /// attached instead.
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        [.string]
    }
}
