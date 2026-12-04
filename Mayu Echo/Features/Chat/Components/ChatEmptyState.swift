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

/// Shown above the message box in a new chat.
struct ChatGreeting: View {
    let projectName: String?
    var placePicker: PlacePicker?
    /// False when the selected model hasn't been downloaded.
    let isModelReady: Bool
    let openModels: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            EchoMark(size: 46)

            Text(projectName.map { "What should we build in \($0)?" } ?? "What’s on your mind?")
                .font(.mayuDisplay)
                .tracking(-0.4)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if let placePicker {
                PlaceMenu(picker: placePicker)
            }

            if !isModelReady {
                HStack(spacing: 12) {
                    Text("To start chatting, download a model or connect to one.")
                        .font(.mayuLabel)
                        .foregroundStyle(Color.mayuSecondary)

                    Button("Set Up a Model", action: openModels)
                        .buttonStyle(.mayuPrimary)
                }
                .padding(.top, 2)
            }
        }
        .mayuColumn(alignment: .center)
        .padding(.bottom, 26)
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
                .buttonStyle(.mayuQuiet)
            }
        }
    }
}
