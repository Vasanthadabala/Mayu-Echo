import AppKit
import SwiftUI

/// What agents are doing that would stop if a window closed, or the app quit.
struct RunningWork: Equatable {
    /// Chats with an agent at work, or waiting for an answer.
    var busyChats = 0
    /// Commands left running, like a dev server.
    var backgroundCommands = 0
    /// Messages waiting for an agent to finish.
    var queuedMessages = 0

    /// What it is, in words that follow "while". Nil when there's nothing to stop.
    var summary: String? {
        var parts: [String] = []

        if busyChats > 0 {
            parts.append(busyChats == 1 ? "an agent is still working" : "agents are still working in \(busyChats) chats")
        }

        if backgroundCommands > 0 {
            parts.append(backgroundCommands == 1
                ? "a command is running in the background"
                : "\(backgroundCommands) commands are running in the background")
        }

        if queuedMessages > 0 {
            parts.append(queuedMessages == 1
                ? "a message is waiting to be sent"
                : "\(queuedMessages) messages are waiting to be sent")
        }

        return parts.isEmpty ? nil : parts.formatted(.list(type: .and))
    }

    /// What happens to it, for under the question.
    ///
    /// - Parameter action: "Quitting" or "Closing it".
    func consequence(of action: String) -> String {
        var sentences: [String] = []

        if busyChats > 0 || backgroundCommands > 0 {
            sentences.append("\(action) stops \(busyChats + backgroundCommands == 1 ? "it" : "them"). What’s already done is kept.")
        }

        if queuedMessages > 0 {
            sentences.append(queuedMessages == 1 ? "The waiting message is lost." : "The waiting messages are lost.")
        }

        return sentences.joined(separator: " ")
    }
}

extension RunningWork {
    init(in sessions: some Sequence<ChatSessionViewModel>) {
        self.init()

        for session in sessions {
            busyChats += session.isGenerating ? 1 : 0
            backgroundCommands += session.backgroundCommands.count(where: \.isRunning)
            queuedMessages += session.queuedPrompts.count
        }
    }

    /// Asks before stopping it.
    ///
    /// - Returns: Whether to go ahead. True without asking when there's nothing to stop.
    func confirmStopping(title: (String) -> String, action: String, button: String) -> Bool {
        guard let summary else {
            return true
        }

        let alert = NSAlert()
        alert.messageText = title(summary)
        alert.informativeText = consequence(of: action)
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// Asks before the window it's in closes, and says when it does. Add it to the background of
/// the window's content.
struct WindowCloseConfirmation: NSViewRepresentable {
    /// Whether the window may close. Asked each time it's about to.
    let shouldClose: () -> Bool
    /// Called as the window closes.
    let willClose: () -> Void

    func makeNSView(context: Context) -> NSView {
        GuardView(shouldClose: shouldClose, willClose: willClose)
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class GuardView: NSView {
        private let shouldClose: () -> Bool
        private let willClose: () -> Void
        /// A window doesn't keep its delegate, so this does.
        private var delegate: WindowCloseDelegate?

        init(shouldClose: @escaping () -> Bool, willClose: @escaping () -> Void) {
            self.shouldClose = shouldClose
            self.willClose = willClose
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) is not supported")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()

            // Once SwiftUI has finished setting the window up, which includes its delegate.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window, !(window.delegate is WindowCloseDelegate) else {
                    return
                }

                let delegate = WindowCloseDelegate(
                    original: window.delegate, shouldClose: self.shouldClose, willClose: self.willClose
                )
                self.delegate = delegate
                window.delegate = delegate
            }
        }
    }
}

/// Answers whether the window should close, notices when it does, and passes everything else
/// on to the delegate SwiftUI gave the window, which still runs it.
final class WindowCloseDelegate: NSObject, NSWindowDelegate {
    private weak var original: (any NSWindowDelegate)?
    private let shouldClose: () -> Bool
    private let willClose: () -> Void

    init(
        original: (any NSWindowDelegate)?,
        shouldClose: @escaping () -> Bool,
        willClose: @escaping () -> Void
    ) {
        self.original = original
        self.shouldClose = shouldClose
        self.willClose = willClose
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // SwiftUI may have a reason of its own not to, so it isn't asked about for nothing.
        guard original?.windowShouldClose?(sender) ?? true else {
            return false
        }

        return shouldClose()
    }

    func windowWillClose(_ notification: Notification) {
        willClose()
        original?.windowWillClose?(notification)
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || original?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        original?.responds(to: selector) == true ? original : super.forwardingTarget(for: selector)
    }
}
