import AppKit
import Combine
import SwiftUI

/// Menu bar actions for one window.
enum WindowCommand {
    case newChat
    case search
    case showChat
    case showCode
    case goBack
    case goForward
    case previousChat
    case nextChat
    case focusComposer
    case find
    case copyLastReply
    case stop
    case toggleChanges
    case toggleFiles
    case toggleDetails
    case toggleTerminal
    case showSettings
    case toggleSidebar
}

/// Sends menu commands to the window in front. Each window has its own, so ⌘N makes one chat
/// instead of one in every open window.
///
/// Windows are matched through AppKit rather than `@FocusedObject`, which stays nil in this
/// app even when its window is in front. That left every menu item and shortcut disabled.
@MainActor
final class WindowCommandCenter: ObservableObject {
    let commands = PassthroughSubject<WindowCommand, Never>()

    /// A command for the chat, sent while something else was on screen. The chat runs it
    /// when it appears, because it can't receive commands before then.
    private var commandForNextChat: WindowCommand?

    func saveForNextChat(_ command: WindowCommand) {
        commandForNextChat = command
    }

    func takeCommandForNextChat() -> WindowCommand? {
        defer { commandForNextChat = nil }
        return commandForNextChat
    }

    /// What Find should look for when it next opens: the text a search found in a chat's
    /// messages, so the chat opens at the message instead of at its end.
    private var findQuery: String?

    func find(_ query: String) {
        findQuery = query

        // After the chat it was found in is on screen.
        DispatchQueue.main.async { [weak self] in
            self?.commands.send(.find)
        }
    }

    func takeFindQuery() -> String? {
        defer { findQuery = nil }
        return findQuery
    }

    private static let centers = NSMapTable<NSWindow, WindowCommandCenter>.weakToWeakObjects()

    func register(for window: NSWindow) {
        Self.centers.setObject(self, forKey: window)
    }

    /// Sends a command to the window in front.
    ///
    /// - Returns: False if no window is open to receive it.
    @discardableResult
    static func send(_ command: WindowCommand) -> Bool {
        let window = [NSApp.keyWindow, NSApp.mainWindow]
            .compactMap(\.self)
            .first { centers.object(forKey: $0) != nil }

        guard let window, let center = centers.object(forKey: window) else {
            // A sheet, or something like the About panel, may be in front. Only report that
            // nothing is open if that's really the case.
            return NSApp.windows.contains { $0.isVisible && centers.object(forKey: $0) != nil }
        }

        // Don't change what's behind a dialog that's waiting for an answer.
        if window.attachedSheet == nil {
            center.commands.send(command)
        }

        return true
    }
}

/// Connects a window to its command center. Add it to the background of the window's content.
struct WindowCommandRegistrar: NSViewRepresentable {
    let center: WindowCommandCenter

    func makeNSView(context: Context) -> NSView {
        RegistrarView(center: center)
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class RegistrarView: NSView {
        private let center: WindowCommandCenter

        init(center: WindowCommandCenter) {
            self.center = center
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) is not supported")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()

            if let window {
                center.register(for: window)
            }
        }
    }
}

struct MayuCommands: Commands {
    static let mainWindowID = "main"

    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // Settings opens over the window, so there's no Settings window.
        CommandGroup(replacing: .appSettings) {
            button("Settings…", .showSettings)
                .keyboardShortcut(",")
        }

        CommandGroup(replacing: .newItem) {
            button("New Chat", .newChat)
                .keyboardShortcut("n")

            Button("New Window") {
                openWindow(id: Self.mainWindowID)
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
        }

        CommandGroup(replacing: .saveItem) {
            Button("Save File") {
                Self.focusedEditor?.save()
            }
            .keyboardShortcut("s")

            // Replacing this group takes away the Close that comes with it.
            Button("Close") {
                NSApp.keyWindow?.performClose(nil)
            }
            .keyboardShortcut("w")
        }

        CommandGroup(before: .sidebar) {
            button("Chat", .showChat)
                .keyboardShortcut("1")
            button("Code", .showCode)
                .keyboardShortcut("2")

            Divider()

            button("Toggle Sidebar", .toggleSidebar)
                .keyboardShortcut("s", modifiers: [.control, .command])

            Divider()

            // In the file editor, ⌘[ and ⌘] outdent and indent the selected lines instead.
            Button("Back") {
                if let editor = Self.focusedEditor {
                    editor.outdentSelection()
                } else {
                    WindowCommandCenter.send(.goBack)
                }
            }
            .keyboardShortcut("[")
            Button("Forward") {
                if let editor = Self.focusedEditor {
                    editor.indentSelection()
                } else {
                    WindowCommandCenter.send(.goForward)
                }
            }
            .keyboardShortcut("]")

            Divider()
        }

        CommandMenu("Chat") {
            // In the file editor, ⌘K edits code and ⌘F finds in the file instead.
            Button("Search…") {
                if let editor = Self.focusedEditor {
                    editor.beginInlineEdit()
                } else {
                    WindowCommandCenter.send(.search)
                }
            }
            .keyboardShortcut("k")
            Button("Find in Chat…") {
                if let editor = Self.focusedEditor {
                    editor.showFindBar()
                } else {
                    WindowCommandCenter.send(.find)
                }
            }
            .keyboardShortcut("f")
            button("Focus Message Box", .focusComposer)
                .keyboardShortcut("l")
            button("Copy Last Reply", .copyLastReply)
                .keyboardShortcut("c", modifiers: [.command, .shift])

            Divider()

            button("Previous Chat", .previousChat)
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            button("Next Chat", .nextChat)
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])

            Divider()

            button("Review Changes", .toggleChanges)
                .keyboardShortcut("g", modifiers: [.command, .shift])
            button("Browse Files", .toggleFiles)
                .keyboardShortcut("e", modifiers: [.command, .shift])
            button("Show Terminal", .toggleTerminal)
                .keyboardShortcut("j")
            button("Show Details", .toggleDetails)
                .keyboardShortcut("i", modifiers: [.command, .option])

            Divider()

            button("Stop", .stop)
                .keyboardShortcut(".")
        }
    }

    /// The file editor being typed in, in the window in front.
    @MainActor
    static var focusedEditor: CodeEditorController? {
        ((NSApp.keyWindow ?? NSApp.mainWindow)?.firstResponder as? CodeTextView)?.controller
    }

    private func button(_ title: String, _ command: WindowCommand) -> some View {
        Button(title) {
            // With every window closed, ⌘N and ⌘, should still do something.
            if !WindowCommandCenter.send(command), command == .newChat || command == .showSettings {
                openWindow(id: Self.mainWindowID)
            }
        }
    }
}
