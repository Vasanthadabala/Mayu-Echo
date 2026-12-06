import Combine
import SwiftData
import SwiftUI

/// Which chats agents are busy with, for the sidebar.
///
/// It only changes when an agent starts, stops, or needs the user. A view model changes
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

    @Published private(set) var busyChats: [PersistentIdentifier: Activity] = [:]

    /// What each followed session is busy with.
    private var sessions: [ObjectIdentifier: BusyChat] = [:]
    private var subscriptions: [ObjectIdentifier: AnyCancellable] = [:]

    init() {}

    convenience init(following viewModel: ChatSessionViewModel) {
        self.init()
        follow(viewModel)
    }

    func follow(_ viewModel: ChatSessionViewModel) {
        let key = ObjectIdentifier(viewModel)

        subscriptions[key] = viewModel.$isGenerating
            .combineLatest(viewModel.$pendingProposals.map { !$0.isEmpty })
            .map { [weak viewModel] isGenerating, needsApproval -> BusyChat? in
                guard isGenerating, let id = viewModel?.activeChatID else {
                    return nil
                }

                return BusyChat(id: id, activity: needsApproval ? .needsApproval : .working)
            }
            .removeDuplicates()
            .sink { [weak self] busyChat in
                self?.update(key, to: busyChat)
            }
    }

    func stopFollowing(_ viewModel: ChatSessionViewModel) {
        let key = ObjectIdentifier(viewModel)
        subscriptions[key] = nil
        update(key, to: nil)
    }

    func activity(for item: Item) -> Activity? {
        busyChats[item.persistentModelID]
    }

    /// The most pressing thing any chat is doing: needing approval comes before working.
    var activity: Activity? {
        if busyChats.values.contains(.needsApproval) {
            return .needsApproval
        }

        return busyChats.isEmpty ? nil : .working
    }

    private func update(_ key: ObjectIdentifier, to busyChat: BusyChat?) {
        sessions[key] = busyChat

        var chats: [PersistentIdentifier: Activity] = [:]

        for busy in sessions.values where chats[busy.id] != .needsApproval {
            chats[busy.id] = busy.activity
        }

        // Only a real change, so following an idle session never redraws anything.
        if chats != busyChats {
            busyChats = chats
        }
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
