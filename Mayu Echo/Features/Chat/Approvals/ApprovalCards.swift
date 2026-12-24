import SwiftUI

/// The edits and commands waiting for a decision.
struct ApprovalList: View {
    @ObservedObject var viewModel: ChatSessionViewModel
    @EnvironmentObject private var appSettings: AppSettings
    @Environment(\.isWindowCovered) private var isWindowCovered
    let projectPath: String?
    let maxHeight: CGFloat

    /// An edit's title and buttons.
    private static let cardHeightAroundDiff: CGFloat = 92

    var body: some View {
        let editCount = viewModel.pendingProposals.count(where: \.isEdit)
        // "Edits" would undersell it when accepting them all also deletes or moves a file.
        let hasMoves = viewModel.pendingProposals.contains { proposal in
            if case .move = proposal {
                return true
            }

            return false
        }
        let noun = hasMoves ? "Changes" : "Edits"

        VStack(spacing: 8) {
            if editCount > 1 {
                HStack(spacing: 8) {
                    Text("\(editCount) \(noun.lowercased()) to review")
                        .font(.system(size: 13, weight: .semibold))

                    Spacer()

                    Button("Reject All \(noun)") { viewModel.decideAllEdits(approved: false) }
                        .buttonStyle(.mayuQuiet)
                    Button("Accept All \(noun)") { viewModel.decideAllEdits(approved: true) }
                        .buttonStyle(.mayuSecondary)
                }
                .padding(.leading, 4)
            }

            FittingScrollView(maxHeight: maxHeight) {
                VStack(spacing: 8) {
                    ForEach(viewModel.pendingProposals) { proposal in
                        // ⌘↩ answers the first card only, so two cards never share it. And only
                        // one that can be seen, not one behind Settings or search.
                        let isFirst = proposal.id == viewModel.pendingProposals.first?.id && !isWindowCovered

                        switch proposal {
                        case .edit(let edit):
                            EditApprovalCard(
                                proposal: edit,
                                projectPath: projectPath,
                                choices: viewModel.approvalChoices,
                                // So the buttons under it are in view too.
                                maxDiffHeight: max(maxHeight - Self.cardHeightAroundDiff, 100),
                                isFirst: isFirst,
                                approve: { kept, hunks in viewModel.approve(proposal, keeping: kept, of: hunks) },
                                reject: { viewModel.reject(proposal) }
                            )
                        case .move(let move):
                            MoveApprovalCard(
                                proposal: move,
                                projectPath: projectPath,
                                isFirst: isFirst,
                                approve: { viewModel.approve(proposal) },
                                reject: { viewModel.reject(proposal) }
                            )
                        case .command(let command):
                            CommandApprovalCard(
                                proposal: command,
                                isFirst: isFirst,
                                approve: { viewModel.approve(proposal) },
                                reject: { viewModel.reject(proposal) },
                                alwaysAllow: alwaysAllow(command, proposal)
                            )
                        case .question(let question):
                            QuestionCard(
                                proposal: question,
                                choices: viewModel.approvalChoices,
                                isFirst: isFirst,
                                answer: { choices, note in viewModel.answer(proposal, choices: choices, note: note) },
                                skip: { viewModel.reject(proposal) }
                            )
                        case .external(let call):
                            ExternalToolApprovalCard(
                                proposal: call,
                                isFirst: isFirst,
                                approve: { viewModel.approve(proposal) },
                                reject: { viewModel.reject(proposal) },
                                alwaysAllow: {
                                    MCPServerStore.alwaysAllow(tool: call.tool.toolName, onServer: call.tool.serverID)
                                    viewModel.approve(proposal)
                                }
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

/// What the user has decided so far on cards that are still waiting: the parts of an edit they
/// turned off, and answers they've begun. Kept with the chat, because the cards go away while
/// another chat is shown, and ⌘↩ would then accept the parts that had been turned off.
@MainActor
final class ApprovalChoices {
    struct Answer {
        var picked: [String]
        var note: String
    }

    var leftOut: [UUID: Set<LineDiff.Hunk.ID>] = [:]
    var answers: [UUID: Answer] = [:]

    /// Forgets the cards that have been dealt with.
    func keepOnly(_ ids: Set<UUID>) {
        leftOut = leftOut.filter { ids.contains($0.key) }
        answers = answers.filter { ids.contains($0.key) }
    }
}

/// A diff as tall as it needs to be, up to a limit. Making every row of a long one at once held
/// up the app for most of a second, so past a few rows only those on screen are made. By then it
/// fills the height, which a lazy stack can't be measured for.
private struct DiffScrollView<Rows: View>: View {
    let rowCount: Int
    let maxHeight: CGFloat
    var verticalPadding: CGFloat = 0
    @ViewBuilder let rows: Rows

    /// The shortest a row can be. Enough of them are sure to fill the height.
    private static var minimumRowHeight: CGFloat { 16 }

    var body: some View {
        if CGFloat(rowCount) * Self.minimumRowHeight > maxHeight {
            ScrollView {
                LazyVStack(spacing: 0) {
                    rows
                }
                .padding(.vertical, verticalPadding)
            }
            .frame(height: maxHeight)
        } else {
            FittingScrollView(maxHeight: maxHeight) {
                VStack(spacing: 0) {
                    rows
                }
                .padding(.vertical, verticalPadding)
            }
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
                    .frame(width: MayuMetrics.iconWidth)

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
struct EditApprovalCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let proposal: ProjectFileEditProposal
    let projectPath: String?
    let choices: ApprovalChoices
    let maxDiffHeight: CGFloat
    /// The first card waiting. Only it answers to ⌘↩.
    var isFirst = false
    /// Makes the parts that are kept. Keeping them all makes the whole edit.
    let approve: (Set<LineDiff.Hunk.ID>, [LineDiff.Hunk]) -> Void
    let reject: () -> Void
    /// Nil until the diff is ready. Accept is off until then, because nobody should be asked
    /// to accept a change they can't see.
    @State private var lines: [ProjectDiffLine]?
    /// Each place the edit touches, which can be kept or left out on its own.
    @State private var parts: [DiffPart] = []
    @State private var kept: Set<LineDiff.Hunk.ID> = []
    /// Of the whole change, not only the lines shown.
    @State private var counts = LineDiff.Counts()

    private nonisolated static let lineLimit = 400
    /// Past this many, an edit is reviewed as a whole: too many parts to go through one by one.
    private nonisolated static let hunkLimit = 30

    /// Whether the edit is shown part by part, each with its own Keep switch.
    private var isByPart: Bool {
        parts.count > 1
    }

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

            if lines != nil {
                ChangeCounts(additions: counts.additions, deletions: counts.deletions)
            }
        } content: {
            if let lines {
                if lines.isEmpty {
                    Text("No lines change.")
                        .font(.mayuLabel)
                        .foregroundStyle(Color.mayuSecondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                } else if isByPart {
                    DiffScrollView(rowCount: parts.reduce(0) { $0 + $1.lines.count }, maxHeight: min(320, maxDiffHeight)) {
                        ForEach(parts) { part in
                            HunkSection(part: part, isKept: isKept(part))
                        }
                    }
                } else {
                    DiffScrollView(rowCount: lines.count, maxHeight: min(240, maxDiffHeight), verticalPadding: 4) {
                        DiffRows(lines: lines)
                    }
                }
            } else {
                InlineSpinner()
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        } actions: {
            if isByPart {
                Text("Keep only the parts you want.")
                    .font(.mayuCaption)
                    .foregroundStyle(Color.mayuTertiary)
                    .padding(.leading, 6)
            }

            Spacer()

            Button("Reject", action: reject)
                .buttonStyle(.mayuSecondary)
            Button {
                approve(kept, parts.map(\.hunk))
            } label: {
                Text(acceptTitle)
                    .monospacedDigit()
                    // The number rolls as parts are kept and left out.
                    .contentTransition(reduceMotion ? .identity : .numericText(value: Double(kept.count)))
            }
            .buttonStyle(.mayuPrimary)
            .keyboardShortcut(isFirst ? KeyboardShortcut(.return, modifiers: .command) : nil)
            .help(isFirst ? "\(acceptTitle) (⌘↩)" : acceptTitle)
            .disabled(lines == nil || (isByPart && kept.isEmpty))
        }
        .task(id: proposal.id) {
            let proposal = proposal

            let (diff, loaded, total) = await Task.detached(priority: .userInitiated) {
                let diff = LineDiff.lines(from: proposal.originalContent, to: proposal.proposedContent, limit: Self.lineLimit)
                // A new file is one part.
                let parts = proposal.originalContent == nil
                    ? []
                    : LineDiff.hunks(from: proposal.originalContent, to: proposal.proposedContent)
                // Counted apart from the lines shown, which stop at a limit.
                let total = LineDiff.counts(from: proposal.originalContent, to: proposal.proposedContent)
                return (diff, parts.count <= Self.hunkLimit ? parts.map(DiffPart.init) : [], total)
            }.value

            counts = total
            parts = loaded
            // Without the parts already turned off, before looking at another chat.
            kept = Set(loaded.map(\.id)).subtracting(choices.leftOut[proposal.id] ?? [])
            lines = diff
        }
    }

    private func isKept(_ part: DiffPart) -> Binding<Bool> {
        Binding {
            kept.contains(part.id)
        } set: { isKept in
            if isKept {
                kept.insert(part.id)
            } else {
                kept.remove(part.id)
            }

            choices.leftOut[proposal.id] = Set(parts.map(\.id)).subtracting(kept)
        }
    }

    private var acceptTitle: String {
        isByPart && kept.count < parts.count ? "Accept \(kept.count) of \(parts.count)" : "Accept"
    }

    private var displayPath: String {
        projectPath.map { ProjectFileAccess.relativePath(proposal.path, projectRoot: $0) }
            ?? (proposal.path as NSString).lastPathComponent
    }
}

/// One part of an edit: where it is, a switch to keep it, and its lines. Not in a stack of its
/// own, so that a lazy one around it only makes the rows on screen.
private struct HunkSection: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let part: DiffPart
    @Binding var isKept: Bool
    /// The check draws itself only when the user puts it back, not when the card appears.
    @State private var hasChanged = false

    var body: some View {
        HStack(spacing: 8) {
            Text(part.hunk.title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.mayuSecondary)

            Spacer()

            Button {
                hasChanged = true

                withAnimation(reduceMotion ? .mayuQuick : .mayuSmooth) {
                    isKept.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    if isKept {
                        DrawnMark("checkmark.circle.fill", circle: "circle.fill", draws: hasChanged)
                    } else {
                        Image(systemName: "circle")
                    }

                    Text(isKept ? "Keep" : "Skip")
                }
                .font(.system(size: 11.5, weight: .medium))
                .frame(maxHeight: .infinity)
            }
            .buttonStyle(.mayuText)
            .help(isKept ? "Leave this part out" : "Keep this part")
            .accessibilityLabel("Keep \(part.hunk.title)")
            .accessibilityValue(isKept ? "Kept" : "Left out")
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background { Color.mayuFill }

        Color.clear.frame(height: 4)

        DiffRows(lines: part.lines)
            .opacity(isKept ? 1 : 0.4)

        Color.clear.frame(height: 4)
    }
}

/// A file the agent wants to delete or move. Nothing happens until it's accepted.
private struct MoveApprovalCard: View {
    let proposal: ProjectFileMoveProposal
    let projectPath: String?
    /// The first card waiting. Only it answers to ⌘↩.
    var isFirst = false
    let approve: () -> Void
    let reject: () -> Void

    var body: some View {
        let action = FileMoveWording(from: relative(proposal.path), to: proposal.destination.map(relative))

        ApprovalCard(title: action.verb, systemImage: action.systemImage) {
            Text(action.destinationName.map { "\(action.sourceName) to \($0)" } ?? action.sourceName)
                .font(.mayuCodeSmall)
                .foregroundStyle(Color.mayuSecondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 8)
        } content: {
            // Whole paths, on as many lines as they need: a name alone could be any folder's.
            VStack(alignment: .leading, spacing: 6) {
                if let destination = proposal.destination {
                    pathRow("From", proposal.path)
                    pathRow("To", destination)
                } else {
                    pathRow("File", proposal.path)

                    Text("It will be moved to the Trash.")
                        .font(.mayuLabel)
                        .foregroundStyle(Color.mayuSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
        } actions: {
            Spacer()

            Button("Reject", action: reject)
                .buttonStyle(.mayuSecondary)
            Button(action.verb, action: approve)
                .buttonStyle(.mayuPrimary)
                .keyboardShortcut(isFirst ? KeyboardShortcut(.return, modifiers: .command) : nil)
                .help(isFirst ? "\(action.verb) (⌘↩)" : action.verb)
        }
    }

    private func pathRow(_ label: String, _ path: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.mayuLabel)
                .foregroundStyle(Color.mayuSecondary)
                .frame(width: 36, alignment: .leading)

            Text(relative(path))
                .font(.mayuCodeSmall)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func relative(_ path: String) -> String {
        projectPath.map { ProjectFileAccess.relativePath(path, projectRoot: $0) } ?? path
    }
}

/// A command the agent wants to run.
private struct CommandApprovalCard: View {
    let proposal: ProjectCommandProposal
    /// The first card waiting. Only it answers to ⌘↩.
    var isFirst = false
    let approve: () -> Void
    let reject: () -> Void
    /// Runs the command and stops asking about it. Nil if that isn't allowed for this command.
    let alwaysAllow: (() -> Void)?

    var body: some View {
        ApprovalCard(title: proposal.runsInBackground ? "Run in background" : "Run command", systemImage: "terminal") {
            Spacer(minLength: 8)

            if let risk = proposal.riskReason {
                Label(risk, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.mayuCaution)
                    .lineLimit(1)
                    .layoutPriority(1)
                    .help(risk)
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
                // Doesn't look like the obvious choice when the command is risky, and a risky
                // command is never run by a shortcut.
                .buttonStyle(MayuButtonStyle(kind: proposal.riskReason == nil ? .primary : .destructive))
                .keyboardShortcut(isFirst && proposal.riskReason == nil ? KeyboardShortcut(.return, modifiers: .command) : nil)
                .help(isFirst && proposal.riskReason == nil ? "Run (⌘↩)" : "Run")
        }
    }
}

/// The agent's question: a button for each choice, a field to answer in your own words, and
/// Skip.
struct QuestionCard: View {
    let proposal: QuestionProposal
    let choices: ApprovalChoices
    /// The first card waiting. Only it answers to ⌘↩.
    var isFirst = false
    let answer: ([String], String) -> Void
    let skip: () -> Void
    @State private var picked: [String] = []
    @State private var note = ""
    @FocusState private var isNoteFocused: Bool

    private var question: UserQuestions.Question {
        proposal.question
    }

    private var canSend: Bool {
        !picked.isEmpty || !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "questionmark.bubble")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.mayuSecondary)
                    // The column of the numbers below, so the question lines up with its answers.
                    .frame(width: 20)

                Text(question.text)
                    .font(.system(size: 14, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 14)
            .padding(.top, 13)
            .padding(.bottom, 8)

            VStack(spacing: 2) {
                ForEach(Array(question.options.enumerated()), id: \.element.id) { index, option in
                    QuestionOptionRow(
                        number: index + 1,
                        option: option,
                        allowsSeveral: question.allowsSeveral,
                        isPicked: picked.contains(option.label)
                    ) {
                        pick(option)
                    }
                }
            }
            .padding(.horizontal, 6)

            TextField("Or write your own answer", text: $note, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .lineLimit(1...4)
                .focused($isNoteFocused)
                .onSubmit(send)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.mayuFill, in: .rect(cornerRadius: MayuMetrics.smallRadius, style: .continuous))
                .padding(.horizontal, 14)
                .padding(.top, 8)

            HStack(spacing: 8) {
                Text(question.allowsSeveral ? "Pick any that apply." : "Pick one, or write your own.")
                    .font(.mayuCaption)
                    .foregroundStyle(Color.mayuTertiary)
                    .padding(.leading, 6)

                Spacer()

                Button("Skip", action: skip)
                    .buttonStyle(.mayuQuiet)
                    .help("Let the agent carry on with its best judgment")
                Button("Send", action: send)
                    .buttonStyle(.mayuPrimary)
                    .disabled(!canSend)
                    .keyboardShortcut(isFirst ? KeyboardShortcut(.return, modifiers: .command) : nil)
            }
            .padding(8)
            .padding(.top, 4)
        }
        .mayuCard(fill: .mayuRaised, stroke: .mayuOutline)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Question: \(question.text)")
        .onAppear {
            if let started = choices.answers[proposal.id] {
                picked = started.picked
                note = started.note
            }
        }
        .onChange(of: picked) { keepAnswer() }
        .onChange(of: note) { keepAnswer() }
    }

    /// So a half-written answer is still there after looking at another chat.
    private func keepAnswer() {
        choices.answers[proposal.id] = ApprovalChoices.Answer(picked: picked, note: note)
    }

    private func pick(_ option: UserQuestions.Question.Option) {
        if question.allowsSeveral {
            if let index = picked.firstIndex(of: option.label) {
                picked.remove(at: index)
            } else {
                picked.append(option.label)
            }
        } else if picked == [option.label] {
            picked = []
        } else {
            picked = [option.label]

            // One choice and nothing written: that's the answer.
            if note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                send()
            }
        }
    }

    private func send() {
        guard canSend else {
            return
        }

        // In the order they're listed, not the order they were clicked.
        let ordered = question.options.map(\.label).filter(picked.contains)
        answer(ordered, note)
    }
}

private struct QuestionOptionRow: View {
    let number: Int
    let option: UserQuestions.Question.Option
    let allowsSeveral: Bool
    let isPicked: Bool
    let pick: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: pick) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("\(number)")
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(isPicked ? Color.mayuOnInk : Color.mayuSecondary)
                    .frame(width: 20, height: 20)
                    .background(isPicked ? Color.mayuInk : Color.mayuFill, in: allowsSeveral ? AnyShape(.rect(cornerRadius: 5)) : AnyShape(.circle))

                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label)
                        .font(.system(size: 13.5, weight: isPicked ? .semibold : .regular))

                    if let detail = option.detail {
                        Text(detail)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color.mayuSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(
                isPicked ? Color.mayuFillStrong : (isHovered ? Color.mayuFill : .clear),
                in: .rect(cornerRadius: MayuMetrics.smallRadius, style: .continuous)
            )
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.mayuQuick, value: isHovered)
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }
}

/// A call to a tool on one of the user's MCP servers, with exactly what it will be sent.
private struct ExternalToolApprovalCard: View {
    let proposal: ExternalToolProposal
    /// The first card waiting. Only it answers to ⌘↩.
    var isFirst = false
    let approve: () -> Void
    let reject: () -> Void
    let alwaysAllow: () -> Void

    /// The arguments, laid out to read, or as they came if they aren't JSON.
    private static func layOut(_ proposal: ExternalToolProposal) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: Data(proposal.argumentsJSON.utf8)),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            return proposal.argumentsJSON
        }

        return String(decoding: data, as: UTF8.self)
    }

    var body: some View {
        let arguments = Self.layOut(proposal)

        ApprovalCard(title: "Use \(proposal.tool.toolName)", systemImage: "puzzlepiece.extension") {
            Text("on \(proposal.tool.serverName)")
                .font(.system(size: 12.5))
                .foregroundStyle(Color.mayuSecondary)
                .lineLimit(1)

            Spacer(minLength: 8)
        } content: {
            ScrollView {
                Text(arguments.isEmpty || arguments == "{}" ? "No arguments" : arguments)
                    .font(.mayuCodeSmall)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .frame(maxHeight: 220)
            .fixedSize(horizontal: false, vertical: true)
            .background { Color.mayuCode }
        } actions: {
            Button("Always Allow", action: alwaysAllow)
                .buttonStyle(.mayuQuiet)
                .help("Run this tool now, and don’t ask about it again. You can change this in Settings → MCP servers.")

            Spacer()

            Button("Reject", action: reject)
                .buttonStyle(.mayuSecondary)
            Button("Allow", action: approve)
                .buttonStyle(.mayuPrimary)
                .keyboardShortcut(isFirst ? KeyboardShortcut(.return, modifiers: .command) : nil)
                .help(isFirst ? "Allow (⌘↩)" : "Allow")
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
