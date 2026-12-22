import SwiftUI

/// Reviews, stages, and commits the project's uncommitted changes.
struct ChangesPanel: View {
    @ObservedObject var changes: ProjectChangesViewModel
    /// Holds the commit message, so it's still there after the panel was hidden.
    @ObservedObject var state: ProjectPanelState
    /// Writes a commit message for a diff, or nil when the model is busy.
    let generateCommitMessage: ((String) async throws -> String)?
    @State private var expandedFileIDs: Set<String> = []
    @State private var isConfirmingDiscard = false
    /// Kept after the confirmation closes, so its wording doesn't change on the way out.
    @State private var fileToDiscard: ProjectChangedFile?
    /// Git has `fileToDiscard` as deleted, but a file is in the folder, and it will be kept.
    @State private var discardKeepsFileOnDisk = false
    @State private var isConfirmingFileDiscard = false
    /// Who the commit is by, asked for when Git doesn't know.
    @State private var authorName = NSFullUserName()
    @State private var authorEmail = ""

    private var snapshot: ProjectChangesSnapshot {
        changes.snapshot
    }

    var body: some View {
        Group {
            if !changes.hasLoaded {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading changes")
            } else if let error = snapshot.errorMessage {
                ContentUnavailableView(
                    error,
                    systemImage: "arrow.triangle.branch",
                    description: Text(snapshot.errorDetail)
                )
            } else if !snapshot.hasChanges {
                ContentUnavailableView(
                    "No changes",
                    systemImage: "checkmark.circle",
                    description: Text(changes.actionMessage ?? "Everything is committed.")
                )
            } else {
                VStack(spacing: 0) {
                    header
                    Hairline()
                    fileList
                    Hairline()
                    commitArea
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .confirmationDialog(
            "Discard your uncommitted changes?",
            isPresented: $isConfirmingDiscard,
            titleVisibility: .visible
        ) {
            Button("Discard Changes", role: .destructive, action: changes.revertAllTrackedChanges)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This returns every file that Git tracks to the last commit. New files that Git doesn’t track yet are kept. You can’t undo this.")
        }
        .alert("Who is this commit by?", isPresented: $changes.needsIdentity) {
            TextField("Name", text: $authorName)
            TextField("Email", text: $authorEmail)
            Button("Commit") { commit(as: (authorName, authorEmail)) }
                .disabled(!authorEmail.contains("@") || authorName.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Git puts a name and email on every commit. Mayu Echo can’t read the ones in your own Git settings, so it keeps its own. You only need to do this once.")
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(snapshot.fileCountDescription)
                .font(.system(size: 13, weight: .semibold))
                .fixedSize()

            ChangeCounts(additions: snapshot.additions, deletions: snapshot.deletions)

            if let branch = snapshot.branch {
                Label(branch, systemImage: "arrow.triangle.branch")
                    .font(.mayuCaption)
                    .foregroundStyle(Color.mayuSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            Menu {
                Button("Stage All", systemImage: "plus", action: changes.stageAll)
                Button(
                    areAllExpanded ? "Collapse All" : "Expand All",
                    systemImage: areAllExpanded ? "chevron.up" : "chevron.down",
                    action: toggleAll
                )
                Button("Refresh", systemImage: "arrow.clockwise", action: changes.refresh)

                Divider()

                Button("Discard All Changes…", systemImage: "arrow.uturn.backward", role: .destructive) {
                    isConfirmingDiscard = true
                }
            } label: {
                Label("More", systemImage: "ellipsis")
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(IconButtonStyle())
            .fixedSize()
            .help("More actions")
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .frame(height: 42)
    }

    private var fileList: some View {
        ScrollView {
            LazyVStack(spacing: 0, pinnedViews: .sectionHeaders) {
                ForEach(snapshot.files) { file in
                    let isExpanded = expandedFileIDs.contains(file.id)

                    Section {
                        if isExpanded {
                            DiffRows(lines: file.diffLines)
                            // Without this, the last line runs into the next file's name.
                            Hairline()
                        }
                    } header: {
                        ChangedFileRow(
                            file: file,
                            isExpanded: isExpanded,
                            toggle: { toggle(file) },
                            toggleStaged: {
                                if file.isFullyStaged {
                                    changes.unstage(file)
                                } else {
                                    changes.stage(file)
                                }
                            },
                            discard: {
                                fileToDiscard = file
                                discardKeepsFileOnDisk = changes.discardKeepsFileOnDisk(file)
                                isConfirmingFileDiscard = true
                            }
                        )
                    }
                }
            }
        }
        .confirmationDialog(
            fileToDiscard?.discardTitle ?? "",
            isPresented: $isConfirmingFileDiscard,
            titleVisibility: .visible,
            presenting: fileToDiscard
        ) { file in
            Button(file.discard == .trash ? "Move to Trash" : "Discard Changes", role: .destructive) {
                changes.discard(file)
            }
            Button("Cancel", role: .cancel) {}
        } message: { file in
            Text(file.discardMessage(keepingFileOnDisk: discardKeepsFileOnDisk))
        }
    }

    private var commitArea: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 6) {
                TextField("Commit message", text: $state.commitMessage, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.mayuLabel)
                    .lineLimit(2...8)
                    .padding(.vertical, 4)
                    // Only while typing the message, so it never takes ⌘↩ from an approval.
                    .onKeyPress(.return, phases: .down) { press in
                        guard press.modifiers == .command, canCommit else {
                            return .ignored
                        }

                        commit()
                        return .handled
                    }

                if state.isWritingMessage {
                    InlineSpinner()
                        .frame(width: 26, height: 26)
                } else {
                    IconButton(
                        generateCommitMessage == nil
                            ? "Write a commit message (available when the model isn’t busy)"
                            : "Write a commit message",
                        systemImage: "pencil.and.scribble",
                        action: writeMessage
                    )
                    .disabled(generateCommitMessage == nil)
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .mayuCard(fill: .mayuRaised, stroke: .mayuOutline, radius: 10)

            HStack(spacing: 10) {
                if let message = changes.actionMessage {
                    Text(message)
                        .font(.mayuCaption)
                        .foregroundStyle(changes.actionFailed ? Color.mayuRemoved : Color.mayuSecondary)
                        .lineLimit(4)
                        .textSelection(.enabled)
                }

                Spacer(minLength: 0)

                Button(commitTitle, action: commit)
                    .buttonStyle(.mayuPrimary)
                    .disabled(!canCommit)
                    .help("\(commitTitle) (⌘↩ in the message)")
            }
        }
        .padding(12)
    }

    // MARK: - Committing

    private var canCommit: Bool {
        !changes.isCommitting
            && !state.isWritingMessage
            && !state.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var commitTitle: String {
        if changes.isCommitting {
            return "Committing…"
        }

        let count = snapshot.stagedCount
        return count == 0 ? "Stage All and Commit" : "Commit \(count) File\(count == 1 ? "" : "s")"
    }

    private func commit() {
        commit(as: nil)
    }

    private func commit(as author: (name: String, email: String)?) {
        let state = state
        let message = state.commitMessage

        Task {
            // What's typed while a slow hook runs is for the next commit.
            if await changes.commit(message: message, author: author), state.commitMessage == message {
                state.commitMessage = ""
            }
        }
    }

    private func writeMessage() {
        guard let generateCommitMessage else {
            return
        }

        state.writeMessage(for: changes, with: generateCommitMessage)
    }

    // MARK: - Expanding

    private var areAllExpanded: Bool {
        snapshot.files.allSatisfy { expandedFileIDs.contains($0.id) }
    }

    private func toggle(_ file: ProjectChangedFile) {
        if expandedFileIDs.remove(file.id) == nil {
            expandedFileIDs.insert(file.id)
        }
    }

    private func toggleAll() {
        expandedFileIDs = areAllExpanded ? [] : Set(snapshot.files.map(\.id))
    }
}

nonisolated extension ProjectChangedFile {
    /// A word for Git's status letters.
    var statusTitle: String {
        // Checked first: a conflict's letters can be "AA" or "DD", which look new or deleted.
        if hasConflict {
            return "Conflict"
        }

        if status == "??" || status.contains("A") {
            return "New"
        }

        if status.contains("D") {
            return "Deleted"
        }

        return status.contains("R") ? "Renamed" : "Modified"
    }
}

private extension ProjectChangedFile {
    var isFullyStaged: Bool {
        isStaged && !hasUnstagedChanges
    }

    // MARK: Confirming a discard

    var discardTitle: String {
        let name = (path as NSString).lastPathComponent

        return discard == .trash
            ? "Move “\(name)” to the Trash?"
            : "Discard the changes to “\(name)”?"
    }

    /// - Parameter keepingFileOnDisk: Git has the file as deleted, but one is in the folder,
    ///   and discarding leaves that one alone.
    func discardMessage(keepingFileOnDisk: Bool) -> String {
        switch discard {
        case .trash:
            "Git has no earlier version of \(path) to go back to, so discarding it removes the file. You can put it back from the Trash."
        case .renameBack(let originalPath):
            "This renames \(path) back to \(originalPath) and returns it to the last commit. You can’t undo this."
        case .unstage:
            "This takes \(path) out of the next commit. The file itself is already deleted. You can’t undo this."
        case .restore where keepingFileOnDisk:
            "This undoes the deletion of \(path). The file that’s in the folder now is kept as it is, so it may then show as modified."
        case .restore, nil:
            "This returns \(path) to the last commit. You can’t undo this."
        }
    }
}

private struct ChangedFileRow: View {
    let file: ProjectChangedFile
    let isExpanded: Bool
    let toggle: () -> Void
    let toggleStaged: () -> Void
    /// Asks the user first.
    let discard: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: toggleStaged) {
                Image(systemName: stagedSymbol)
                    .font(.system(size: 14))
                    .foregroundStyle(file.isStaged ? Color.primary : Color.mayuSecondary)
                    .frame(width: 30, height: 36)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(file.isFullyStaged ? "Leave out of the next commit" : "Include in the next commit")
            .accessibilityLabel(file.isFullyStaged ? "Unstage \(file.path)" : "Stage \(file.path)")

            Button(action: toggle) {
                HStack(spacing: 7) {
                    Text((file.path as NSString).lastPathComponent)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .layoutPriority(1)

                    Text((file.path as NSString).deletingLastPathComponent)
                        .font(.mayuCaption)
                        .foregroundStyle(Color.mayuTertiary)
                        .lineLimit(1)
                        .truncationMode(.head)

                    Spacer(minLength: 4)

                    if file.statusTitle != "Modified" {
                        Tag(
                            text: file.statusTitle,
                            color: file.statusTitle == "Conflict" ? .mayuCaution : .mayuSecondary
                        )
                    }

                    ChangeCounts(additions: file.additions, deletions: file.deletions)
                    DisclosureChevron(isExpanded: isExpanded)
                        .frame(width: 16)
                }
                .frame(height: 36)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(file.path)
        }
        .padding(.leading, 8)
        .padding(.trailing, 12)
        .background { isHovered ? Color.mayuFill : .clear }
        // Solid, so the diff doesn't show through while this stays at the top.
        .background { Color.mayuSurface }
        .overlay(alignment: .bottom) { Hairline() }
        .onHover { isHovered = $0 }
        .contextMenu {
            Button(
                file.discard == .trash ? "Move to Trash…" : "Discard Changes…",
                systemImage: file.discard == .trash ? "trash" : "arrow.uturn.backward",
                role: .destructive,
                action: discard
            )
            // A conflict has to be resolved first.
            .disabled(file.discard == nil)
        }
    }

    /// Empty when nothing is staged, a check when everything is, and a dash for a mix.
    private var stagedSymbol: String {
        if file.isFullyStaged {
            return "checkmark.square.fill"
        }

        return file.isStaged ? "minus.square.fill" : "square"
    }
}
