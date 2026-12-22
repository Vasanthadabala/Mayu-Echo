import SwiftUI

/// A file, folder, or special item that can be mentioned with `@`.
nonisolated struct MentionCandidate: Hashable, Sendable {
    enum Kind: Sendable {
        case file
        case folder
        case gitDiff
    }

    let name: String
    /// Relative to the project.
    let path: String
    let kind: Kind
    /// For ranking it against what's typed.
    let target: FuzzyMatcher.Target

    init(name: String, path: String, kind: Kind) {
        self.name = name
        self.path = path
        self.kind = kind
        target = FuzzyMatcher.Target(name: name, path: path)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.path == rhs.path && lhs.kind == rhs.kind && lhs.name == rhs.name
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(path)
        hasher.combine(kind)
    }

    static let gitDiff = MentionCandidate(
        name: FileMentionParser.gitDiffKeyword,
        path: "Uncommitted changes",
        kind: .gitDiff
    )

    var insertion: String {
        kind == .gitDiff
            ? "@\(FileMentionParser.gitDiffKeyword)"
            : FileMentionParser.mentionText(forPath: path)
    }

    /// Everything that can be mentioned in a project. Folders come from the files' paths, so
    /// this only has to read the project once.
    static func all(projectPath: String, bookmarkData: Data?, limit: Int = 3_000) -> [MentionCandidate] {
        let files = ProjectFileAccess.allFiles(under: projectPath, bookmarkData: bookmarkData, limit: limit)
            .map { ProjectFileAccess.relativePath($0.path, projectRoot: projectPath) }
        var folders = Set<String>()

        for file in files {
            var folder = (file as NSString).deletingLastPathComponent

            // Stop at a folder that's already listed, because its parents are too.
            while !folder.isEmpty, folders.insert(folder).inserted {
                folder = (folder as NSString).deletingLastPathComponent
            }
        }

        func candidates(_ paths: some Sequence<String>, kind: Kind) -> [MentionCandidate] {
            paths.sorted().map {
                MentionCandidate(name: ($0 as NSString).lastPathComponent, path: $0, kind: kind)
            }
        }

        return [.gitDiff] + candidates(files, kind: .file) + candidates(folders, kind: .folder)
    }

    /// The best matches for what's been typed. Ties go to the shorter path, which is usually
    /// the more important file.
    static func ranked(_ candidates: [MentionCandidate], query: String, limit: Int = 8) -> [MentionCandidate] {
        let query = query.lowercased()

        return candidates
            .compactMap { candidate -> (candidate: MentionCandidate, score: Int)? in
                FuzzyMatcher.score(candidate.target, lowercasedQuery: query)
                    .map { (candidate, $0) }
            }
            .sorted { lhs, rhs in
                (lhs.score, lhs.candidate.target.pathLength, lhs.candidate.path)
                    < (rhs.score, rhs.candidate.target.pathLength, rhs.candidate.path)
            }
            .prefix(limit)
            .map(\.candidate)
    }
}

enum ComposerSuggestion: Identifiable, Equatable {
    case mention(MentionCandidate)
    case command(SlashCommand)

    var id: String {
        switch self {
        case .mention(let candidate): return "@\(candidate.kind)\(candidate.path)"
        case .command(let command): return "/\(command.name)"
        }
    }

    var title: String {
        switch self {
        case .mention(let candidate): return candidate.name
        case .command(let command): return "/\(command.name)"
        }
    }

    var subtitle: String {
        switch self {
        case .mention(let candidate): return candidate.path
        case .command(let command): return command.summary
        }
    }

    var systemImage: String {
        switch self {
        case .mention(let candidate):
            switch candidate.kind {
            case .file: return "doc.text"
            case .folder: return "folder"
            case .gitDiff: return "plus.forwardslash.minus"
            }
        case .command(let command):
            return command.systemImage
        }
    }

    /// Keep the end of a path (the file name) but the start of a sentence.
    var subtitleTruncation: Text.TruncationMode {
        if case .mention = self {
            return .head
        }

        return .tail
    }
}

/// The list above the composer while the user types `@` or `/`.
struct ComposerSuggestionList: View {
    let suggestions: [ComposerSuggestion]
    let highlightedID: ComposerSuggestion.ID?
    let select: (ComposerSuggestion) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            FittingScrollView(maxHeight: 252) {
                VStack(spacing: 0) {
                    ForEach(suggestions) { suggestion in
                        ComposerSuggestionRow(
                            suggestion: suggestion,
                            isHighlighted: suggestion.id == highlightedID,
                            select: { select(suggestion) }
                        )
                        .id(suggestion.id)
                    }
                }
                .padding(6)
            }
            .onChange(of: highlightedID) {
                if let highlightedID {
                    proxy.scrollTo(highlightedID)
                }
            }
        }
        .frame(maxWidth: 560)
        .mayuFloatingPanel(radius: 14)
        .shadow(color: .black.opacity(0.14), radius: 18, y: 8)
    }
}

private struct ComposerSuggestionRow: View {
    let suggestion: ComposerSuggestion
    let isHighlighted: Bool
    let select: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: select) {
            HStack(spacing: 9) {
                Image(systemName: suggestion.systemImage)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.mayuSecondary)
                    .frame(width: 18)

                Text(suggestion.title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .layoutPriority(1)

                Text(suggestion.subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.mayuSecondary)
                    .lineLimit(1)
                    .truncationMode(suggestion.subtitleTruncation)

                Spacer(minLength: 0)

                if isHighlighted {
                    KeyHint("↩")
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background(
                isHighlighted ? Color.mayuFillStrong : (isHovered ? .mayuFill : .clear),
                in: .rect(cornerRadius: 8)
            )
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
    }
}
