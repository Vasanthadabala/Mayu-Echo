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
    /// Whether an input method is partway through a word, which isn't in `text` yet.
    @Binding var isComposing: Bool
    let focusRequest: Int
    let onSubmit: () -> Void
    let onKey: (ComposerKey) -> Bool
    let onPaste: (NSPasteboard) -> Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, height: $height, isComposing: $isComposing)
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
        textView.onComposing = { [weak coordinator = context.coordinator] in coordinator?.setComposing($0) }
        textView.onWidthChange = { [weak coordinator = context.coordinator, weak textView] in
            if let textView {
                coordinator?.updateHeight(for: textView)
            }
        }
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
        context.coordinator.follow(text: $text, height: $height, isComposing: $isComposing)
        textView.onSubmit = onSubmit
        textView.onKey = onKey
        textView.onPaste = onPaste
        nsView.hasVerticalScroller = height >= Self.maximumHeight

        context.coordinator.show(text, in: textView)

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
        @Binding private var isComposing: Bool
        var handledFocusRequest = 0
        /// The text as last typed, or put in by `show`. What the view itself holds can be ahead of
        /// it, by a word an input method is still composing.
        private var shownText: String
        private var isReplacingText = false
        /// The message box's own undo steps. In the window's, they stayed behind when the text
        /// was replaced, and ⌘Z after sending or switching chats changed the wrong text.
        private let undoSteps = UndoManager()

        init(text: Binding<String>, height: Binding<CGFloat>, isComposing: Binding<Bool>) {
            _text = text
            _height = height
            _isComposing = isComposing
            shownText = text.wrappedValue
        }

        func follow(text: Binding<String>, height: Binding<CGFloat>, isComposing: Binding<Bool>) {
            _text = text
            _height = height
            _isComposing = isComposing
        }

        /// Shows text that wasn't typed here, like another chat's draft or an empty box after
        /// sending. Compared with what was last typed, not with what the view holds: that has any
        /// word still being composed, and putting the old text back wiped it out.
        func show(_ text: String, in textView: NSTextView) {
            guard text != shownText else {
                return
            }

            shownText = text
            isReplacingText = true

            if textView.hasMarkedText() {
                textView.inputContext?.discardMarkedText()
                textView.unmarkText()
            }

            textView.string = text
            isReplacingText = false
            // They refer to text that's no longer there.
            undoSteps.removeAllActions()
        }

        func undoManager(for view: NSTextView) -> UndoManager? {
            undoSteps
        }

        func setComposing(_ isComposing: Bool) {
            if !isReplacingText, self.isComposing != isComposing {
                self.isComposing = isComposing
            }
        }

        func textDidChange(_ notification: Notification) {
            guard !isReplacingText, let textView = notification.object as? NSTextView else {
                return
            }

            // The view's string is an `NSString` underneath, which is slow to go through a
            // character at a time. As a Swift string, a long paste no longer slows typing.
            var typed = textView.string
            typed.makeContiguousUTF8()
            shownText = typed
            text = typed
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

final class SubmitTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onKey: ((ComposerKey) -> Bool)?
    var onPaste: ((NSPasteboard) -> Bool)?
    var onComposing: ((Bool) -> Void)?
    var onWidthChange: (() -> Void)?

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onComposing?(hasMarkedText())
    }

    override func unmarkText() {
        super.unmarkText()
        onComposing?(false)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        onComposing?(hasMarkedText())
    }

    /// Text wraps differently at another width, so the box may need another height.
    override func setFrameSize(_ newSize: NSSize) {
        let oldWidth = frame.width
        super.setFrameSize(newSize)

        if abs(newSize.width - oldWidth) > 0.5 {
            // Not while the frame is still being set: measuring lays the text out.
            DispatchQueue.main.async { [weak self] in
                self?.onWidthChange?()
            }
        }
    }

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
