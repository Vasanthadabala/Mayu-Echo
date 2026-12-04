import Combine
import SwiftData
import SwiftUI

/// Which chat the agent is busy with, for the sidebar.
///
/// It only changes when the agent starts, stops, or needs the user. The view model changes
/// many times a second while a reply streams, and would redraw the sidebar each time.
final class AgentStatus: ObservableObject {
    enum Activity: Equatable {
        case working
        /// Waiting for the user to approve something.
        case needsApproval
    }

    struct BusyChat: Equatable {
        let id: PersistentIdentifier
        let activity: Activity
    }

    @Published private(set) var busyChat: BusyChat?

    init(following viewModel: ChatSessionViewModel) {
        viewModel.$isGenerating
            .combineLatest(viewModel.$pendingProposals.map { !$0.isEmpty })
            .map { [weak viewModel] isGenerating, needsApproval -> BusyChat? in
                guard isGenerating, let id = viewModel?.activeChatID else {
                    return nil
                }

                return BusyChat(id: id, activity: needsApproval ? .needsApproval : .working)
            }
            .removeDuplicates()
            .assign(to: &$busyChat)
    }

    func activity(for item: Item) -> Activity? {
        busyChat?.id == item.persistentModelID ? busyChat?.activity : nil
    }
}

struct AgentActivityIcon: View {
    let activity: AgentStatus.Activity

    var body: some View {
        switch activity {
        case .working:
            InlineSpinner()
                .help("The agent is working")
                .accessibilityLabel("Working")
        case .needsApproval:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Color.mayuCaution)
                .help("The agent needs your approval")
                .accessibilityLabel("Needs your approval")
        }
    }
}
