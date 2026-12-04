import SwiftUI

/// A short label, like a status or a type.
struct Tag: View {
    let text: String
    var color: Color = .secondary

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(color)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                color == .mayuSecondary ? Color.mayuFill : color.opacity(0.12),
                in: .rect(cornerRadius: 5)
            )
            .fixedSize()
    }
}

/// How many lines were added and removed. Leaves out whichever is zero.
struct ChangeCounts: View {
    let additions: Int
    let deletions: Int

    var body: some View {
        HStack(spacing: 6) {
            if additions > 0 {
                Text("+\(additions)").foregroundStyle(Color.mayuAdded)
            }

            if deletions > 0 {
                Text("−\(deletions)").foregroundStyle(Color.mayuRemoved)
            }
        }
        .font(.system(size: 11.5, weight: .medium))
        .monospacedDigit()
        .fixedSize()
        .accessibilityElement()
        .accessibilityLabel("\(additions) added, \(deletions) removed")
    }
}

/// A keyboard shortcut, like ⌘K.
struct KeyHint: View {
    let keys: String

    init(_ keys: String) {
        self.keys = keys
    }

    var body: some View {
        Text(keys)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color.mayuTertiary)
            .padding(.horizontal, 5)
            .frame(minWidth: 18, minHeight: 18)
            .background(Color.mayuFill, in: .rect(cornerRadius: 5))
            .fixedSize()
    }
}

struct Hairline: View {
    var body: some View {
        Rectangle()
            .fill(Color.mayuHairline)
            .frame(height: 1)
            .accessibilityHidden(true)
    }
}

/// A small spinner that fits in a line of text.
struct InlineSpinner: View {
    var body: some View {
        ProgressView()
            .controlSize(.mini)
            .frame(width: 14, height: 14)
    }
}

/// An arrow that turns when the section it belongs to opens.
struct DisclosureChevron: View {
    let isExpanded: Bool

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(Color.mayuTertiary)
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            .accessibilityHidden(true)
    }
}
