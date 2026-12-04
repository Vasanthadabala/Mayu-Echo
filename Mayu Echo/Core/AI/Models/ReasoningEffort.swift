import Foundation

/// How hard a model should think. Providers share these names, but each model supports its
/// own set of them.
nonisolated enum ReasoningEffort: String, CaseIterable, Comparable, Sendable {
    case low
    case medium
    case high
    case xhigh
    case max

    static func < (left: Self, right: Self) -> Bool {
        left.rank < right.rank
    }

    private var rank: Int {
        Self.allCases.firstIndex(of: self) ?? 0
    }

    /// The closest level that's supported: the highest one that isn't above this, so it never
    /// costs more than the user chose. If they're all above it, the lowest. Nil if there
    /// are none.
    func closest(in supported: [Self]) -> Self? {
        supported.filter { $0 <= self }.max() ?? supported.min()
    }

    /// The levels named in a message, such as "Supported values are: 'low' and 'high'".
    static func levels(in text: String) -> [Self] {
        let words = Set(text.lowercased().split { !$0.isLetter }.map(String.init))
        return allCases.filter { words.contains($0.rawValue) }
    }
}
