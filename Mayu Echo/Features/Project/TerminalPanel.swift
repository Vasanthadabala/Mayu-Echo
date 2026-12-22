import AppKit
import Combine
import SwiftTerm
import SwiftUI

/// A real terminal for the project, like Terminal: the user's shell runs in a
/// pseudo-terminal, so prompts, colours, tab completion, and full-screen programs like vim
/// and top all work. It keeps running while the panel is hidden.
@MainActor
final class TerminalSession: NSObject, ObservableObject, @preconcurrency LocalProcessTerminalViewDelegate {
    @Published private(set) var isRunning = false
    /// Whether the shell ran and then ended, so the panel offers to start it again.
    @Published private(set) var hasEnded = false

    let projectPath: String
    private let bookmarkData: Data?
    /// Only used on the main actor, and in `deinit`.
    nonisolated(unsafe) private var accessedFolder: URL?
    /// The shell's process, to hang up when the session goes away.
    nonisolated(unsafe) private(set) var shellProcessID: pid_t = 0

    private(set) lazy var view: LocalProcessTerminalView = {
        let view = ShellTerminalView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
        view.processDelegate = self
        view.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        view.optionAsMetaKey = true
        applyColors(to: view)
        return view
    }()

    init(projectPath: String, bookmarkData: Data?) {
        self.projectPath = projectPath
        self.bookmarkData = bookmarkData
        super.init()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationWillTerminate),
            name: NSApplication.willTerminateNotification,
            object: nil
        )
    }

    deinit {
        hangUp()
        Self.collect(shellProcessID)
        // Its delegate is weak, so `processTerminated` doesn't run for a session that's gone.
        accessedFolder?.stopAccessingSecurityScopedResource()
    }

    /// Quitting the app ends what the terminal is running too, such as a dev server.
    @objc private func applicationWillTerminate(_ notification: Notification) {
        hangUp()
    }

    /// Hangs up the shell and everything it started, as closing a Terminal window does. The
    /// system would do it for a shell that controls its terminal, but in the sandbox it can't
    /// (see `ShellTerminalView`), so its programs would otherwise keep running.
    nonisolated private func hangUp() {
        // One that has only just started doesn't have its group yet.
        if shellProcessID > 0, kill(-shellProcessID, SIGHUP) != 0 {
            kill(shellProcessID, SIGHUP)
        }
    }

    /// Lets the system forget a shell that has ended. The terminal does it for one that ends by
    /// itself, but goes away with the session, and each shell then stayed listed as a dead
    /// process until the app quit.
    nonisolated private static func collect(_ processID: pid_t, after delay: TimeInterval = 0.25) {
        // Checked less and less often, for about a minute.
        guard processID > 0, delay <= 32 else {
            return
        }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
            // 0 means it's still ending.
            if waitpid(processID, nil, WNOHANG) == 0 {
                collect(processID, after: delay * 2)
            }
        }
    }

    /// Starts the shell the first time the panel is shown.
    func startIfNeeded() {
        guard !isRunning, !hasEnded else {
            return
        }

        start()
    }

    func restart() {
        hasEnded = false
        view.getTerminal().resetToInitialState()
        start()
    }

    private func start() {
        let folder = TerminalShell.folder(projectPath: projectPath, bookmarkData: bookmarkData)

        // The shell, and everything it runs, can only reach the project while this is open.
        if accessedFolder == nil, folder.startAccessingSecurityScopedResource() {
            accessedFolder = folder
        }

        let settingsFolder = TerminalShell.prepareSettingsFolder()

        view.startProcess(
            executable: TerminalShell.shell,
            args: ["-i"],
            environment: TerminalShell.environment(settingsFolder: settingsFolder),
            // A leading dash makes it a login shell, as Terminal does.
            execName: "-" + (TerminalShell.shell as NSString).lastPathComponent,
            currentDirectory: folder.path
        )

        shellProcessID = view.process.shellPid
        isRunning = true
    }

    /// Matches the app's colours, in light and dark.
    func applyColors(to view: LocalProcessTerminalView? = nil) {
        let view = view ?? self.view
        let isDark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let text = NSColor(white: isDark ? 0.92 : 0.12, alpha: 1)
        view.nativeBackgroundColor = NSColor(white: isDark ? 0.112 : 0.965, alpha: 1)
        view.nativeForegroundColor = text
        // Not `labelColor`: the terminal reads it once, in the Mac's appearance rather than
        // the app's. With the app set to light on a dark Mac, that's white on near-white.
        view.caretColor = text
        view.selectedTextBackgroundColor = NSColor.selectedTextBackgroundColor
    }

    /// Types into the shell, as if from the keyboard.
    func type(_ text: String) {
        view.send(txt: text)
    }

    /// The text on the screen and in the scrollback.
    var screenText: String {
        String(decoding: view.getTerminal().getBufferAsData(), as: UTF8.self)
    }

    func focus() {
        DispatchQueue.main.async { [view] in
            view.window?.makeFirstResponder(view)
        }
    }

    // MARK: - LocalProcessTerminalViewDelegate (called on the main queue)

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        isRunning = false
        hasEnded = true
        shellProcessID = 0

        if let accessedFolder {
            accessedFolder.stopAccessingSecurityScopedResource()
            self.accessedFolder = nil
        }
    }
}

/// SwiftTerm's view, turning Control-C into an interrupt itself.
///
/// Normally the system does that for the terminal a shell controls, but inside the app's
/// sandbox a shell can't take control of its terminal. So when a program is running, the key
/// is sent to the shell's processes as the signal it stands for. In full-screen programs like
/// vim, which turn signals off, it stays an ordinary key.
final class ShellTerminalView: LocalProcessTerminalView {
    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if process.shellPid > 0, let signal = TerminalSignals.signal(for: data, terminal: process.childfd) {
            // The shell's group: the shell has no job control (see `TerminalShell.zshrc`), so
            // the commands it runs are in it too.
            kill(-process.shellPid, signal)
        }

        super.send(source: source, data: data)
    }
}

/// The keys that stand for signals: Control-C to interrupt, and Control-\ to quit.
nonisolated enum TerminalSignals {
    static func signal(for data: ArraySlice<UInt8>, terminal: Int32) -> Int32? {
        guard data.count == 1, let key = data.first else {
            return nil
        }

        var settings = termios()

        // The terminal's own settings, when they can be read: whether signals are on, and
        // which keys send them.
        guard terminal >= 0, tcgetattr(terminal, &settings) == 0 else {
            return signal(for: key, interrupt: 3, quit: 0x1C)
        }

        guard settings.c_lflag & tcflag_t(ISIG) != 0 else {
            return nil
        }

        let keys = withUnsafeBytes(of: settings.c_cc) { ($0[Int(VINTR)], $0[Int(VQUIT)]) }
        return signal(for: key, interrupt: keys.0, quit: keys.1)
    }

    static func signal(for key: UInt8, interrupt: UInt8, quit: UInt8) -> Int32? {
        switch key {
        case interrupt: return SIGINT
        case quit: return SIGQUIT
        default: return nil
        }
    }
}

/// How the terminal's shell is started.
nonisolated enum TerminalShell {
    /// zsh, the Mac's shell, with the app's settings. Inside the sandbox the user's own shell
    /// settings can't be read, whichever shell they use.
    static let shell = "/bin/zsh"

    /// The project folder, with the access its bookmark gives.
    static func folder(projectPath: String, bookmarkData: Data?) -> URL {
        if let bookmarkData {
            var isStale = false

            if let url = try? URL(resolvingBookmarkData: bookmarkData, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale) {
                return url
            }
        }

        return URL(fileURLWithPath: projectPath, isDirectory: true)
    }

    /// A terminal's environment: colours on, the developer tools first on the path, and the
    /// shell's settings from the app's own folder. (Inside the app's sandbox, the user's own
    /// ~/.zshrc can't be read.)
    static func environment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        toolPaths: [String] = DeveloperToolPaths.directories,
        settingsFolder: URL?
    ) -> [String] {
        var environment = base

        // What the app's own commands set to keep their output plain, and what Xcode adds
        // while debugging, don't belong in a terminal.
        for key in ["NO_COLOR", "PAGER", "GIT_PAGER", "GIT_EDITOR", "GIT_TERMINAL_PROMPT", "NSUnbufferedIO", "OS_ACTIVITY_DT_MODE"] {
            environment[key] = nil
        }

        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["TERM_PROGRAM"] = "MayuEcho"
        environment["LANG"] = environment["LANG"] ?? "en_US.UTF-8"
        environment["MAYU_TOOL_PATH"] = toolPaths.joined(separator: ":")
        environment["PATH"] = (toolPaths + [environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]).joined(separator: ":")

        if let settingsFolder {
            environment["ZDOTDIR"] = settingsFolder.path
        }

        return environment.map { "\($0.key)=\($0.value)" }.sorted()
    }

    /// The shell's settings: the developer tools first on the path (a login shell puts
    /// /usr/bin first again), a short prompt, history, and completion. Job control is off,
    /// since the sandbox doesn't let the shell control its terminal: commands stay in the
    /// shell's group, where Control-C reaches them (see `ShellTerminalView`).
    static let zshrc = """
    # Mayu Echo's terminal.
    unsetopt MONITOR
    [ -n "$MAYU_TOOL_PATH" ] && export PATH="$MAYU_TOOL_PATH:$PATH"
    HISTFILE="$ZDOTDIR/.zsh_history"
    HISTSIZE=5000
    SAVEHIST=5000
    setopt SHARE_HISTORY HIST_IGNORE_DUPS INTERACTIVE_COMMENTS
    autoload -Uz compinit && compinit -d "$ZDOTDIR/.zcompdump" 2>/dev/null
    PROMPT='%F{8}%1~%f %# '
    # Before each prompt, zsh prints a "%" and wipes it if the last output ended its line. The
    # panel is still being sized for the first prompt, so there the "%" would stay behind.
    unsetopt PROMPT_SP
    precmd() { setopt PROMPT_SP; unfunction precmd }
    """

    /// Writes the settings to the app's own folder, and returns it. Nil if it can't.
    static func prepareSettingsFolder() -> URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }

        let folder = support.appendingPathComponent("Terminal", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try zshrc.write(to: folder.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
            return folder
        } catch {
            return nil
        }
    }
}

/// A window's terminals, one for each project. They last as long as the window, so a shell
/// (and a dev server running in it) carries on while its panel is hidden, another chat is
/// open, or another screen is shown.
@MainActor
final class TerminalSessions: ObservableObject {
    private var sessions: [String: TerminalSession] = [:]

    /// The project's terminal, made the first time it's asked for. Its shell starts when the
    /// panel first shows it.
    func session(projectPath: String, bookmarkData: Data?) -> TerminalSession {
        if let session = sessions[projectPath] {
            return session
        }

        let session = TerminalSession(projectPath: projectPath, bookmarkData: bookmarkData)
        sessions[projectPath] = session
        return session
    }

    /// Hangs up the terminal of a project that was removed.
    func end(projectPath: String) {
        sessions[projectPath] = nil
    }

    /// Hangs up every terminal, as the window closes. SwiftUI can hold on to a closed window's
    /// views, and its shells, with whatever ran in them, would then never end.
    func endAll() {
        sessions = [:]
    }
}

/// The terminal panel beside the chat.
struct TerminalPanel: View {
    @ObservedObject var session: TerminalSession
    /// Whether the panel is the one showing, so typing goes to the terminal.
    var isShown = true
    @EnvironmentObject private var appSettings: AppSettings
    @Environment(\.showSettings) private var showSettings

    var body: some View {
        if appSettings.allowTerminalCommands {
            ZStack(alignment: .bottom) {
                TerminalHostView(session: session)
                    .padding(.leading, 10)
                    .padding(.top, 8)
                    .padding(.bottom, 4)

                if session.hasEnded {
                    HStack(spacing: 10) {
                        Text("The shell ended.")
                            .font(.mayuLabel)
                            .foregroundStyle(Color.mayuSecondary)

                        Button("Restart") {
                            session.restart()
                            session.focus()
                        }
                        .buttonStyle(.mayuSecondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: .capsule)
                    .padding(.bottom, 16)
                }
            }
            .background(Color.mayuCode)
            .onAppear {
                session.startIfNeeded()
                session.focus()
            }
            .onChange(of: isShown) {
                if isShown {
                    session.focus()
                }
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "terminal")
                    .font(.system(size: 22))
                    .foregroundStyle(Color.mayuTertiary)

                Text("Terminal commands are turned off.")
                    .font(.mayuLabel)

                Button("Open Agent Settings") { showSettings(.agent) }
                    .buttonStyle(.mayuSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Shows the session's terminal view. The view belongs to the session, so hiding the panel
/// doesn't end the shell.
private struct TerminalHostView: NSViewRepresentable {
    let session: TerminalSession
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context: Context) -> LocalProcessTerminalView {
        session.view
    }

    func updateNSView(_ view: LocalProcessTerminalView, context: Context) {
        // Light and dark follow the app.
        _ = colorScheme
        session.applyColors()
    }
}
