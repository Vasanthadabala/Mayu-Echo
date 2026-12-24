import SwiftUI

/// What was decided on the last card that was waiting, in a word or two.
struct ApprovalOutcome: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let isApproved: Bool

    init(text: String, isApproved: Bool) {
        self.text = text
        self.isApproved = isApproved
    }

    /// - Parameter batch: What was decided together. Not empty.
    init(of batch: [PendingToolProposal], approved: Bool) {
        isApproved = approved

        guard batch.count == 1, let proposal = batch.first else {
            text = "\(batch.count) changes \(approved ? "accepted" : "rejected")"
            return
        }

        switch proposal {
        case .edit, .move:
            text = approved ? "Accepted" : "Rejected"
        case .command, .external:
            text = approved ? "Allowed" : "Rejected"
        case .question:
            text = approved ? "Answered" : "Skipped"
        }
    }
}

/// Everything above the message box that's about a change or a question: the edit being
/// written, the cards waiting for a decision, and, for a moment, what was decided.
///
/// The conversation slides to make room as these come and go, instead of jumping. A card rises
/// from behind the message box as the room opens, so it never covers the text it pushes up.
struct ApprovalDock: View {
    @ObservedObject var viewModel: ChatSessionViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let projectPath: String?
    let maxHeight: CGFloat
    /// The cards as they're laid out now, with the space under them.
    @State private var cardsSize = CGSize.zero
    @State private var openedAt = Date()

    /// Between a card and the message box.
    static let spacing: CGFloat = 10
    /// Just after a chat opens, its cards are still taking their size. They were there already,
    /// so nothing should move.
    private static let settlingTime: TimeInterval = 0.5

    var body: some View {
        let isWaiting = !viewModel.pendingProposals.isEmpty
        let outcome = viewModel.approvalOutcome
        let moves = !reduceMotion && Date().timeIntervalSince(openedAt) > Self.settlingTime
        let outcomeHeight = outcome == nil ? 0 : ApprovalOutcomeCard.height + Self.spacing
        let height = max(cardsSize.height, outcomeHeight)

        ZStack(alignment: .bottom) {
            if let outcome {
                ApprovalOutcomeCard(outcome: outcome, startSize: cardsSize)
                    .id(outcome.id)
                    // It starts out as the card that was just decided.
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }

            VStack(spacing: 0) {
                LiveEditSlot(live: viewModel.live)

                if isWaiting {
                    ApprovalList(viewModel: viewModel, projectPath: projectPath, maxHeight: maxHeight)
                        .padding(.bottom, Self.spacing)
                        .transition(.asymmetric(insertion: .identity, removal: .opacity))
                }
            }
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGSize.self, of: \.size) { cardsSize = $0 }
        }
        // The cards have their full size from the start, whatever room there is so far.
        .fixedSize(horizontal: false, vertical: true)
        .animation(moves ? .mayuQuick : nil, value: isWaiting)
        .animation(moves ? .mayuSmooth : nil, value: outcome?.id)
        // Animates only the height, not the cards.
        .animation(moves ? .mayuPanel : nil) { $0.modifier(GlidingHeight(height: height, target: height)) }
    }
}

/// A height the layout follows on its way to a new value. With only `frame(height:)`, what's
/// around it jumps to its new place right away.
private struct GlidingHeight: ViewModifier, Animatable {
    var height: CGFloat
    /// The height it's going to.
    let target: CGFloat

    var animatableData: CGFloat {
        get { height }
        set { height = newValue }
    }

    func body(content: Content) -> some View {
        content
            .environment(\.dockHeight, height)
            // While it grows, the cards keep their top on its top edge and the rest is still
            // behind the message box. While it shrinks they stay at the bottom, so the one
            // that's next to be answered stays under the pointer.
            .frame(height: max(height, 0), alignment: height < target ? .top : .bottom)
            .clipShape(AboveMessageBox())
    }
}

/// The space above the message box, and a little behind it, up to where its corners are round.
private struct AboveMessageBox: Shape {
    func path(in rect: CGRect) -> Path {
        Path(CGRect(
            x: rect.minX,
            y: rect.minY,
            width: rect.width,
            height: rect.height + MayuMetrics.panelRadius
        ))
    }
}

private extension EnvironmentValues {
    /// How tall the dock is at this moment, on its way to a new height.
    @Entry var dockHeight: CGFloat = 0
}

/// The edit the model is writing, if any. Its own view, so the content arriving redraws only
/// this card, not the chat screen.
private struct LiveEditSlot: View {
    let live: LiveTurn

    var body: some View {
        if let preview = live.editPreview {
            LiveEditCard(preview: preview)
                .padding(.bottom, ApprovalDock.spacing)
        }
    }
}

/// The card that was just decided, shrinking into a small label that says what was chosen.
///
/// Its size comes from the dock's height, so its top edge and the conversation above it move
/// together.
private struct ApprovalOutcomeCard: View {
    @Environment(\.dockHeight) private var dockHeight
    let outcome: ApprovalOutcome
    @State private var startSize: CGSize
    /// Once it's small it stays small, even if the dock grows for the next card.
    @State private var hasShrunk = false

    static let height: CGFloat = 30

    /// - Parameter startSize: The size of the cards it takes over from, with the space under them.
    init(outcome: ApprovalOutcome, startSize: CGSize) {
        self.outcome = outcome
        _startSize = State(initialValue: CGSize(
            width: startSize.width,
            height: startSize.height - ApprovalDock.spacing
        ))
    }

    /// How far it still has to shrink: 1 is the card it takes over from, 0 is the label.
    private var remaining: CGFloat {
        let distance = startSize.height - Self.height

        guard !hasShrunk, distance > 0 else {
            return 0
        }

        return min(max((dockHeight - ApprovalDock.spacing - Self.height) / distance, 0), 1)
    }

    var body: some View {
        let remaining = remaining
        let labelRadius = Self.height / 2
        let shape = RoundedRectangle(
            cornerRadius: labelRadius + (MayuMetrics.cardRadius - labelRadius) * remaining,
            style: .continuous
        )

        HStack(spacing: 6) {
            DrawnMark(
                outcome.isApproved ? "checkmark.circle" : "xmark.circle",
                circle: "circle",
                draws: true,
                delay: 0.2
            )
            .accessibilityHidden(true)

            Text(outcome.text)
        }
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(Color.mayuSecondary)
        .fixedSize()
        .padding(.horizontal, 12)
        .opacity(1 - remaining)
        // Never narrower than its text.
        .frame(minWidth: startSize.width * remaining)
        .frame(height: Self.height + (startSize.height - Self.height) * remaining)
        .background(Color.mayuRaised, in: shape)
        .overlay { shape.strokeBorder(Color.mayuOutline) }
        .padding(.bottom, ApprovalDock.spacing)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .onChange(of: remaining == 0, initial: true) { _, isSmall in
            if isSmall {
                hasShrunk = true
            }
        }
    }
}
