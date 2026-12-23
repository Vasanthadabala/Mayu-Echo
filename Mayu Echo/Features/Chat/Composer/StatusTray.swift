import SwiftUI

/// Everything that needs attention, in one place attached to the top of the message box.
/// It's hidden when there's nothing to show.
struct StatusTray: View {
    @ObservedObject var viewModel: ChatSessionViewModel
    /// The running command's output, followed by its own row only.
    let live: LiveTurn
    let editQueuedPrompt: (QueuedPrompt) -> Void

    /// Lines the tray's bottom edge up with the straight part of the message box's top edge.
    private static let inset = MayuMetrics.panelRadius

    var body: some View {
        Group(subviews: rows) { rows in
            if !rows.isEmpty {
                let shape = UnevenRoundedRectangle(
                    topLeadingRadius: 14,
                    topTrailingRadius: 14,
                    style: .continuous
                )

                VStack(spacing: 0) {
                    ForEach(rows) { row in
                        if row.id != rows.first?.id {
                            Hairline()
                        }

                        row
                    }
                }
                .background(Color.mayuSurface, in: shape)
                .clipShape(shape)
                .overlay { shape.strokeBorder(Color.mayuHairline) }
                // Tucks the bottom line under the message box's own outline.
                .padding(.bottom, -1)
                .padding(.horizontal, Self.inset)
                .transition(.opacity)
            }
        }
        .animation(.mayuSmooth, value: shownRows)
    }

    /// Which rows are showing, so they ease in and out instead of jumping.
    private var shownRows: [Int] {
        [
            viewModel.turnError == nil ? 0 : 1,
            viewModel.notice == nil ? 0 : 1,
            viewModel.isCompacting ? 1 : 0,
            viewModel.liveCommand == nil ? 0 : 1,
            viewModel.canBuildPlan ? 1 : 0,
            viewModel.queuedPrompts.count
        ]
    }

    @ViewBuilder
    private var rows: some View {
        if let error = viewModel.turnError {
            TrayMessage(text: error, isError: true, dismiss: viewModel.dismissError) {
                // With steps already done, it carries on from the one that failed.
                Button(viewModel.retryContinues ? "Continue" : "Try Again", action: viewModel.retry)
                    .buttonStyle(.mayuSecondary)
                    .help(viewModel.retryContinues
                        ? "Carry on from where it stopped. What’s been done is kept."
                        : "Send the message again")
            }
        }

        if let notice = viewModel.notice {
            TrayMessage(text: notice, isError: false, dismiss: { viewModel.notice = nil }) {
                EmptyView()
            }
        }

        if viewModel.isCompacting {
            TrayRow {
                InlineSpinner()
                Text("Summarizing the conversation…")
                Spacer(minLength: 0)
            }
        }

        if let command = viewModel.liveCommand {
            LiveCommandRow(command: command, live: live, stop: viewModel.cancel)
        }

        // The agent's task list is in the conversation, above what it's doing now.

        if viewModel.canBuildPlan {
            TrayRow {
                Image(systemName: "list.bullet.clipboard")
                    .foregroundStyle(Color.mayuSecondary)
                    .frame(width: 16)
                Text("Reply to change the plan, or build it when you’re ready.")
                    .foregroundStyle(Color.mayuSecondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("Build", action: viewModel.buildPlan)
                    .buttonStyle(.mayuPrimary)
            }
        }

        if !viewModel.queuedPrompts.isEmpty {
            QueueRow(
                prompts: viewModel.queuedPrompts,
                isGenerating: viewModel.isGenerating,
                canInterrupt: viewModel.canInterruptReply,
                sendNow: viewModel.sendQueuedPromptNow,
                edit: editQueuedPrompt,
                remove: viewModel.removeQueuedPrompt
            )
        }

        // Changes are in the Details panel and the Changes tab, not here.
    }
}

private struct TrayRow<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 8) {
            content
        }
        .font(.mayuLabel)
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 5)
        .frame(minHeight: 38)
    }
}

private struct TrayMessage<Actions: View>: View {
    let text: String
    let isError: Bool
    let dismiss: () -> Void
    @ViewBuilder let actions: Actions

    var body: some View {
        TrayRow {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle")
                .foregroundStyle(isError ? Color.mayuRemoved : Color.mayuSecondary)
                .frame(width: 16)

            Text(text)
                .lineLimit(5)
                // The rest of a long error, which stops at five lines.
                .help(text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 3)

            actions
            IconButton("Dismiss", systemImage: "xmark", size: 24, action: dismiss)
        }
    }
}

private struct QueueRow: View {
    let prompts: [QueuedPrompt]
    let isGenerating: Bool
    /// The model is thinking or writing, so Send now cuts that short rather than waiting for
    /// a step that's running.
    let canInterrupt: Bool
    let sendNow: (QueuedPrompt) -> Void
    let edit: (QueuedPrompt) -> Void
    let remove: (QueuedPrompt) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text("Queued")
                    .foregroundStyle(Color.mayuSecondary)
                Text("\(prompts.count)")
                    .foregroundStyle(Color.mayuTertiary)
                    .monospacedDigit()

                Spacer(minLength: 8)

                Text(summary)
                    .font(.mayuCaption)
                    .foregroundStyle(Color.mayuTertiary)
                    .lineLimit(1)
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 14)
            .padding(.top, 9)
            .padding(.bottom, 3)
            .accessibilityElement(children: .combine)

            ForEach(Array(prompts.enumerated()), id: \.element.id) { index, prompt in
                QueuedPromptRow(
                    number: index + 1,
                    prompt: prompt,
                    // The heading already says so when they all join.
                    showsStepLabel: !allJoin,
                    sendNowTitle: sendNowTitle,
                    // One that already goes at the next step can only go sooner by cutting
                    // the reply short.
                    canSendNow: !prompt.sendsAtNextStep || canInterrupt,
                    sendNow: { sendNow(prompt) },
                    edit: { edit(prompt) },
                    remove: { remove(prompt) }
                )
            }
        }
        .padding(.bottom, 6)
    }

    private var sendNowTitle: String {
        guard isGenerating else {
            return "Send now"
        }

        return canInterrupt
            ? "Send now: the agent stops writing and reads it right away"
            : "Send now: the agent reads it when the step it’s on finishes"
    }

    /// Whether every message joins the agent's work at its next step.
    private var allJoin: Bool {
        isGenerating && prompts.allSatisfy(\.sendsAtNextStep)
    }

    private var summary: String {
        if !isGenerating {
            return "Waiting to send"
        }

        return allJoin ? "The agent reads these at its next step" : "Sends when the agent finishes"
    }
}

/// One queued message. Its buttons show when the pointer is over it, so the list stays calm.
private struct QueuedPromptRow: View {
    let number: Int
    let prompt: QueuedPrompt
    let showsStepLabel: Bool
    let sendNowTitle: String
    let canSendNow: Bool
    let sendNow: () -> Void
    let edit: () -> Void
    let remove: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            Text("\(number)")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(Color.mayuSecondary)
                .frame(width: 18, height: 18)
                .background(Color.mayuFill, in: .circle)

            Text(prompt.text.isEmpty ? "Attachments" : prompt.text)
                .font(.mayuLabel)
                .foregroundStyle(Color.mayuInk)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(prompt.text)

            if !prompt.attachments.isEmpty {
                HStack(spacing: 3) {
                    Image(systemName: "paperclip")
                    Text("\(prompt.attachments.count)")
                        .monospacedDigit()
                }
                .font(.mayuCaption)
                .foregroundStyle(Color.mayuTertiary)
            }

            if prompt.sendsAtNextStep, showsStepLabel {
                Text("Sends at the next step")
                    .font(.mayuCaption)
                    .foregroundStyle(Color.mayuSecondary)
                    .lineLimit(1)
                    .fixedSize()
            }

            HStack(spacing: 2) {
                if canSendNow {
                    IconButton(sendNowTitle, systemImage: "arrow.up", size: 24, action: sendNow)
                }

                IconButton("Edit", systemImage: "pencil", size: 24, action: edit)
                IconButton("Remove", systemImage: "trash", size: 24, action: remove)
            }
            .opacity(isHovered ? 1 : 0)
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(minHeight: 32)
        .background(isHovered ? Color.mayuFill : .clear, in: .rect(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 4)
        .contentShape(.rect)
        .onHover { isHovered = $0 }
        .animation(.mayuQuick, value: isHovered)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Queued message \(number): \(prompt.text.isEmpty ? "Attachments" : prompt.text)")
        .accessibilityAction(named: sendNowTitle, sendNow)
        .accessibilityAction(named: "Edit", edit)
        .accessibilityAction(named: "Remove", remove)
    }
}

/// A running command and the latest part of its output.
private struct LiveCommandRow: View {
    let command: ChatSessionViewModel.LiveCommand
    let live: LiveTurn
    let stop: () -> Void

    private var output: String {
        live.commandOutput
    }

    private static let bottomID = "live-command-bottom"

    var body: some View {
        VStack(spacing: 0) {
            TrayRow {
                InlineSpinner()

                Text(command.command)
                    .font(.mayuCodeText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(command.command)

                Spacer(minLength: 8)

                Button("Stop", action: stop)
                    .buttonStyle(.mayuSecondary)
            }

            if !output.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(output)
                                .font(.mayuCodeSmall)
                                .lineSpacing(3)
                                .foregroundStyle(Color.mayuSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)

                            Color.clear
                                .frame(height: 1)
                                .id(Self.bottomID)
                        }
                    }
                    .frame(height: 120)
                    .background { Color.mayuCode }
                    .onAppear { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
                    .onChange(of: output) {
                        proxy.scrollTo(Self.bottomID, anchor: .bottom)
                    }
                }
            }
        }
    }
}

struct ProgressRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let progress: Double
    var color = Color.primary

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.mayuFillStrong, lineWidth: 2)

            Circle()
                .trim(from: 0, to: min(max(progress, 0), 1))
                .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        // By whole percents, so it isn't set off by every letter typed.
        .animation(reduceMotion ? nil : .mayuSettle, value: Int((progress * 100).rounded()))
        .padding(1)
        .accessibilityHidden(true)
    }
}
