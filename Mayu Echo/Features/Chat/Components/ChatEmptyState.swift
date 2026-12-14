import SwiftData
import SwiftUI

/// Chooses where a new chat goes: a project in Code, or a folder in Chat.
struct PlacePicker {
    struct Place: Identifiable, Hashable {
        /// Nil if the chat won't be in a folder.
        let id: PersistentIdentifier?
        let title: String
    }

    /// "Project" or "Folder".
    let kind: String
    let places: [Place]
    let currentID: PersistentIdentifier?
    let select: (PersistentIdentifier?) -> Void
    var openProject: (() -> Void)?

    var currentTitle: String {
        places.first { $0.id == currentID }?.title ?? kind
    }
}

private struct PlaceMenu: View {
    let picker: PlacePicker

    var body: some View {
        Menu {
            Picker(picker.kind, selection: Binding(get: { picker.currentID }, set: picker.select)) {
                ForEach(picker.places) { place in
                    Text(place.title).tag(place.id)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()

            if let openProject = picker.openProject {
                Divider()
                Button("Open Project…", systemImage: "folder.badge.plus", action: openProject)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                Text(picker.currentTitle)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 260)
                    .fixedSize()
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.mayuSecondary)
        .fixedSize()
        .help("Choose a \(picker.kind.lowercased())")
        .accessibilityLabel("\(picker.kind): \(picker.currentTitle)")
    }
}

/// Shown in Code until there's a project. The agent needs a folder to work in.
struct OpenProjectView: View {
    let open: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            EchoMark(size: 46)

            VStack(spacing: 8) {
                Text("Open a project to start coding")
                    .font(.mayuDisplay)
                    .tracking(-0.4)

                Text("Choose a folder for the agent to work in.")
                    .font(.mayuBody)
                    .foregroundStyle(Color.mayuSecondary)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)

            Button("Open Project…", action: open)
                .buttonStyle(.mayuPrimary)
        }
        .mayuColumn(alignment: .center)
        .frame(maxHeight: .infinity)
        .mayuSplitColumn(minWidth: 400)
        .background(Color.mayuCanvas)
        .navigationTitle("Code")
    }
}

/// The greeting above the message box in a new chat.
struct ChatGreeting: View {
    let projectName: String?
    var placePicker: PlacePicker?
    /// False when the selected model hasn't been downloaded.
    let isModelReady: Bool
    let openModels: () -> Void

    /// The project is named by the picker under the title, so the title doesn't repeat it.
    private var title: String {
        projectName == nil ? Self.greeting(at: Date(), name: Self.firstName) : "What should we build?"
    }

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 14) {
                EchoMark(size: 36)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.mayuDisplay)
                    .tracking(-0.4)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            if let placePicker {
                PlaceMenu(picker: placePicker)
            }

            if !isModelReady {
                SetUpModelPill(action: openModels)
            }
        }
        .mayuColumn(alignment: .center)
        .padding(.bottom, 28)
    }

    /// The first name on the Mac's account, which never leaves it.
    private static let firstName: String? = {
        let name = NSFullUserName().split(separator: " ").first.map(String.init) ?? ""
        return name.isEmpty ? nil : name
    }()

    static func greeting(at date: Date, name: String?, calendar: Calendar = .current) -> String {
        let hour = calendar.component(.hour, from: date)
        let greeting = switch hour {
        case 5..<12: "Good morning"
        case 12..<17: "Good afternoon"
        case 17..<22: "Good evening"
        default: "Working late"
        }

        return name.map { "\(greeting), \($0)" } ?? greeting
    }
}

/// A quiet way into Models when there's nothing to chat with yet.
private struct SetUpModelPill: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text("Set up a model to start chatting")
                Image(systemName: "arrow.right")
                    .font(.system(size: 11, weight: .semibold))
                    .offset(x: isHovered ? 2 : 0)
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(isHovered ? Color.primary : Color.mayuSecondary)
            .padding(.horizontal, 15)
            .frame(height: 32)
            .background(isHovered ? Color.mayuFillStrong : Color.mayuFill, in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(MayuPressStyle())
        .onHover { isHovered = $0 }
        .animation(.mayuQuick, value: isHovered)
        .help("Download a model to run on this Mac, or connect to an API")
    }
}

/// Ways to start, shown under the message box in a new chat. Choosing one fills in the
/// message box but doesn't send it.
struct ChatSuggestions: View {
    let hasProject: Bool
    let select: (String) -> Void

    private struct Suggestion: Identifiable {
        let title: String
        let systemImage: String
        let prompt: String

        var id: String { title }
    }

    private var suggestions: [Suggestion] {
        guard hasProject else {
            return [
                Suggestion(title: "Explain something", systemImage: "lightbulb", prompt: "Explain how "),
                Suggestion(title: "Write some code", systemImage: "chevron.left.forwardslash.chevron.right", prompt: "Write a script that "),
                Suggestion(title: "Fix an error", systemImage: "ladybug", prompt: "Help me fix this error:\n"),
                Suggestion(title: "Improve writing", systemImage: "text.alignleft", prompt: "Improve this text:\n")
            ]
        }

        return [
            Suggestion(title: "Plan a change", systemImage: "list.bullet.clipboard", prompt: "/plan "),
            Suggestion(title: "Review changes", systemImage: "plus.forwardslash.minus", prompt: "/review"),
            Suggestion(title: "Explain the code", systemImage: "lightbulb", prompt: "/explain "),
            Suggestion(title: "Fix a bug", systemImage: "ladybug", prompt: "/fix ")
        ]
    }

    var body: some View {
        // In a narrow window, show fewer instead of cutting off their names.
        ViewThatFits(in: .horizontal) {
            row(suggestions)
            row(suggestions.prefix(3))
            row(suggestions.prefix(2))
        }
        .mayuColumn(alignment: .center)
        .padding(.top, 14)
    }

    private func row(_ suggestions: some RandomAccessCollection<Suggestion>) -> some View {
        HStack(spacing: 8) {
            ForEach(suggestions) { suggestion in
                Button {
                    select(suggestion.prompt)
                } label: {
                    Label(suggestion.title, systemImage: suggestion.systemImage)
                        .fixedSize()
                }
                .buttonStyle(SuggestionChipStyle())
                .help("Start with “\(suggestion.prompt.trimmingCharacters(in: .whitespacesAndNewlines))”")
            }
        }
    }
}

/// An outlined pill, for the ways to start under the message box.
private struct SuggestionChipStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Chip(configuration: configuration)
    }

    private struct Chip: View {
        let configuration: Configuration
        @State private var isHovered = false

        var body: some View {
            let isHighlighted = isHovered || configuration.isPressed

            configuration.label
                .font(.system(size: 12.5, weight: .medium))
                .labelStyle(ChipLabelStyle())
                .foregroundStyle(isHighlighted ? Color.primary : Color.mayuSecondary)
                .padding(.horizontal, 13)
                .frame(height: 32)
                .background(isHighlighted ? Color.mayuFill : .clear, in: .capsule)
                .overlay { Capsule().strokeBorder(Color.mayuOutline) }
                .mayuPressFeedback(configuration.isPressed)
                .contentShape(.capsule)
                .onHover { isHovered = $0 }
                .animation(.mayuQuick, value: isHighlighted)
        }
    }

    private struct ChipLabelStyle: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 7) {
                configuration.icon
                    .font(.system(size: 12))
                configuration.title
            }
        }
    }
}
