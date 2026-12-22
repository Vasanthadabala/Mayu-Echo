import SwiftUI

private enum MessageTime {
    static func text(_ date: Date) -> String {
        date.formatted(
            Calendar.current.isDateInToday(date)
                ? .dateTime.hour().minute()
                : .dateTime.day().month().hour().minute()
        )
    }
}

/// The buttons under a message. Shown on the newest message, and on others when the pointer
/// is over them. They always take up space, so nothing moves when they appear.
private struct MessageActions<Content: View>: View {
    let isVisible: Bool
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 2) {
            content
        }
        .frame(height: 26)
        .opacity(isVisible ? 1 : 0)
        .animation(.mayuQuick, value: isVisible)
    }
}

// MARK: - User

struct UserMessageView: View, Equatable {
    let message: LLMMessage
    let isLatest: Bool
    let canEdit: Bool
    let canRestore: Bool
    /// Sends the edited message. False if it can't be, and it stays open to be changed.
    let saveEdit: (String) -> Bool
    let restore: () -> Void
    @State private var isHovered = false
    @State private var isEditing = false
    @State private var draft = ""
    @FocusState private var isFocused: Bool

    /// A command's instructions are for the model. The user already sees the command they typed.
    private var attachments: [MessageAttachment] {
        (message.attachments ?? []).filter { $0.kind != .command }
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if !attachments.isEmpty {
                AttachmentStrip(attachments: attachments)
                    .fixedSize(horizontal: attachments.count < 5, vertical: true)
            }

            if isEditing, canEdit {
                editor
            } else {
                if !message.content.isEmpty {
                    // Can be selected, copied, and dragged out, like a reply.
                    SelectableText(text: MarkdownText.plain(message.content), hugsWidth: true)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 10)
                        .background(Color.mayuFill, in: .rect(cornerRadius: 18))
                }

                MessageActions(isVisible: isHovered || isLatest) {
                    Text(MessageTime.text(message.createdAt))
                        .font(.mayuCaption)
                        .foregroundStyle(Color.mayuTertiary)
                        .padding(.trailing, 4)

                    CopyButton(title: "Copy message") { message.content }

                    if canEdit {
                        IconButton("Edit message", systemImage: "pencil") {
                            draft = message.content
                            isEditing = true
                        }
                    }

                    if canRestore {
                        IconButton(
                            "Restore the chat and files to before this message",
                            systemImage: "clock.arrow.circlepath",
                            action: restore
                        )
                    }
                }
            }
        }
        .padding(.leading, 96)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .contentShape(.rect)
        .onHover { isHovered = $0 }
        // Sending something else meanwhile means this message can't be edited any more.
        // Its Send would delete the messages after it.
        .onChange(of: canEdit) {
            if !canEdit {
                isEditing = false
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .trailing, spacing: 10) {
            TextField("Message", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.mayuBody)
                .lineSpacing(4)
                .lineLimit(2...12)
                .focused($isFocused)
                .onAppear { isFocused = true }
                .onExitCommand { isEditing = false }

            HStack(spacing: 8) {
                Button("Cancel") { isEditing = false }
                    .buttonStyle(.mayuQuiet)
                    .help("Cancel (⎋)")

                Button("Send") {
                    if saveEdit(draft) {
                        isEditing = false
                    }
                }
                .buttonStyle(.mayuPrimary)
                .keyboardShortcut(.return, modifiers: .command)
                .help("Send (⌘↩)")
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .mayuCard(fill: .mayuRaised, stroke: .mayuOutline, radius: 18)
    }
}

// MARK: - Assistant

struct AssistantMessageView: View, Equatable {
    let message: LLMMessage
    let isStreaming: Bool
    let isLatest: Bool
    let stats: GenerationStats?
    let canRegenerate: Bool
    let regenerate: () -> Void
    /// Starts a new chat with the conversation up to this reply. Nil where it isn't offered.
    var branch: (() -> Void)?
    @State private var isHovered = false

    var body: some View {
        // The model's thinking is never shown, only that it's thinking.
        let answer = ReasoningText.split(message.content).answer
        // Some models send blank lines before the answer. Keep the indicator up until then.
        let hasAnswer = WorkingRow.hasAnswer(message)

        VStack(alignment: .leading, spacing: 10) {
            if hasAnswer {
                MarkdownView(text: answer)
            } else if isStreaming {
                ThinkingIndicator()
            }

            // A reply that also used tools isn't the final answer, so it doesn't need these.
            if hasAnswer, !isStreaming, message.toolCalls?.isEmpty ?? true {
                MessageActions(isVisible: isHovered || isLatest) {
                    CopyButton(title: "Copy reply") { answer }

                    if canRegenerate {
                        IconButton("Try again", systemImage: "arrow.clockwise", action: regenerate)
                    }

                    if let branch {
                        IconButton(
                            "Branch from here: a new chat with the conversation up to this reply",
                            systemImage: "arrow.triangle.branch",
                            action: branch
                        )
                    }

                    Text([MessageTime.text(message.createdAt), stats?.summary]
                        .compactMap(\.self)
                        .joined(separator: " · "))
                        .font(.mayuCaption)
                        .monospacedDigit()
                        .foregroundStyle(Color.mayuTertiary)
                        // One line, so a narrow column doesn't push it out of its row.
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, 6)
                        .help(stats?.details ?? "")
                }
                // Lines up the first icon with the text above it.
                .padding(.leading, -6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .onHover { isHovered = $0 }
    }
}

struct ThinkingIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Sized like `LiveStatusRow`, which takes its place, so the text doesn't shift.
        HStack(spacing: 7) {
            EchoMark(size: 18)
                .phaseAnimator([false, true]) { mark, isDimmed in
                    mark.opacity(isDimmed && !reduceMotion ? 0.35 : 1)
                } animation: { _ in
                    .easeInOut(duration: 0.8)
                }
                .frame(width: MayuMetrics.iconWidth)

            Text("Thinking")
                .font(.mayuLabel)

            TurnProgressLabel()
        }
        .foregroundStyle(Color.mayuSecondary)
        .frame(height: 26)
        .accessibilityElement(children: .combine)
    }
}

/// Marks where `/compact` summarized the conversation.
struct ConversationSummaryRow: View {
    let text: String
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(.mayuSmooth) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 12) {
                    Hairline()

                    HStack(spacing: 6) {
                        Text("Messages above were summarized")
                            .font(.mayuCaption)
                        DisclosureChevron(isExpanded: isExpanded)
                    }
                    .fixedSize()

                    Hairline()
                }
                .frame(height: 24)
            }
            .buttonStyle(.mayuText)
            .help("The model now sees this summary instead of the messages above")

            if isExpanded {
                MarkdownView(text: text)
                    .padding(16)
                    .mayuCard()
            }
        }
    }
}

/// The result of a command the user ran with /terminal.
struct TerminalResultView: View, Equatable {
    let message: LLMMessage

    static func == (lhs: TerminalResultView, rhs: TerminalResultView) -> Bool {
        lhs.message == rhs.message
    }

    var body: some View {
        if let result = TerminalOutput(content: message.content) {
            let status = ToolActivityStatus(message: message)

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text("$ \(result.command)")
                        .font(.mayuCodeText)
                        .fontWeight(.medium)
                        .lineLimit(2)
                        .textSelection(.enabled)

                    Spacer(minLength: 8)

                    if let label = status.label {
                        Tag(text: label, color: status == .failed ? .mayuRemoved : .mayuSecondary)
                    }

                    CopyButton(title: "Copy output", size: 24) { result.output }
                }
                .padding(.leading, 14)
                .padding(.trailing, 7)
                .padding(.vertical, 6)
                .help(result.headline)

                Hairline()
                CommandOutputView(text: result.output)
            }
            .mayuCard(fill: .mayuCode)
        } else {
            // It's still running, or was saved by an older version.
            MarkdownView(text: message.content)
        }
    }
}

/// Command output. Scrolls when it's long.
struct CommandOutputView: View {
    let text: String
    var maxHeight: CGFloat = 280

    /// Enough to be useful without making a huge result slow to show.
    private static let displayLimit = 12_000

    var body: some View {
        FittingScrollView(maxHeight: maxHeight) {
            Text(text.count > Self.displayLimit
                ? text.prefix(Self.displayLimit) + "\n… [only the beginning is shown]"
                : text)
                .font(.mayuCodeSmall)
                .lineSpacing(3)
                .foregroundStyle(Color.mayuSecondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
        }
    }
}

// Rows compare only what they show. Their actions are rebuilt on every redraw but always do
// the same thing for the same message, so comparing them would only stop rows being skipped.
extension UserMessageView {
    static func == (lhs: UserMessageView, rhs: UserMessageView) -> Bool {
        lhs.message == rhs.message
            && lhs.isLatest == rhs.isLatest
            && lhs.canEdit == rhs.canEdit
            && lhs.canRestore == rhs.canRestore
    }
}

extension AssistantMessageView {
    static func == (lhs: AssistantMessageView, rhs: AssistantMessageView) -> Bool {
        lhs.message == rhs.message
            && lhs.isStreaming == rhs.isStreaming
            && lhs.isLatest == rhs.isLatest
            && lhs.stats == rhs.stats
            && lhs.canRegenerate == rhs.canRegenerate
            && (lhs.branch == nil) == (rhs.branch == nil)
    }
}
