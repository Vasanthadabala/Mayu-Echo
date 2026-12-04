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

    private static func visibility(of changes: [Change], context: Int) -> [Bool] {
        var isVisible = [Bool](repeating: false, count: changes.count)

        for (index, change) in changes.enumerated() {
            if case .keep = change {
                continue
            }

            for nearby in max(0, index - context)...min(changes.count - 1, index + context) {
                isVisible[nearby] = true
            }
        }

        return isVisible
    }
}
