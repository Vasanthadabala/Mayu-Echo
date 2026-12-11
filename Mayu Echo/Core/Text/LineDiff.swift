import Foundation

/// Compares two versions of a file line by line.
nonisolated enum LineDiff {
    struct Counts: Equatable, Sendable {
        var additions = 0
        var deletions = 0
    }

    private enum Change: Equatable {
        case keep(Int, Int)
        case remove(Int)
        case add(Int)
    }

    /// Past this much work, show the whole section as replaced. That's less precise, but it
    /// won't freeze the app on something like a rewritten lockfile.
    ///
    /// It's compared with the square of the two sections' combined length, not their product:
    /// `difference(from:)` keeps memory that grows with the square of the number of changed
    /// lines, which the product (0 for a new file) doesn't bound.
    private static let maximumComparisons = 4_000_000

    /// The changed lines, plus a few unchanged lines around them. Skipped sections become a
    /// "12 unchanged lines" row. Empty if nothing changed.
    ///
    /// - Parameter original: Nil for a new file.
    static func lines(
        from original: String?,
        to proposed: String,
        context: Int = 3,
        limit: Int = .max
    ) -> [ProjectDiffLine] {
        let oldLines = split(original ?? "")
        let newLines = split(proposed)
        let changes = changes(from: oldLines, to: newLines)
        let isVisible = visibility(of: changes, context: context)

        guard isVisible.contains(true) else {
            return []
        }

        var result: [ProjectDiffLine] = []
        var skipped = 0

        func append(_ content: String, _ kind: ProjectDiffLine.Kind, old: Int? = nil, new: Int? = nil) {
            result.append(ProjectDiffLine(
                id: result.count,
                oldLine: old.map { $0 + 1 },
                newLine: new.map { $0 + 1 },
                content: content,
                kind: kind
            ))
        }

        func appendSkipped() {
            if skipped > 0 {
                append("\(skipped.formatted()) unchanged line\(skipped == 1 ? "" : "s")", .hunk)
                skipped = 0
            }
        }

        for (index, change) in changes.enumerated() {
            guard isVisible[index] else {
                skipped += 1
                continue
            }

            appendSkipped()

            if result.count >= limit {
                append("… \((changes.count - index).formatted()) more lines not shown", .note)
                return result
            }

            switch change {
            case .keep(let old, let new):
                append(newLines[new], .context, old: old, new: new)
            case .remove(let old):
                append(oldLines[old], .removed, old: old)
            case .add(let new):
                append(newLines[new], .added, new: new)
            }
        }

        appendSkipped()
        return result
    }

    // MARK: - Parts of a change

    /// One place a change touches: the lines it takes out and the lines it puts in, with a
    /// little of what's around them. Each can be kept or left out on its own.
    struct Hunk: Identifiable, Equatable, Sendable {
        let id: Int
        /// Where it starts in the original, counting from 0.
        let oldStart: Int
        /// Where it starts in the new version, counting from 0.
        let newStart: Int
        /// As they are in the files, line endings included.
        let removed: [String]
        let added: [String]
        let contextBefore: [String]
        let contextAfter: [String]

        /// The lines it covers in the new version, or where it was in the original if it only
        /// takes lines out: "Lines 10–14", "Line 3".
        var title: String {
            let start = (added.isEmpty ? oldStart : newStart) + 1
            let count = max(added.isEmpty ? removed.count : added.count, 1)
            return count == 1 ? "Line \(start)" : "Lines \(start)–\(start + count - 1)"
        }

        /// For the diff view, with its context and line numbers.
        var diffLines: [ProjectDiffLine] {
            var lines: [ProjectDiffLine] = []

            func append(_ content: String, _ kind: ProjectDiffLine.Kind, old: Int?, new: Int?) {
                lines.append(ProjectDiffLine(id: lines.count, oldLine: old, newLine: new, content: LineDiff.trimmingEnding(content), kind: kind))
            }

            for (offset, line) in contextBefore.enumerated() {
                let distance = contextBefore.count - offset
                append(line, .context, old: oldStart - distance + 1, new: newStart - distance + 1)
            }

            for (offset, line) in removed.enumerated() {
                append(line, .removed, old: oldStart + offset + 1, new: nil)
            }

            for (offset, line) in added.enumerated() {
                append(line, .added, old: nil, new: newStart + offset + 1)
            }

            for (offset, line) in contextAfter.enumerated() {
                append(line, .context, old: oldStart + removed.count + offset + 1, new: newStart + added.count + offset + 1)
            }

            return lines
        }
    }

    /// Each place the change touches, in order. Line endings count, so a file whose endings
    /// change shows that as a change.
    static func hunks(from original: String?, to proposed: String, context: Int = 2) -> [Hunk] {
        let oldLines = rawLines(original ?? "")
        let newLines = rawLines(proposed)
        let changes = changes(from: oldLines, to: newLines)
        var hunks: [Hunk] = []
        var index = 0
        var oldPosition = 0
        var newPosition = 0

        while index < changes.count {
            if case .keep = changes[index] {
                oldPosition += 1
                newPosition += 1
                index += 1
                continue
            }

            let oldStart = oldPosition
            let newStart = newPosition
            var removed: [String] = []
            var added: [String] = []

            while index < changes.count {
                switch changes[index] {
                case .keep:
                    break
                case .remove(let old):
                    removed.append(oldLines[old])
                    oldPosition += 1
                    index += 1
                    continue
                case .add(let new):
                    added.append(newLines[new])
                    newPosition += 1
                    index += 1
                    continue
                }

                break
            }

            hunks.append(Hunk(
                id: hunks.count,
                oldStart: oldStart,
                newStart: newStart,
                removed: removed,
                added: added,
                contextBefore: Array(oldLines[max(0, oldStart - context)..<oldStart]),
                contextAfter: Array(oldLines[oldPosition..<min(oldLines.count, oldPosition + context)])
            ))
        }

        return hunks
    }

    /// The original with only the kept parts of the change made. Keeping them all gives the
    /// new version, and keeping none gives the original.
    static func applying(_ kept: Set<Hunk.ID>, of hunks: [Hunk], to original: String?) -> String {
        let oldLines = rawLines(original ?? "")
        var result = ""
        var position = 0

        for hunk in hunks.sorted(by: { $0.oldStart < $1.oldStart }) {
            result += oldLines[position..<hunk.oldStart].joined()
            result += (kept.contains(hunk.id) ? hunk.added : hunk.removed).joined()
            position = hunk.oldStart + hunk.removed.count
        }

        return result + oldLines[min(position, oldLines.count)...].joined()
    }

    /// The text's lines with their endings, so joining them gives the text back exactly.
    private static func rawLines(_ text: String) -> [String] {
        var lines: [String] = []
        var current = String.UnicodeScalarView()

        for scalar in text.unicodeScalars {
            current.append(scalar)

            if scalar == "\n" {
                lines.append(String(current))
                current = String.UnicodeScalarView()
            }
        }

        if !current.isEmpty {
            lines.append(String(current))
        }

        return lines
    }

    static func trimmingEnding(_ line: String) -> String {
        var scalars = line.unicodeScalars

        if scalars.last == "\n" {
            scalars.removeLast()
        }

        if scalars.last == "\r" {
            scalars.removeLast()
        }

        return String(scalars)
    }

    static func counts(from original: String?, to proposed: String) -> Counts {
        changes(from: split(original ?? ""), to: split(proposed)).reduce(into: Counts()) { counts, change in
            switch change {
            case .add: counts.additions += 1
            case .remove: counts.deletions += 1
            case .keep: break
            }
        }
    }

    private static func split(_ text: String) -> [String] {
        // Split by unicode scalar, because Swift treats "\r\n" as a single character.
        var lines = text.unicodeScalars
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                String(line.last == "\r" ? line.dropLast() : line)
            }

        // A newline at the end of the file isn't an extra line.
        if lines.last?.isEmpty == true {
            lines.removeLast()
        }

        return lines
    }

    private static func changes(from old: [String], to new: [String]) -> [Change] {
        // Most edits are small, so skipping the matching start and end makes them instant.
        var start = 0
        while start < old.count, start < new.count, old[start] == new[start] {
            start += 1
        }

        var end = 0
        while end < old.count - start, end < new.count - start,
              old[old.count - 1 - end] == new[new.count - 1 - end] {
            end += 1
        }

        let oldMiddle = start..<(old.count - end)
        let newMiddle = start..<(new.count - end)
        var changes = (0..<start).map { Change.keep($0, $0) }
        let middleCount = oldMiddle.count + newMiddle.count

        // With one side empty (like a new file), every line is simply added or removed, which
        // this gives exactly.
        if oldMiddle.isEmpty || newMiddle.isEmpty || middleCount * middleCount > maximumComparisons {
            changes += oldMiddle.map(Change.remove) + newMiddle.map(Change.add)
        } else {
            var removed = Set<Int>()
            var added = Set<Int>()

            for change in Array(new[newMiddle]).difference(from: Array(old[oldMiddle])) {
                switch change {
                case .remove(let offset, _, _): removed.insert(offset + start)
                case .insert(let offset, _, _): added.insert(offset + start)
                }
            }

            var oldIndex = start
            var newIndex = start

            // Show removed lines before added ones, as in every other diff.
            while oldIndex < oldMiddle.upperBound || newIndex < newMiddle.upperBound {
                if removed.contains(oldIndex) {
                    changes.append(.remove(oldIndex))
                    oldIndex += 1
                } else if added.contains(newIndex) {
                    changes.append(.add(newIndex))
                    newIndex += 1
                } else {
                    changes.append(.keep(oldIndex, newIndex))
                    oldIndex += 1
                    newIndex += 1
                }
            }
        }

        return changes + (0..<end).map { offset in
            .keep(old.count - end + offset, new.count - end + offset)
        }
    }

    /// Which lines are within `context` lines of a change. One pass, whatever the context:
    /// marking each change's whole window took changes × context steps, which with the editor's
    /// "show everything" context froze the app on a big rewrite.
    private static func visibility(of changes: [Change], context: Int) -> [Bool] {
        let count = changes.count
        // +1 where a change's window opens, -1 just after it closes.
        var edges = [Int](repeating: 0, count: count + 1)

        for (index, change) in changes.enumerated() {
            if case .keep = change {
                continue
            }

            edges[max(0, index - context)] += 1
            edges[min(count, index + min(context, count) + 1)] -= 1
        }

        var isVisible = [Bool](repeating: false, count: count)
        var open = 0

        for index in 0..<count {
            open += edges[index]
            isVisible[index] = open > 0
        }

        return isVisible
    }
}
