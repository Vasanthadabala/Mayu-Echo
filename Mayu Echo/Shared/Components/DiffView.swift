import SwiftUI

/// One part of an edit with its lines ready to show. Working them out again on every redraw
/// added up in a long diff.
nonisolated struct DiffPart: Identifiable, Sendable {
    let hunk: LineDiff.Hunk
    let lines: [ProjectDiffLine]

    var id: LineDiff.Hunk.ID {
        hunk.id
    }

    init(_ hunk: LineDiff.Hunk) {
        self.hunk = hunk
        lines = hunk.diffLines
    }
}

/// The lines of a diff. The caller chooses the container: use a lazy stack for long diffs.
struct DiffRows: View {
    let lines: [ProjectDiffLine]

    var body: some View {
        ForEach(visibleLines) { line in
            DiffRow(line: line)
        }
    }

    /// Git puts a separator before every section, even one that starts at line 1.
    private var visibleLines: ArraySlice<ProjectDiffLine> {
        guard lines.count > 1, lines[0].content.hasPrefix("@@"),
              (lines[1].oldLine ?? lines[1].newLine) == 1 else {
            return lines[...]
        }

        return lines.dropFirst()
    }
}

private struct DiffRow: View {
    let line: ProjectDiffLine

    var body: some View {
        switch line.kind {
        case .hunk, .note:
            Text(separatorText)
                // Git's heading for a section is a line of code. "3 unchanged lines" isn't.
                .font(line.content.hasPrefix("@@") ? .mayuCodeSmall : .mayuCaption)
                .foregroundStyle(Color.mayuTertiary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 88)
                .padding(.trailing, 12)
                .padding(.vertical, 4)
                .background { line.kind == .hunk ? Color.mayuFill : .clear }

        case .context, .added, .removed:
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                lineNumber(line.oldLine)
                lineNumber(line.newLine)

                Text(marker)
                    .foregroundStyle(tint)
                    .frame(width: 20)

                Text(shownContent)
                    .foregroundStyle(line.kind == .context ? Color.mayuSecondary : Color.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.system(size: 12, design: .monospaced))
            .padding(.trailing, 12)
            .padding(.vertical, 2)
            .background { line.kind == .context ? .clear : tint.opacity(0.13) }
            .accessibilityElement(children: .combine)
        }
    }

    /// A minified line can be 100 KB or more, which is very slow to lay out as one wrapped
    /// `Text`, so only its start is shown.
    private static let maximumLineLength = 2_000

    private var shownContent: String {
        let content = line.content

        guard !content.isEmpty else {
            return " "
        }

        // `utf8.count` is instant, so the common short line skips counting characters.
        guard content.utf8.count > Self.maximumLineLength, content.count > Self.maximumLineLength else {
            return content
        }

        return String(content.prefix(Self.maximumLineLength)) + " …"
    }

    private func lineNumber(_ number: Int?) -> some View {
        Text(number.map(String.init) ?? "")
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(Color.mayuTertiary)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(width: 34, alignment: .trailing)
            .accessibilityHidden(true)
    }

    private var marker: String {
        switch line.kind {
        case .added: return "+"
        case .removed: return "−"
        default: return ""
        }
    }

    private var tint: Color {
        line.kind == .added ? .mayuAdded : .mayuRemoved
    }

    /// Git's hunk headers look like "@@ -1,6 +1,6 @@ func name()". Only the end is useful here,
    /// because the line numbers are already shown.
    private var separatorText: String {
        guard line.content.hasPrefix("@@") else {
            return line.content
        }

        let name = line.content
            .components(separatedBy: "@@")
            .dropFirst(2)
            .joined(separator: "@@")
            .trimmingCharacters(in: .whitespaces)

        return name.isEmpty ? "⋯" : name
    }
}
