import SwiftData
import SwiftUI

/// The conversation. Follows new text as it arrives, unless the user has scrolled up.
struct TranscriptView: View {
    @ObservedObject var viewModel: ChatSessionViewModel
    /// The message Find is on. It's scrolled into view and marked.
    var findTarget: LLMMessage.ID?
    /// Whether the Find bar is over the top of the conversation, so the first message
    /// starts below it.
    var showsFindBar = false
    let restore: (LLMMessage) -> Void
    let openReview: (LLMMessage) -> Void
    /// Starts a new chat with the conversation up to a reply. Nil where there's no saved chat.
    var branch: ((LLMMessage.ID) -> Void)?

    /// Whether this is the window in use. The chat may be open in others too.
    @Environment(\.appearsActive) private var isWindowInUse
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var isAtBottom = true
    /// While Jump to latest scrolls down. The distance to the bottom shrinks over several
    /// frames then, and those aren't the user scrolling away.
    @State private var isJumping = false
    /// Until when the conversation keeps following its end as it grows, though the agent isn't
    /// working. Just after a chat opens or a reply ends, it's still settling: long text takes
    /// its full height and the reply's row of buttons appears. Left alone, the end of the
    /// reply was cut off.
    @State private var settlesUntil = Date.distantPast
    private static let settlingTime: TimeInterval = 1.5
    @State private var unfinishedSteps = UnfinishedSteps()
    /// How many of the latest items are shown. Older ones load with "Show earlier messages".
    @State private var shownCount = Self.pageSize

    /// The conversation is a plain stack, not a lazy one. A lazy stack guesses the height of
    /// rows it hasn't built, and with tall code blocks the guesses were off, so scrolling up and
    /// down could land on an empty stretch and the chat looked blank. Showing the latest items
    /// in pages keeps a long chat quick to open without guessing.
    private static let pageSize = 40
    /// How far the shown items grow as new ones arrive, before the oldest drop off the top.
    private static let growthLimit = 160

    /// Which chat is open and how long it is.
    private struct ShownKey: Equatable {
        let chat: PersistentIdentifier?
        let count: Int
    }

    private struct ScrollMetrics: Equatable {
        let contentHeight: CGFloat
        let viewportHeight: CGFloat
        let distanceFromBottom: CGFloat
        let contentOffsetY: CGFloat
    }

    /// How close to the bottom still counts as being there.
    private static let bottomThreshold: CGFloat = 80

    var body: some View {
        let messages = viewModel.messages
        let isGenerating = viewModel.isGenerating
        let allItems = TranscriptBuilder.items(from: messages, isGenerating: isGenerating)
        let hiddenCount = max(0, allItems.count - shownCount)
        let items = Array(allItems.suffix(shownCount))
        let lastUserMessageID = messages.last { $0.role == .user }?.id
        // Redoing a turn that edited files would apply its edits twice. Restoring its
        // checkpoint undoes them first.
        let canRedo = !isGenerating && !(lastUserMessageID.map(viewModel.hasFileEdits) ?? false)
        let regenerableID = canRedo ? regenerableMessageID(in: messages) : nil
        let pendingApprovalIDs = Set(viewModel.pendingProposals.map(\.toolCallID))
        // Shown until every step is done.
        let taskList = viewModel.todos.contains { $0.status != .completed }
            ? TaskListContent(
                todos: viewModel.todos,
                summary: viewModel.todoSummary,
                isWorking: isGenerating,
                progress: Self.stepProgress(helpers: viewModel.subAgents)
            )
            : nil
        // Helpers that haven't reported, while a `run_agents` call is running.
        let workingHelpers = viewModel.subAgents.isEmpty ? nil : viewModel.subAgents.count { $0.report == nil }
        // Waiting for an approval or an answer isn't working.
        let isWaitingForUser = !viewModel.pendingProposals.isEmpty
        let showsWorkingRow = WorkingRow.isShown(after: items, isGenerating: isGenerating, isWaitingForUser: isWaitingForUser)
        let taskPlacement = taskList == nil
            ? nil
            : TaskListPlacement.placement(in: items, isGenerating: isGenerating, isWaitingForUser: isWaitingForUser)

        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if hiddenCount > 0 {
                    showEarlierButton(count: min(hiddenCount, Self.pageSize), keeping: items.first?.id)
                }

                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    let isLast = item.id == items.last?.id

                    VStack(alignment: .leading, spacing: 0) {
                        if let taskList, taskPlacement == .before(item.id) {
                            TaskListView(content: taskList)
                                .padding(.bottom, 14)
                        }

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
                                AssistantMessageRow(
                                    live: viewModel.live,
                                    message: message,
                                    isStreaming: isGenerating && message.id == messages.last?.id,
                                    isLatest: isLast,
                                    stats: viewModel.generationStats[message.id],
                                    canRegenerate: message.id == regenerableID,
                                    regenerate: { viewModel.regenerateResponse(for: message.id) },
                                    branch: branch.map { branch in { branch(message.id) } }
                                )

                            case .activity(let group):
                                ActivityGroupView(
                                    group: group,
                                    isActive: isLast && isGenerating,
                                    pendingApprovalIDs: pendingApprovalIDs,
                                    taskList: taskPlacement == .inGroup(group.id) ? taskList : nil,
                                    workingHelpers: isLast && isGenerating ? workingHelpers : nil,
                                    openReview: openReview,
                                    undoEdit: { viewModel.undoEdit($0) }
                                )
                                .equatable()

                            case .terminal(let message):
                                if viewModel.liveCommand == nil || !isLast {
                                    TerminalResultView(message: message)
                                        // Its output is parsed in its body. Skipped while a reply streams.
                                        .equatable()
                                }

                            case .images(let message, let prompt):
                                GeneratedImagesView(message: message, prompt: prompt)
                                    .equatable()
                            }
                        }
                        .background {
                            if item.id == findTarget?.uuidString {
                                RoundedRectangle(cornerRadius: MayuMetrics.cardRadius, style: .continuous)
                                    .fill(Color.mayuFill)
                                    .padding(-10)
                            }
                        }

                        if let taskList, taskPlacement == .after(item.id) {
                            TaskListView(content: taskList)
                                .padding(.top, 14)
                        }
                    }
                    .padding(.top, index == 0 ? 0 : spacing(before: item, after: items[index - 1]))
                }

                if showsWorkingRow {
                    LiveStatusRow(title: "Working")
                        .padding(.top, 12)
                }
            }
            .scrollTargetLayout()
            .mayuColumn()
            .padding(.top, showsFindBar ? 60 : 20)
            .padding(.bottom, 28)
        }
        .environment(\.turnProgress, isGenerating ? viewModel.turnProgress : nil)
        .environment(\.unfinishedSteps, unfinishedSteps)
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
            ScrollMetrics(
                contentHeight: geometry.contentSize.height,
                viewportHeight: geometry.containerSize.height,
                // From what's visible. The content offset doesn't count the space under the
                // title bar, so working from it put the end 52 points further down than it is,
                // and the conversation never counted as at the end.
                distanceFromBottom: geometry.contentSize.height
                    + geometry.contentInsets.bottom
                    - geometry.visibleRect.maxY,
                contentOffsetY: geometry.contentOffset.y
            )
        } action: { old, new in
            handleScroll(from: old, to: new)
        }
        .onChange(of: lastUserMessageID) {
            // The user just sent something, so show it. If they sent it from another window,
            // they may be reading further up in this one, so it stays where it is.
            guard isWindowInUse || isAtBottom else {
                return
            }

            isAtBottom = true
            settlesUntil = Date().addingTimeInterval(Self.settlingTime)
            scrollToBottom()
        }
        .onChange(of: isGenerating) {
            if !isGenerating {
                settlesUntil = Date().addingTimeInterval(Self.settlingTime)
            }
        }
        .onAppear {
            // Unless a search opened it at a message.
            if findTarget == nil {
                settlesUntil = Date().addingTimeInterval(Self.settlingTime)
            }
        }
        .onChange(of: ShownKey(chat: viewModel.activeChatID, count: allItems.count)) { old, new in
            if old.chat != new.chat {
                // Another chat starts with its latest messages.
                shownCount = Self.pageSize
            } else if new.count > old.count, shownCount < Self.growthLimit {
                // New items add to what's shown instead of pushing the oldest rows out, which
                // closed whatever was open in them and moved the text for anyone reading
                // further up. Only up to a point, so a long run of agent work stays quick.
                shownCount = min(shownCount + new.count - old.count, Self.growthLimit)
            }
        }
        // Also as the conversation appears, when a search opened the chat at a message.
        .onChange(of: findTarget, initial: true) {
            guard let id = findTarget?.uuidString,
                  let index = allItems.firstIndex(where: { $0.id == id }) else {
                return
            }

            // It may be among the earlier messages that aren't shown yet.
            shownCount = max(shownCount, allItems.count - index)
            // Don't pull back to the end while it's on its way to the message.
            settlesUntil = .distantPast

            DispatchQueue.main.async {
                withAnimation(.mayuSmooth) {
                    position.scrollTo(id: id, anchor: .center)
                }
            }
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
        .animation(.mayuSmooth, value: isAtBottom)
        .animation(.mayuQuick, value: findTarget)
        .animation(.mayuSmooth, value: showsFindBar)
    }

    /// Loads the next page of older items, keeping the one that was at the top in view.
    private func showEarlierButton(count: Int, keeping firstID: String?) -> some View {
        Button {
            shownCount += Self.pageSize

            if let firstID {
                DispatchQueue.main.async {
                    position.scrollTo(id: firstID, anchor: .top)
                }
            }
        } label: {
            Label(count == 1 ? "Show 1 earlier message" : "Show \(count) earlier messages", systemImage: "arrow.up")
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 12)
                .frame(height: 28)
        }
        .buttonStyle(.mayuChip)
        .frame(maxWidth: .infinity)
        .padding(.bottom, 18)
    }

    /// To the very end, including the space under the last message. Scrolling to a marker
    /// after the last message stopped that much short.
    private func scrollToBottom() {
        position.scrollTo(edge: .bottom)
    }

    /// What the step the agent is on is waiting for: the helpers still at work.
    static func stepProgress(helpers: [SubAgentStatus]) -> String? {
        let working = helpers.count { $0.report == nil }

        switch working {
        case 0: return nil
        case 1: return "1 helper agent working"
        default: return "\(working) helper agents working"
        }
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
        Button(action: jumpToLatest) {
            Label("Jump to latest", systemImage: "arrow.down")
                .labelStyle(.iconOnly)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 32, height: 32)
                .contentShape(.circle)
        }
        .buttonStyle(MayuPressStyle())
        .mayuFloatingPanel(radius: 16)
        .help("Jump to latest")
        .padding(.bottom, 14)
        .transition(.opacity.combined(with: .scale(scale: 0.85)))
    }

    private func jumpToLatest() {
        isAtBottom = true
        isJumping = true

        withAnimation(.mayuSmooth) {
            scrollToBottom()
        } completion: {
            isJumping = false
        }

        // In case the scroll ends without saying so.
        Task {
            try? await Task.sleep(for: .seconds(1))
            isJumping = false
        }
    }

    private func handleScroll(from old: ScrollMetrics, to new: ScrollMetrics) {
        let viewportChanged = old.viewportHeight != new.viewportHeight
        let contentChanged = old.contentHeight != new.contentHeight

        // Jump to latest is on its way down.
        if isJumping {
            if new.distanceFromBottom <= 1 {
                isJumping = false
            }

            return
        }

        guard isAtBottom else {
            // Only the user's own scrolling brings them back. New text arriving below, which
            // can briefly land within the threshold, doesn't.
            if !contentChanged {
                isAtBottom = new.distanceFromBottom < Self.bottomThreshold
            }
            return
        }

        // If the size changed while the user was at the bottom, stay there. Content only
        // counts while the agent is working, or just after (see `settlesUntil`). Otherwise
        // it's the user opening something, and scrolling would move what they just opened.
        let isSettling = viewModel.isGenerating || Date() < settlesUntil

        if viewportChanged || (contentChanged && isSettling) {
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

/// A reply in the conversation. The one being written shows the text that has streamed into it
/// so far, from `LiveTurn`: only this row follows each token, not the whole chat screen.
private struct AssistantMessageRow: View {
    let live: LiveTurn
    let message: LLMMessage
    let isStreaming: Bool
    let isLatest: Bool
    let stats: GenerationStats?
    let canRegenerate: Bool
    let regenerate: () -> Void
    let branch: (() -> Void)?

    var body: some View {
        AssistantMessageView(
            // Only the reply being written reads `live`, so only it redraws as text arrives.
            message: isStreaming ? live.current(message) : message,
            isStreaming: isStreaming,
            isLatest: isLatest,
            stats: stats,
            canRegenerate: canRegenerate,
            regenerate: regenerate,
            // Not while it's being written: the branch would get half a reply.
            branch: isStreaming ? nil : branch
        )
        // Rows compare their data, so while a reply streams only its own row is redrawn.
        .equatable()
    }
}

/// The chat screen redraws for things the conversation doesn't show (typing in the message
/// box, resizing the window, the project's git status). The conversation redraws when its view
/// model changes, which it observes, so it only needs to compare that.
extension TranscriptView: Equatable {
    static func == (lhs: TranscriptView, rhs: TranscriptView) -> Bool {
        lhs.viewModel === rhs.viewModel && lhs.findTarget == rhs.findTarget && lhs.showsFindBar == rhs.showsFindBar
    }
}
