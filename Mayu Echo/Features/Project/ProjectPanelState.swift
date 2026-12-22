import Combine
import Foundation

/// What the user has half done in a project's panel: the file they're editing, the folders
/// they opened, and the commit message they're writing. Kept apart from the panel, which goes
/// away whenever it's hidden, and with it everything it holds.
@MainActor
final class ProjectPanelState: ObservableObject {
    @Published var commitMessage = ""
    @Published var isWritingMessage = false
    @Published var selectedPath: String?
    @Published var expandedPaths: Set<String> = []
    /// Whether the open file takes the whole panel, hiding the list.
    @Published var isEditorExpanded = false
    /// Its cursor and undo steps last as long as the window. Made when Files is first shown:
    /// it holds a whole text view, and most projects' files are never opened.
    private(set) lazy var editor = CodeEditorController()

    /// Has the model write the commit message.
    func writeMessage(
        for changes: ProjectChangesViewModel,
        with generate: @escaping (String) async throws -> String
    ) {
        let originalMessage = commitMessage
        isWritingMessage = true
        changes.actionMessage = nil

        Task {
            do {
                let message = try await generate(await changes.diffForCommitMessage())

                // Don't replace anything the user typed while waiting.
                if commitMessage == originalMessage {
                    commitMessage = message
                }
            } catch {
                changes.actionMessage = error.localizedDescription
            }

            isWritingMessage = false
        }
    }
}

/// A window's panel states, one for each project.
@MainActor
final class ProjectPanelStates: ObservableObject {
    private var states: [String: ProjectPanelState] = [:]

    func state(projectPath: String) -> ProjectPanelState {
        if let state = states[projectPath] {
            return state
        }

        let state = ProjectPanelState()
        states[projectPath] = state
        return state
    }

    /// Forgets a project that was removed.
    func end(projectPath: String) {
        states[projectPath] = nil
    }
}
