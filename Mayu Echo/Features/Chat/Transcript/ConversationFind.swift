import AppKit
import SwiftUI

/// Finding text in the conversation on screen (⌘F).
///
/// A match is a whole message. Stepping goes from one message to the next, and every place
/// the text appears in the conversation is highlighted.
nonisolated struct ConversationFind: Equatable, Sendable {
    var isPresented = false
    var query = ""
    /// The messages that contain the text, oldest first.
    private(set) var matches: [LLMMessage.ID] = []
    /// Which match is the current one.
    private(set) var index = 0

    /// The text to highlight. Empty while the bar is closed.
    var highlight: String {
        isPresented ? trimmedQuery : ""
    }

    /// The message that's scrolled to and marked.
    var current: LLMMessage.ID? {
        isPresented && matches.indices.contains(index) ? matches[index] : nil
    }

    /// "2 of 5", or why there's nothing to step through.
    var countLabel: String {
        if trimmedQuery.isEmpty {
            return ""
        }

        return matches.isEmpty ? "No matches" : "\(index + 1) of \(matches.count)"
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Looks again, after the text or the conversation changed. Stays on the current match if
    /// it still matches. Otherwise it starts at the newest one, which is nearest to where the
    /// conversation opens.
    mutating func update(messages: [LLMMessage]) {
        let text = trimmedQuery
        let previous = matches.indices.contains(index) ? matches[index] : nil

        matches = text.isEmpty
            ? []
            : messages
                .filter { Self.text(of: $0)?.localizedStandardContains(text) == true }
                .map(\.id)
        index = previous.flatMap(matches.firstIndex) ?? max(matches.count - 1, 0)
    }

    /// Moves to an older match (-1) or a newer one (1), going round at either end.
    mutating func step(by offset: Int) {
        guard !matches.isEmpty else {
            return
        }

        index = ((index + offset) % matches.count + matches.count) % matches.count
    }

    /// What the conversation shows of a message as text, or nil if it shows none.
    static func text(of message: LLMMessage) -> String? {
        text(message.content, by: message.role)
    }

    static func text(_ content: String, by role: LLMMessage.Role) -> String? {
        switch role {
        case .user:
            return content
        case .assistant:
            // The model's thinking is never shown.
            return ReasoningText.split(content).answer
        case .system, .tool:
            // Summaries are closed until opened, and tool results are shown as steps.
            return nil
        }
    }
}

extension EnvironmentValues {
    /// Text to highlight wherever the conversation shows it. Empty when Find is closed.
    @Entry var findHighlight = ""
}

/// The bar that Find opens over the top of the conversation.
struct FindBar: View {
    @Binding var find: ConversationFind
    /// Changes each time the field should take focus.
    let focusRequest: Int
    let close: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.mayuSecondary)
                .padding(.trailing, 4)
                .accessibilityHidden(true)

            TextField("Find in this chat", text: $find.query)
                .textFieldStyle(.plain)
                .font(.mayuLabel)
                .focused($isFocused)
                .frame(width: 170)
                // Like a terminal's scrollback: Return goes back through the conversation,
                // and ⇧Return comes forward again.
                .onSubmit {
                    let isShiftDown = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
                    find.step(by: isShiftDown ? 1 : -1)
                }

            Text(find.countLabel)
                .font(.mayuCaption)
                .monospacedDigit()
                .foregroundStyle(Color.mayuTertiary)
                .fixedSize()
                .padding(.horizontal, 4)

            IconButton("Older match (↩)", systemImage: "chevron.up", size: 24) {
                find.step(by: -1)
            }
            .disabled(find.matches.count < 2)

            IconButton("Newer match (⇧↩)", systemImage: "chevron.down", size: 24) {
                find.step(by: 1)
            }
            .disabled(find.matches.count < 2)

            IconButton("Close (Esc)", systemImage: "xmark", size: 24, action: close)
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: 36)
        .mayuFloatingPanel(radius: 18)
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .onAppear { isFocused = true }
        .onChange(of: focusRequest) { isFocused = true }
        .onKeyPress(.escape) {
            close()
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Find in this chat")
    }
}
