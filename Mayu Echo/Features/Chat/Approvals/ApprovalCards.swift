import SwiftUI

/// The edits and commands waiting for a decision.
struct ApprovalList: View {
    @ObservedObject var viewModel: ChatSessionViewModel
    @EnvironmentObject private var appSettings: AppSettings
    let projectPath: String?
    let maxHeight: CGFloat

    var body: some View {
        let editCount = viewModel.pendingProposals.count(where: \.isEdit)

        VStack(spacing: 8) {
            if editCount > 1 {
                HStack(spacing: 8) {
                    Text("\(editCount) edits to review")
                        .font(.system(size: 13, weight: .semibold))

                    Spacer()

                    Button("Reject All Edits") { viewModel.decideAllEdits(approved: false) }
                        .buttonStyle(.mayuQuiet)
                    Button("Accept All Edits") { viewModel.decideAllEdits(approved: true) }
                        .buttonStyle(.mayuSecondary)
                }
                .padding(.leading, 4)
            }

            FittingScrollView(maxHeight: maxHeight) {
                VStack(spacing: 8) {
                    ForEach(viewModel.pendingProposals) { proposal in
                        switch proposal {
                        case .edit(let edit):
                            EditApprovalCard(
                                proposal: edit,
                                projectPath: projectPath,
                                approve: { viewModel.approve(proposal) },
                                reject: { viewModel.reject(proposal) }
                            )
                        case .command(let command):
                            CommandApprovalCard(
                                proposal: command,
                                approve: { viewModel.approve(proposal) },
                                reject: { viewModel.reject(proposal) },
                                alwaysAllow: alwaysAllow(command, proposal)
                            )
                        }
                    }
                }
            }
        }
    }

    /// Only offered when the allowlist would really match this command next time.
    private func alwaysAllow(
        _ command: ProjectCommandProposal,
        _ proposal: PendingToolProposal
    ) -> (() -> Void)? {
        guard command.riskReason == nil,
              CommandPolicy.isAllowlisted(command.command, allowlist: [command.command]) else {
            return nil
        }

        return {
            appSettings.allowCommand(command.command)
            viewModel.approve(proposal)
        }
    }
}

private struct ApprovalCard<Details: View, Content: View, Actions: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder let details: Details
    @ViewBuilder let content: Content
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.mayuSecondary)

                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .fixedSize()

                details
            }
            .padding(.horizontal, 14)
            .frame(height: 40)

            Hairline()
            content
            Hairline()

            HStack(spacing: 8) {
                actions
            }
            .padding(8)
        }
        .mayuCard(fill: .mayuRaised, stroke: .mayuOutline)
    }
}

/// A proposed file edit. Nothing is written until it's accepted.
private struct EditApprovalCard: View {
    let proposal: ProjectFileEditProposal
    let projectPath: String?
    let approve: () -> Void
    let reject: () -> Void
    /// Nil until the diff is ready. Accept is off until then, because nobody should be asked
    /// to accept a change they can't see.
    @State private var lines: [ProjectDiffLine]?

    private nonisolated static let lineLimit = 400

    var body: some View {
        ApprovalCard(
            title: proposal.originalContent == nil ? "Create" : "Edit",
            systemImage: proposal.originalContent == nil ? "doc.badge.plus" : "pencil"
        ) {
            Text(displayPath)
                .font(.mayuCodeSmall)
                .foregroundStyle(Color.mayuSecondary)
                .lineLimit(1)
                .truncationMode(.head)
                .help(displayPath)

            Spacer(minLength: 8)

            if let lines {
                ChangeCounts(
                    additions: lines.count { $0.kind == .added },
                    deletions: lines.count { $0.kind == .removed }
                )
            }
        } content: {
            if let lines {
                if lines.isEmpty {
                    Text("No lines change.")
                        .font(.mayuLabel)
                        .foregroundStyle(Color.mayuSecondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                } else {
                    FittingScrollView(maxHeight: 240) {
                        VStack(spacing: 0) {
                            DiffRows(lines: lines)
                        }
                        .padding(.vertical, 4)
                    }
                }
            } else {
                InlineSpinner()
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        } actions: {
            Spacer()

            Button("Reject", action: reject)
                .buttonStyle(.mayuSecondary)
            Button("Accept", action: approve)
                .buttonStyle(.mayuPrimary)
                .disabled(lines == nil)
        }
        .task(id: proposal.id) {
            let proposal = proposal

            lines = await Task.detached(priority: .userInitiated) {
                LineDiff.lines(
                    from: proposal.originalContent,
                    to: proposal.proposedContent,
                    limit: Self.lineLimit
                )
            }.value
        }
    }

    private var displayPath: String {
        projectPath.map { ProjectFileAccess.relativePath(proposal.path, projectRoot: $0) }
            ?? (proposal.path as NSString).lastPathComponent
    }
}

/// A command the agent wants to run.
private struct CommandApprovalCard: View {
    let proposal: ProjectCommandProposal
    let approve: () -> Void
    let reject: () -> Void
    /// Runs the command and stops asking about it. Nil if that isn't allowed for this command.
    let alwaysAllow: (() -> Void)?

    var body: some View {
        ApprovalCard(title: "Run command", systemImage: "terminal") {
            Spacer(minLength: 8)

            if let risk = proposal.riskReason {
                Label(risk, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.mayuCaution)
                    .lineLimit(1)
            }
        } content: {
            // Always shown in full: part of a command isn't enough to approve it.
            Text(proposal.command)
                .font(.mayuCodeText)
                .lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background { Color.mayuCode }
        } actions: {
            if let alwaysAllow {
                Button("Always Allow", action: alwaysAllow)
                    .buttonStyle(.mayuQuiet)
                    .help("Run this now, and don’t ask about it again. You can change this in Settings → Agent.")
            }

            Spacer()

            Button("Reject", action: reject)
                .buttonStyle(.mayuSecondary)
            Button("Run", action: approve)
                // Doesn't look like the obvious choice when the command is risky.
                .buttonStyle(MayuButtonStyle(kind: proposal.riskReason == nil ? .primary : .destructive))
        }
    }
}

/// A file edit shown as the model writes it. The approval card replaces it when it's done.
struct LiveEditCard: View {
    let preview: ChatSessionViewModel.LiveEditPreview

    private static let lineLimit = 120
    private static let bottomID = "live-edit-bottom"

    /// The last lines, found from the end. This redraws many times a second while a file is
    /// written, and splitting the whole file each time added up for large files.
    private static func lastLines(of text: String, count: Int) -> [String] {
        let newline = UInt8(ascii: "\n")
        var start = text.utf8.endIndex
        var newlines = 0

        while start > text.utf8.startIndex {
            let previous = text.utf8.index(before: start)
            if text.utf8[previous] == newline {
                newlines += 1
                if newlines == count {
                    break
                }
            }
            start = previous
        }

        return text[start...].components(separatedBy: "\n")
    }

    var body: some View {
        let lines = preview.content.isEmpty
            ? []
            : Self.lastLines(of: preview.content, count: Self.lineLimit)

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                InlineSpinner()

                Text("Writing \(preview.path.map { ($0 as NSString).lastPathComponent } ?? "a file")")
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .frame(height: 40)

            if !lines.isEmpty {
                Hairline()

                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(lines.joined(separator: "\n"))
                                .font(.system(size: 12, design: .monospaced))
                                .lineSpacing(3)
                                .foregroundStyle(Color.mayuSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(14)

                            Color.clear
                                .frame(height: 1)
                                .id(Self.bottomID)
                        }
                    }
                    .frame(height: 150)
                    .onAppear { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
                    .onChange(of: preview.content) {
                        proxy.scrollTo(Self.bottomID, anchor: .bottom)
                    }
                }
            }
        }
        .mayuCard(fill: .mayuRaised, stroke: .mayuOutline)
    }
}
