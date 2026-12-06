import SwiftUI

/// The conversation. Follows new text as it arrives, unless the user has scrolled up.
struct TranscriptView: View {
    @ObservedObject var viewModel: ChatSessionViewModel
    let restore: (LLMMessage) -> Void
    let openReview: (LLMMessage) -> Void

    @State private var position = ScrollPosition(edge: .bottom)
    @State private var isAtBottom = true

    private struct ScrollMetrics: Equatable {
        let contentHeight: CGFloat
        let viewportHeight: CGFloat
        let distanceFromBottom: CGFloat
        let contentOffsetY: CGFloat
    }

    /// How close to the bottom still counts as being there.
    private static let bottomThreshold: CGFloat = 80
    /// A marker after the last message. Scrolling to it, rather than to the bottom edge,
    /// makes the lazy stack build the rows that are really there. Its guess at the height of
    /// rows it hasn't built yet could otherwise land on an empty stretch, and the chat looked
    /// blank until the user scrolled.
    private static let bottomID = "transcript-bottom"

    var body: some View {
        let messages = viewModel.messages
        let isGenerating = viewModel.isGenerating
        let items = TranscriptBuilder.items(from: messages, isGenerating: isGenerating)
        let lastUserMessageID = messages.last { $0.role == .user }?.id
        // Redoing a turn that edited files would apply its edits twice. Restoring its
        // checkpoint undoes them first.
        let canRedo = !isGenerating && !(lastUserMessageID.map(viewModel.hasFileEdits) ?? false)
        let regenerableID = canRedo ? regenerableMessageID(in: messages) : nil
        let pendingApprovalIDs = Set(viewModel.pendingProposals.map(\.toolCallID))

        ScrollView {
            // Lazy, so opening a long chat only builds (parses, highlights) what's on screen.
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    let isLast = item.id == items.last?.id

                    Group {
                        switch item {
                        case .message(let message) where message.role == .user:
                            UserMessageView(
                                message: message,
                                isLatest: message.id == lastUserMessageID && !isGenerating,
                                canEdit: canRedo && message.id == lastUserMessageID,
                                canRestore: !isGenerating,
                                saveEdit: { viewModel.updateUserMessageAndRegenerate(id: message.id, content: $0) },
                                restore: { restore(message) }
                            )
                            // Rows compare their data, so while a reply streams only its own row
                            // is redrawn, not every message in the chat.
                            .equatable()

                        case .message(let message) where ConversationHistory.isSummary(message):
                            ConversationSummaryRow(text: message.content)

                        case .message(let message):
                            AssistantMessageView(
                                message: message,
                                isStreaming: isGenerating && message.id == messages.last?.id,
                                isLatest: isLast,
                                stats: viewModel.generationStats[message.id],
                                canRegenerate: message.id == regenerableID,
                                regenerate: { viewModel.regenerateResponse(for: message.id) }
                            )
                            .equatable()

                        case .activity(let group):
                            ActivityGroupView(
                                group: group,
                                isActive: isLast && isGenerating,
                                pendingApprovalIDs: pendingApprovalIDs,
                                openReview: openReview,
                                undoEdit: { viewModel.undoEdit($0) }
                            )
                            .equatable()

                        case .terminal(let message):
                            if viewModel.liveCommand == nil || !isLast {
                                TerminalResultView(message: message)
                            }

                        case .images(let message):
                            GeneratedImagesView(message: message)
                                .equatable()
                        }
                    }
                    .padding(.top, index == 0 ? 0 : spacing(before: item, after: items[index - 1]))
                }

                Color.clear
                    .frame(height: 1)
                    .id(Self.bottomID)
            }
            .scrollTargetLayout()
            .mayuColumn()
            .padding(.top, 20)
            .padding(.bottom, 28)
        }
        .environment(\.turnProgress, isGenerating ? viewModel.turnProgress : nil)
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
            ScrollMetrics(
                contentHeight: geometry.contentSize.height,
                viewportHeight: geometry.containerSize.height,
                distanceFromBottom: geometry.contentSize.height
                    + geometry.contentInsets.bottom
                    - geometry.containerSize.height
                    - geometry.contentOffset.y,
                contentOffsetY: geometry.contentOffset.y
            )
        } action: { old, new in
            handleScroll(from: old, to: new)
        }
        .onChange(of: lastUserMessageID) {
            // The user just sent something, so show it.
            isAtBottom = true
            scrollToBottom()
        }
        .overlay(alignment: .bottom) {
            // Fades text out, so it isn't cut off sharply above the message box.
            LinearGradient(
                colors: [.mayuCanvas.opacity(0), .mayuCanvas],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 24)
            .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            if !isAtBottom {
                jumpButton
            }
        }
        .animation(.easeOut(duration: 0.15), value: isAtBottom)
    }

    private func scrollToBottom() {
        position.scrollTo(id: Self.bottomID, anchor: .bottom)
    }

    /// Messages that end with a row of buttons already have space below them, even when the
    /// buttons are hidden.
    private func spacing(before item: TranscriptItem, after previous: TranscriptItem) -> CGFloat {
        if case .message(let message) = item, message.role == .user {
            return 16
        }

        if case .message(let message) = previous, message.role == .user {
            return 2
        }

        return 14
    }

    private var jumpButton: some View {
        Button {
            isAtBottom = true

            withAnimation(.easeOut(duration: 0.2)) {
                scrollToBottom()
            }
        } label: {
            Label("Jump to latest", systemImage: "arrow.down")
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 12)
                .frame(height: 30)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .mayuFloatingPanel(radius: 15)
        .padding(.bottom, 14)
        .transition(.opacity)
    }

    private func handleScroll(from old: ScrollMetrics, to new: ScrollMetrics) {
        let viewportChanged = old.viewportHeight != new.viewportHeight
        let contentChanged = old.contentHeight != new.contentHeight

        guard isAtBottom else {
            // Only the user's own scrolling brings them back. New text arriving below, which
            // can briefly land within the threshold, doesn't.
            if !contentChanged {
                isAtBottom = new.distanceFromBottom < Self.bottomThreshold
            }
            return
        }

        // If the size changed while the user was at the bottom, stay there. Content only
        // counts while the agent is working. Otherwise it's the user opening something, and
        // scrolling would move what they just opened.
        if viewportChanged || (contentChanged && viewModel.isGenerating) {
            scrollToBottom()
        } else if !contentChanged, new.contentOffsetY < old.contentOffsetY - 1, new.distanceFromBottom > 1 {
            // The user scrolled up, even a little, with more below. Following would pull them
            // straight back. (Only the scroll position counts: insets changing also move the
            // distance, and a short chat has nothing below to scroll to.)
            isAtBottom = false
        } else {
            isAtBottom = new.distanceFromBottom < Self.bottomThreshold
        }
    }

    /// The newest reply, if it answers the newest message. When that message failed, the last
    /// reply belongs to an earlier turn. Regenerating it would delete the newer message, and
    /// repeat any edits the earlier turn made.
    private func regenerableMessageID(in messages: [LLMMessage]) -> LLMMessage.ID? {
        messages
            .reversed()
            .prefix { $0.role != .user }
            .first { $0.role == .assistant && !$0.content.isEmpty }?
            .id
    }
}

/// The chat screen redraws for things the conversation doesn't show (typing in the message
/// box, resizing the window, the project's git status). The conversation redraws when its view
/// model changes, which it observes, so it only needs to compare that.
extension TranscriptView: Equatable {
    static func == (lhs: TranscriptView, rhs: TranscriptView) -> Bool {
        lhs.viewModel === rhs.viewModel
    }
}
