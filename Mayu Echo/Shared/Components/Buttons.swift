import SwiftUI

/// The app's text button.
struct MayuButtonStyle: ButtonStyle {
    enum Kind {
        /// The main action. Use at most one in each group.
        case primary
        case secondary
        /// No background until the pointer is over it.
        case quiet
        case destructive
    }

    var kind: Kind = .secondary

    func makeBody(configuration: Configuration) -> some View {
        StyledLabel(configuration: configuration, kind: kind)
    }

    private struct StyledLabel: View {
        @Environment(\.isEnabled) private var isEnabled
        let configuration: Configuration
        let kind: Kind
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(foreground)
                .padding(.horizontal, 11)
                .frame(minHeight: 28)
                .background {
                    RoundedRectangle(cornerRadius: MayuMetrics.smallRadius, style: .continuous)
                        .fill(background)
                }
                .opacity(opacity)
                .mayuPressFeedback(isEnabled && configuration.isPressed)
                .contentShape(.rect(cornerRadius: MayuMetrics.smallRadius))
                .onHover { isHovered = $0 }
                .animation(.mayuQuick, value: isHovered)
        }

        private var isHighlighted: Bool {
            isEnabled && (isHovered || configuration.isPressed)
        }

        /// A faded main button is a solid gray block that's hard to read, so when it's
        /// disabled it looks like a quiet button instead.
        private var isDisabledPrimary: Bool {
            !isEnabled && kind == .primary
        }

        private var opacity: Double {
            guard isEnabled else {
                return isDisabledPrimary ? 1 : 0.4
            }

            // The other kinds show this with their background.
            return kind == .primary ? (configuration.isPressed ? 0.75 : (isHovered ? 0.88 : 1)) : 1
        }

        private var foreground: Color {
            switch kind {
            case .primary: return isDisabledPrimary ? .mayuTertiary : .mayuOnInk
            case .secondary: return .primary
            case .quiet: return isHighlighted ? Color.primary : .mayuSecondary
            case .destructive: return .mayuRemoved
            }
        }

        private var background: Color {
            switch kind {
            case .primary: return isDisabledPrimary ? .mayuFill : .mayuInk
            case .secondary: return isHighlighted ? .mayuFillStrong : .mayuFill
            case .quiet: return isHighlighted ? .mayuFill : .clear
            case .destructive: return .mayuRemoved.opacity(isHighlighted ? 0.18 : 0.10)
            }
        }
    }
}

/// A quiet capsule in the flow of content, like "Show earlier messages". The label sets its
/// own font and size.
struct MayuChipStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Chip(configuration: configuration)
    }

    private struct Chip: View {
        let configuration: Configuration
        @State private var isHovered = false

        var body: some View {
            let isHighlighted = isHovered || configuration.isPressed

            configuration.label
                .foregroundStyle(isHighlighted ? Color.primary : Color.mayuSecondary)
                .background(isHighlighted ? Color.mayuFillStrong : Color.mayuFill, in: .capsule)
                .contentShape(.capsule)
                .mayuPressFeedback(configuration.isPressed)
                .onHover { isHovered = $0 }
                .animation(.mayuQuick, value: isHovered)
        }
    }
}

extension ButtonStyle where Self == MayuChipStyle {
    static var mayuChip: MayuChipStyle { MayuChipStyle() }
}

/// Words that act as a button, like "Show more" or a heading that opens. It has no background,
/// and only its text gets stronger under the pointer. The label sets its own font.
struct MayuTextButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        StyledText(configuration: configuration)
    }

    private struct StyledText: View {
        @Environment(\.isEnabled) private var isEnabled
        let configuration: Configuration
        @State private var isHovered = false

        var body: some View {
            let isHighlighted = isEnabled && (isHovered || configuration.isPressed)

            configuration.label
                .foregroundStyle(isHighlighted ? Color.primary : Color.mayuSecondary)
                .opacity(isEnabled ? 1 : 0.4)
                .contentShape(.rect)
                .onHover { isHovered = $0 }
                .animation(.mayuQuick, value: isHovered)
        }
    }
}

extension ButtonStyle where Self == MayuTextButtonStyle {
    static var mayuText: MayuTextButtonStyle { MayuTextButtonStyle() }
}

extension ButtonStyle where Self == MayuButtonStyle {
    static var mayuPrimary: MayuButtonStyle { MayuButtonStyle(kind: .primary) }
    static var mayuSecondary: MayuButtonStyle { MayuButtonStyle(kind: .secondary) }
    static var mayuQuiet: MayuButtonStyle { MayuButtonStyle(kind: .quiet) }
    /// For an action that deletes something.
    static var mayuDestructive: MayuButtonStyle { MayuButtonStyle(kind: .destructive) }
}

/// For a button that draws itself, like the send button. It only shrinks a little while
/// pressed.
struct MayuPressStyle: ButtonStyle {
    var scale: CGFloat = 0.94

    func makeBody(configuration: Configuration) -> some View {
        PressedLabel(configuration: configuration, scale: scale)
    }

    private struct PressedLabel: View {
        @Environment(\.isEnabled) private var isEnabled
        let configuration: Configuration
        let scale: CGFloat

        var body: some View {
            configuration.label
                .opacity(isEnabled ? 1 : 0.5)
                .mayuPressFeedback(isEnabled && configuration.isPressed, scale: scale)
        }
    }
}

/// A button that's only an icon. The title is required, because it's the tooltip and what
/// VoiceOver reads.
struct IconButton: View {
    let title: String
    let systemImage: String
    var size: CGFloat = 26
    var isActive = false
    let action: () -> Void

    init(
        _ title: String,
        systemImage: String,
        size: CGFloat = 26,
        isActive: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.size = size
        self.isActive = isActive
        self.action = action
    }

    var body: some View {
        Button(title, systemImage: systemImage, action: action)
            .buttonStyle(IconButtonStyle(size: size, isActive: isActive))
            .help(title)
    }
}

/// Also used for menus that open from an icon.
struct IconButtonStyle: ButtonStyle {
    var size: CGFloat = 26
    var isActive = false

    func makeBody(configuration: Configuration) -> some View {
        StyledIcon(configuration: configuration, size: size, isActive: isActive)
    }

    private struct StyledIcon: View {
        @Environment(\.isEnabled) private var isEnabled
        let configuration: Configuration
        let size: CGFloat
        let isActive: Bool
        @State private var isHovered = false

        var body: some View {
            let isHighlighted = isEnabled && (isHovered || configuration.isPressed)

            configuration.label
                .labelStyle(.iconOnly)
                .font(.system(size: size * 0.48, weight: .medium))
                .foregroundStyle(isActive || isHighlighted ? Color.primary : Color.mayuSecondary)
                .frame(width: size, height: size)
                .background {
                    RoundedRectangle(cornerRadius: MayuMetrics.smallRadius, style: .continuous)
                        .fill(isActive ? Color.mayuFillStrong : (isHighlighted ? Color.mayuFill : .clear))
                }
                .opacity(isEnabled ? 1 : 0.4)
                .mayuPressFeedback(isEnabled && configuration.isPressed, scale: 0.92)
                .contentShape(.rect)
                .onHover { isHovered = $0 }
                .animation(.mayuQuick, value: isHovered)
        }
    }
}

/// Copies text, then shows a check mark for a moment.
struct CopyButton: View {
    var title = "Copy"
    var size: CGFloat = 26
    let text: () -> String
    @State private var copyCount = 0
    @State private var isCopied = false

    var body: some View {
        IconButton(
            isCopied ? "Copied" : title,
            systemImage: isCopied ? "checkmark" : "square.on.square",
            size: size
        ) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text(), forType: .string)
            copyCount += 1
        }
        .contentTransition(.symbolEffect(.replace))
        .task(id: copyCount) {
            // Copying again restarts the delay.
            guard copyCount > 0 else {
                return
            }

            isCopied = true
            try? await Task.sleep(for: .seconds(1.4))

            if !Task.isCancelled {
                isCopied = false
            }
        }
    }
}
