import Foundation

/// How serious a finding is, read from the labels reviews and audits use: "High", "Medium-low",
/// "Critical", or a priority like "P0". Replies colour these so the serious ones stand out.
nonisolated enum Severity: Equatable, Sendable {
    case high
    case medium
    case low
    case info

    private static let words = #"critical|blocker|high|medium[- ]high|medium[- ]low|low[- ]medium|medium|moderate|low|minor|informational|info|nit|p[0-3]"#

    /// Whether a table column with this heading holds severities. "High" under "Confidence"
    /// isn't a warning.
    static func isColumn(_ header: String) -> Bool {
        header.range(of: #"severity|priority|risk|impact|\bsev\b|level|rating|urgency"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A label that is the whole of a table cell, like "High" or "🔴 **Critical**".
    static func label(_ text: String) -> (severity: Severity, word: String)? {
        let pattern = #"^[^\p{L}\p{N}]*(?:"# + words + #")[^\p{L}\p{N}]*$"#

        guard text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil,
              let word = text.range(of: words, options: [.regularExpression, .caseInsensitive])
        else {
            return nil
        }

        let found = String(text[word])
        return level(of: found).map { ($0, found) }
    }

    /// A label at the start of a bold lead-in, like "7.1 HIGH — Entire thread…" or "P0 — before…".
    ///
    /// - Returns: The label's range in `text`.
    static func leadingLabel(in text: String) -> (severity: Severity, range: Range<String.Index>)? {
        // The label must be followed by a dash, colon or bracket, or end the lead-in, so the
        // start of "High memory use" isn't taken for one. A hyphen only counts with spaces
        // around it: "High-level overview" isn't one either.
        let pattern = #"^\s*(?:\d+(?:\.\d+)*\.?\s+)?[\[(]?(?:"# + words + #")[\])]?(?=\s*(?:[—–:(|·]|$)|\s+-\s)"#

        guard let lead = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]),
              let word = text.range(of: words, options: [.regularExpression, .caseInsensitive], range: lead)
        else {
            return nil
        }

        return level(of: String(text[word])).map { ($0, word) }
    }

    private static func level(of word: String) -> Severity? {
        switch word.lowercased().replacingOccurrences(of: " ", with: "-") {
        case "critical", "blocker", "high", "p0":
            .high
        case "medium-high", "medium", "moderate", "p1":
            .medium
        case "medium-low", "low-medium", "low", "minor", "p2":
            .low
        case "info", "informational", "nit", "p3":
            .info
        default:
            nil
        }
    }
}
