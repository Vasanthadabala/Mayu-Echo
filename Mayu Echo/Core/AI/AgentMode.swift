import Foundation

/// What the agent is allowed to do, and how much it does without asking. Mirrors the
/// Ask / Plan / Agent split in tools like Cursor and Claude Code.
nonisolated enum AgentMode: String, CaseIterable, Identifiable, Sendable {
    /// Answers questions about the project. Can read, never changes anything.
    case ask
    /// Researches the project and writes a plan for the user to approve. Read-only.
    case plan
    /// Every file edit and terminal command waits for the user's approval.
    case manual
    /// File edits apply automatically; terminal commands still wait for approval.
    case acceptEdits
    /// File edits apply and terminal commands run automatically.
    case auto

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ask: return "Ask"
        case .plan: return "Plan"
        case .manual: return "Manual"
        case .acceptEdits: return "Accept edits"
        case .auto: return "Auto"
        }
    }

    var subtitle: String {
        switch self {
        case .ask: return "Read-only: answers questions, never changes files"
        case .plan: return "Read-only: researches the project and writes a plan to approve"
        case .manual: return "Approve every edit and command"
        case .acceptEdits: return "Apply edits automatically, ask before commands"
        case .auto: return "Apply edits automatically; commands follow your confirmation setting"
        }
    }

    var iconName: String {
        switch self {
        case .ask: return "questionmark.bubble"
        case .plan: return "list.bullet.clipboard"
        case .manual: return "hand.raised"
        case .acceptEdits: return "checkmark.circle"
        case .auto: return "bolt.fill"
        }
    }

    /// Ask and Plan can look but not touch.
    var isReadOnly: Bool {
        toolAccess == .readOnly
    }

    var toolAccess: AgentToolAccess {
        switch self {
        case .ask, .plan: return .readOnly
        case .manual, .acceptEdits, .auto: return .full
        }
    }

    /// Whether a proposed file edit should be written without asking first.
    var autoApplyEdits: Bool {
        self == .acceptEdits || self == .auto
    }

    /// Whether a proposed terminal command may run without asking first.
    var autoRunCommands: Bool {
        self == .auto
    }

    /// The next mode in the list, wrapping around (⇧⇥ in the composer).
    var next: AgentMode {
        let modes = Self.allCases
        let index = modes.firstIndex(of: self) ?? 0
        return modes[(index + 1) % modes.count]
    }

    /// Extra system-prompt text for modes that change how the model should behave.
    var promptInstruction: String? {
        switch self {
        case .ask:
            return """
            You are in ASK mode, which is read-only. Answer the user's question, using the read tools to look things up. You cannot edit files or run commands in this mode, and must not claim that you did. If the user asks for a change, explain what you would change and where, and say they can switch to Manual, Accept edits, or Auto mode to have you do it.
            """
        case .plan:
            return """
            You are in PLAN mode, which is read-only. Do not attempt to edit files or run commands. Research the project with the read tools until you understand what the change involves, then reply with an implementation plan in Markdown:
            - Start with a one-paragraph summary of the approach.
            - List numbered steps. Each step names the exact file(s) it touches and what changes there.
            - Finish with how to verify the result, plus any risks or open questions.
            If a decision would significantly change the plan and you cannot settle it from the code, ask about it instead of guessing. The user will review the plan and start the build when they are happy with it.
            """
        case .manual, .acceptEdits, .auto:
            return nil
        }
    }
}
