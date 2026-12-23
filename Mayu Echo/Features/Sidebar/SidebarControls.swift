import SwiftUI

/// Switches between Chat and Code. A dot means the agent in the other one is busy, or needs
/// the user.
struct SidebarModeSwitch: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let mode: SidebarMode
    @ObservedObject var chatStatus: AgentStatus
    @ObservedObject var codeStatus: AgentStatus
    let select: (SidebarMode) -> Void
    /// The selection slides between the two buttons.
    @Namespace private var selection

    var body: some View {
        HStack(spacing: 0) {
            ForEach(SidebarMode.allCases) { option in
                SidebarModeButton(
                    mode: option,
                    isSelected: option == mode,
                    selection: selection,
                    activity: option == mode ? nil : status(for: option).activity,
                    action: { select(option) }
                )
            }
        }
        .background(Color.mayuFill, in: .rect(cornerRadius: 8, style: .continuous))
        .animation(reduceMotion ? nil : .mayuBounce, value: mode)
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mode")
    }

    private func status(for mode: SidebarMode) -> AgentStatus {
        switch mode {
        case .chat: return chatStatus
        case .code: return codeStatus
        }
    }
}

private struct SidebarModeButton: View {
    let mode: SidebarMode
    let isSelected: Bool
    let selection: Namespace.ID
    let activity: AgentStatus.Activity?
    let action: () -> Void
    @State private var isHovered = false

    private var shortcut: String {
        switch mode {
        case .chat: return "⌘1"
        case .code: return "⌘2"
        }
    }

    private var activityDescription: String? {
        switch activity {
        case .working: return "The agent is working"
        case .needsApproval: return "The agent needs your approval"
        case nil: return nil
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        Button(action: action) {
            Image(systemName: mode.systemImage)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isSelected || isHovered ? Color.primary : Color.mayuSecondary)
                .frame(width: 36, height: 28)
                .background {
                    if isSelected {
                        shape
                            .fill(Color.mayuFillStrong)
                            .overlay { shape.strokeBorder(Color.mayuOutline) }
                            .matchedGeometryEffect(id: "selection", in: selection)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if let activity {
                        Circle()
                            .fill(activity == .needsApproval ? Color.mayuCaution : Color.primary)
                            .frame(width: 6, height: 6)
                            .padding(4)
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(["\(mode.title) (\(shortcut))", activityDescription].compactMap(\.self).joined(separator: "\n"))
        .accessibilityLabel(mode.title)
        .accessibilityValue(activityDescription ?? "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Back and forward through what's been open.
struct SidebarHistoryButtons: View {
    let canGoBack: Bool
    let canGoForward: Bool
    let goBack: () -> Void
    let goForward: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            IconButton("Back (⌘[)", systemImage: "chevron.left", action: goBack)
                .disabled(!canGoBack)
            IconButton("Forward (⌘])", systemImage: "chevron.right", action: goForward)
                .disabled(!canGoForward)
        }
        .fixedSize()
    }
}

/// A title that fades out at the end if it's too long.
struct FadingText: View {
    let text: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(text)
                .lineLimit(1)

            Text(text)
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .clipped()
                .mask {
                    HStack(spacing: 0) {
                        Rectangle()
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: 28)
                    }
                }
        }
    }
}
