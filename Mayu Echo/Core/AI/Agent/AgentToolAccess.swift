import Foundation

/// Which agent tools a request may use. Enforced twice: the model is only *told* about the
/// permitted tools, and `ProjectAgentTools.execute` refuses anything else, because models
/// sometimes call tools they were never offered.
nonisolated enum AgentToolAccess: Int, Sendable, Hashable, Comparable {
    /// No tools at all (plain chat with no project).
    case none
    /// Can look at the project but never change it (Ask and Plan modes).
    case readOnly
    /// Can also propose edits and commands.
    case full

    var allowsTools: Bool {
        self != .none
    }

    static func < (lhs: AgentToolAccess, rhs: AgentToolAccess) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}
