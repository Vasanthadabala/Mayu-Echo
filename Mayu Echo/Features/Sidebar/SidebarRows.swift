import CoreTransferable
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Icons, headings, and chats all start at the same edge.
nonisolated enum SidebarMetrics {
    /// Between the edge of the sidebar and its rows.
    static let edgePadding: CGFloat = 8
    static let rowHeight: CGFloat = 34
    /// Inside each row.
    static let rowPadding: CGFloat = 10
    static let rowRadius: CGFloat = 8
    static let rowSpacing: CGFloat = 1
    static let iconWidth: CGFloat = 18
    static let iconSpacing: CGFloat = 10
    /// Lines up the chats in a folder with its name.
    static let folderIndent = iconWidth + iconSpacing
    static let headingHeight: CGFloat = 28
    /// Above each heading, to separate it from the rows before it.
    static let headingSpacing: CGFloat = 14
    /// The buttons at the end of a row.
    static let buttonSize: CGFloat = 24
    static let buttonPadding: CGFloat = 5
}

// MARK: - Shared

/// The shape of a row, and how it looks when it's open or the pointer is over it.
private struct SidebarRowFrame: ViewModifier {
    var isSelected = false
    var isHighlighted = false
    var indent: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .font(.mayuBody)
            .lineLimit(1)
            .padding(.leading, indent)
            .padding(.horizontal, SidebarMetrics.rowPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: SidebarMetrics.rowHeight)
            .background(
                isSelected ? Color.mayuFillStrong : (isHighlighted ? Color.mayuFill : .clear),
                in: .rect(cornerRadius: SidebarMetrics.rowRadius, style: .continuous)
            )
            // The pointer's highlight is instant. Only the selection fades across.
            .animation(.mayuQuick, value: isSelected)
            .contentShape(.rect)
    }
}

/// - Parameter isHovered: Comes from the row, because the pointer is still over the row when
///   it's over one of the buttons on top.
private struct SidebarRowStyle: ButtonStyle {
    var isSelected = false
    let isHovered: Bool
    var indent: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(SidebarRowFrame(
                isSelected: isSelected,
                isHighlighted: isHovered || configuration.isPressed,
                indent: indent
            ))
    }
}

private struct SidebarIcon: View {
    let systemImage: String

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 14))
            .frame(width: SidebarMetrics.iconWidth)
            .accessibilityHidden(true)
    }
}

/// An icon and a title. The shortcut only shows when the pointer is over the row.
private struct SidebarRowLabel: View {
    let title: String
    let systemImage: String
    var keys: String?
    let isHovered: Bool

    var body: some View {
        HStack(spacing: SidebarMetrics.iconSpacing) {
            SidebarIcon(systemImage: systemImage)
            Text(title)
            Spacer(minLength: 0)

            if let keys {
                Text(keys)
                    .font(.mayuCaption)
                    .foregroundStyle(Color.mayuTertiary)
                    .fixedSize()
                    .opacity(isHovered ? 1 : 0)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// The "…" at the end of a row. It has the same actions as right-clicking the row.
private struct SidebarRowMenu<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        Menu {
            content
        } label: {
            Label("More for \(title)", systemImage: "ellipsis")
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(IconButtonStyle(size: SidebarMetrics.buttonSize))
        .fixedSize()
        .help("More")
    }
}

/// Replaces a row while it's being renamed.
private struct SidebarRenameField: View {
    let title: String
    let commit: (String) -> Void
    let cancel: () -> Void
    @State private var draft = ""
    @State private var isFinished = false
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField("Name", text: $draft)
            .textFieldStyle(.plain)
            .focused($isFocused)
            .onSubmit(finish)
            .onExitCommand {
                isFinished = true
                cancel()
            }
            .onAppear {
                draft = title
                isFocused = true
            }
            .onChange(of: isFocused) {
                // Clicking somewhere else keeps the new name, as in Finder.
                if !isFocused {
                    finish()
                }
            }
    }

    private func finish() {
        // Pressing Return or Escape also removes focus, so this can be called twice.
        guard !isFinished else {
            return
        }

        isFinished = true
        commit(draft)
    }
}

// MARK: - Actions

struct SidebarActionRow: View {
    let title: String
    let systemImage: String
    var keys: String?
    var help: String?
    var isSelected = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            SidebarRowLabel(title: title, systemImage: systemImage, keys: keys, isHovered: isHovered)
        }
        .buttonStyle(SidebarRowStyle(isSelected: isSelected, isHovered: isHovered))
        .onHover { isHovered = $0 }
        .help(help ?? title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Opens Settings over the window.
struct SidebarSettingsRow: View {
    @Environment(\.showSettings) private var showSettings
    @State private var isHovered = false

    var body: some View {
        Button {
            showSettings()
        } label: {
            SidebarRowLabel(title: "Settings", systemImage: "gearshape", keys: "⌘,", isHovered: isHovered)
        }
        .buttonStyle(SidebarRowStyle(isHovered: isHovered))
        .onHover { isHovered = $0 }
    }
}

// MARK: - Headings and notes

/// The name of a section or project, with an arrow that shows whether it's open.
private struct SidebarHeadingLabel: View {
    let title: String
    let isExpanded: Bool
    let isHovered: Bool

    var body: some View {
        HStack(spacing: 7) {
            FadingText(text: title)
                .foregroundStyle(isHovered ? Color.primary : Color.mayuTertiary)
            DisclosureChevron(isExpanded: isExpanded)
            Spacer(minLength: 0)
        }
        .font(.system(size: 12.5, weight: .medium))
    }
}

private struct SidebarHeadingStyle: ButtonStyle {
    /// Room for the buttons at the end, so they never cover the name.
    var trailingSpace: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
            .padding(.leading, SidebarMetrics.rowPadding)
            .padding(.trailing, SidebarMetrics.rowPadding + trailingSpace)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: SidebarMetrics.headingHeight)
            .contentShape(.rect)
    }
}

struct SidebarSectionRow: View {
    let title: String
    let isExpanded: Bool
    /// What the agent is doing, if the chat it's doing it in is hidden.
    let activity: AgentStatus.Activity?
    let toggle: () -> Void
    /// Adds something to the section.
    var addTitle: String?
    var add: () -> Void = {}
    /// Moves a chat here when it's dropped. Nil if chats can't be moved here.
    var move: ((DraggedChat) -> Void)?
    @State private var isHovered = false

    private var showsAdd: Bool {
        isHovered && addTitle != nil
    }

    var body: some View {
        Button(action: toggle) {
            SidebarHeadingLabel(title: title, isExpanded: isExpanded, isHovered: isHovered)
        }
        .buttonStyle(SidebarHeadingStyle(
            trailingSpace: showsAdd || activity != nil ? SidebarMetrics.buttonSize : 0
        ))
        .accessibilityAddTraits(.isHeader)
        .accessibilityValue(isExpanded ? "Open" : "Closed")
        .overlay(alignment: .trailing) {
            if let addTitle {
                IconButton(addTitle, systemImage: "plus", size: SidebarMetrics.buttonSize, action: add)
                    .padding(.trailing, SidebarMetrics.buttonPadding)
                    .opacity(isHovered ? 1 : 0)
            }
        }
        .overlay(alignment: .trailing) {
            if let activity, !showsAdd {
                AgentActivityIcon(activity: activity)
                    .padding(.trailing, SidebarMetrics.rowPadding)
            }
        }
        .onHover { isHovered = $0 }
        .sidebarDropTarget(move)
        .padding(.top, SidebarMetrics.headingSpacing)
    }
}

struct SidebarNote: View {
    let text: String
    var isInFolder = false

    var body: some View {
        Text(text)
            .foregroundStyle(Color.mayuTertiary)
            .modifier(SidebarRowFrame(indent: isInFolder ? SidebarMetrics.folderIndent : 0))
    }
}

/// Shows the rest of a long list of chats, or hides them again.
struct SidebarShowMoreRow: View {
    let hiddenCount: Int
    let isInFolder: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(hiddenCount > 0 ? "Show \(hiddenCount) more" : "Show less")
                .foregroundStyle(isHovered ? Color.primary : Color.mayuTertiary)
        }
        .buttonStyle(SidebarRowStyle(
            isHovered: isHovered,
            indent: isInFolder ? SidebarMetrics.folderIndent : 0
        ))
        .onHover { isHovered = $0 }
    }
}

// MARK: - Dragging

/// A chat being dragged to a folder. It can't leave the app, and isn't text, so dropping it
/// on the message box doesn't add anything to the message.
struct DraggedChat: Codable, Transferable {
    let id: PersistentIdentifier

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .json)
            .visibility(.ownProcess)
    }
}

extension View {
    /// Lets the user drag a chat onto this. Outlined while a chat is over it.
    func sidebarDropTarget(_ move: ((DraggedChat) -> Void)?) -> some View {
        modifier(SidebarDropTarget(move: move))
    }
}

private struct SidebarDropTarget: ViewModifier {
    /// Nil if chats can't be moved here.
    let move: ((DraggedChat) -> Void)?
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        if let move {
            content
                .overlay {
                    RoundedRectangle(cornerRadius: SidebarMetrics.rowRadius, style: .continuous)
                        .strokeBorder(Color.mayuInk, lineWidth: 1.5)
                        .opacity(isTargeted ? 1 : 0)
                        .allowsHitTesting(false)
                }
                .dropDestination(for: DraggedChat.self) { chats, _ in
                    chats.forEach(move)
                    return !chats.isEmpty
                } isTargeted: {
                    isTargeted = $0
                }
        } else {
            content
        }
    }
}

// MARK: - Chats and projects

struct SidebarChatRow: View {
    let chat: Item
    let style: SidebarChatStyle
    /// The project or folder it's in, for pinned chats, which aren't listed there.
    var placeName: String?
    /// Nil if it can't be in a folder.
    let folderMenu: SidebarFolderMenu?
    let isSelected: Bool
    let activity: AgentStatus.Activity?
    @Binding var renamingID: PersistentIdentifier?
    let open: () -> Void
    let togglePin: () -> Void
    let rename: (String) -> Void
    let delete: () -> Void
    @State private var isHovered = false

    /// What the agent is doing matters more, unless the pointer is over the row.
    private var showsMenu: Bool {
        isHovered || (isSelected && activity == nil)
    }

    var body: some View {
        if renamingID == chat.persistentModelID {
            // The icon stays, so the name doesn't jump sideways when renaming starts.
            HStack(spacing: SidebarMetrics.iconSpacing) {
                if style == .icon {
                    SidebarIcon(systemImage: "bubble")
                }

                SidebarRenameField(
                    title: chat.title,
                    commit: {
                        renamingID = nil
                        rename($0)
                    },
                    cancel: { renamingID = nil }
                )
            }
            .modifier(SidebarRowFrame(isSelected: true, indent: indent))
        } else {
            row
        }
    }

    private var indent: CGFloat {
        style == .inFolder ? SidebarMetrics.folderIndent : 0
    }

    private var row: some View {
        Button(action: open) {
            HStack(spacing: 6) {
                HStack(spacing: SidebarMetrics.iconSpacing) {
                    if style == .icon {
                        SidebarIcon(systemImage: "bubble")
                    }

                    FadingText(text: chat.title)
                }

                Spacer(minLength: 0)

                if showsMenu {
                    // The menu goes on top of this.
                    Color.clear
                        .frame(width: SidebarMetrics.buttonSize - SidebarMetrics.buttonPadding, height: 1)
                } else if let activity {
                    AgentActivityIcon(activity: activity)
                }
            }
        }
        .buttonStyle(SidebarRowStyle(isSelected: isSelected, isHovered: isHovered, indent: indent))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(placeName.map { "\(chat.title) — \($0)" } ?? chat.title)
        .overlay(alignment: .trailing) {
            SidebarRowMenu(title: chat.title) { actions }
                .padding(.trailing, SidebarMetrics.buttonPadding)
                .opacity(showsMenu ? 1 : 0)
        }
        .onHover { isHovered = $0 }
        // The pointer may have moved away by the time renaming finishes.
        .onDisappear { isHovered = false }
        .contextMenu { actions }
    }

    @ViewBuilder
    private var actions: some View {
        Button(chat.isPinned ? "Unpin" : "Pin", systemImage: chat.isPinned ? "pin.slash" : "pin", action: togglePin)
        Button("Rename", systemImage: "pencil") { renamingID = chat.persistentModelID }

        if let folderMenu {
            folderMenu
        }

        Divider()
        Button("Delete…", systemImage: "trash", role: .destructive, action: delete)
    }
}

/// The part of a chat's menu that moves it between folders.
struct SidebarFolderMenu: View {
    let folders: [ChatFolder]
    let current: ChatFolder?
    let move: (ChatFolder?) -> Void
    let moveToNewFolder: () -> Void

    var body: some View {
        Menu("Move to Folder", systemImage: "folder") {
            ForEach(folders) { folder in
                Button {
                    move(folder)
                } label: {
                    if folder == current {
                        Label(folder.name, systemImage: "checkmark")
                    } else {
                        Text(folder.name)
                    }
                }
                .disabled(folder == current)
            }

            if !folders.isEmpty {
                Divider()
            }

            Button("New Folder", systemImage: "folder.badge.plus", action: moveToNewFolder)
        }

        if let current {
            Button("Remove from “\(current.name)”", systemImage: "folder.badge.minus") { move(nil) }
        }
    }
}

/// A folder of chats. Clicking it shows or hides them.
struct SidebarFolderRow: View {
    let folder: ChatFolder
    let isExpanded: Bool
    /// What the agent is doing, if the chat it's doing it in is hidden.
    let activity: AgentStatus.Activity?
    @Binding var renamingID: PersistentIdentifier?
    let toggle: () -> Void
    let newChat: () -> Void
    let togglePin: () -> Void
    let rename: (String) -> Void
    let delete: () -> Void
    let move: (DraggedChat) -> Void
    @State private var isHovered = false

    var body: some View {
        if renamingID == folder.persistentModelID {
            HStack(spacing: SidebarMetrics.iconSpacing) {
                SidebarIcon(systemImage: "folder")

                SidebarRenameField(
                    title: folder.name,
                    commit: {
                        renamingID = nil
                        rename($0)
                    },
                    cancel: { renamingID = nil }
                )
            }
            .modifier(SidebarRowFrame(isSelected: true))
        } else {
            row
        }
    }

    private var row: some View {
        Button(action: toggle) {
            HStack(spacing: SidebarMetrics.iconSpacing) {
                SidebarIcon(systemImage: "folder")

                HStack(spacing: 7) {
                    FadingText(text: folder.name)
                    DisclosureChevron(isExpanded: isExpanded)
                        .opacity(isHovered ? 1 : 0)
                }

                Spacer(minLength: 0)

                if isHovered {
                    // The buttons go on top of this.
                    Color.clear
                        .frame(width: SidebarMetrics.buttonSize * 2 - SidebarMetrics.buttonPadding, height: 1)
                } else if let activity {
                    AgentActivityIcon(activity: activity)
                }
            }
        }
        .buttonStyle(SidebarRowStyle(isHovered: isHovered))
        .accessibilityLabel("\(folder.name) folder")
        .accessibilityValue(isExpanded ? "Open" : "Closed")
        .help(folder.name)
        .overlay(alignment: .trailing) {
            HStack(spacing: 0) {
                SidebarRowMenu(title: folder.name) { actions }
                IconButton(
                    "New chat in \(folder.name)",
                    systemImage: "plus",
                    size: SidebarMetrics.buttonSize,
                    action: newChat
                )
            }
            .padding(.trailing, SidebarMetrics.buttonPadding)
            .opacity(isHovered ? 1 : 0)
        }
        .onHover { isHovered = $0 }
        .onDisappear { isHovered = false }
        .contextMenu { actions }
        .sidebarDropTarget(move)
    }

    @ViewBuilder
    private var actions: some View {
        Button("New Chat", systemImage: "square.and.pencil", action: newChat)
        Divider()
        Button(folder.isPinned ? "Unpin" : "Pin", systemImage: folder.isPinned ? "pin.slash" : "pin", action: togglePin)
        Button("Rename", systemImage: "pencil") { renamingID = folder.persistentModelID }
        Divider()
        Button("Delete Folder…", systemImage: "trash", role: .destructive, action: delete)
    }
}

/// A project's name, above its chats.
struct SidebarProjectRow: View {
    let project: Item
    let isExpanded: Bool
    /// What the agent is doing in this project, if the chat it's doing it in is hidden.
    let activity: AgentStatus.Activity?
    @Binding var renamingID: PersistentIdentifier?
    let toggle: () -> Void
    let newChat: () -> Void
    let rename: (String) -> Void
    let remove: () -> Void
    @State private var isHovered = false

    var body: some View {
        Group {
            if renamingID == project.persistentModelID {
                // The heading's own size and height, so the list below doesn't move.
                SidebarRenameField(
                    title: project.title,
                    commit: {
                        renamingID = nil
                        rename($0)
                    },
                    cancel: { renamingID = nil }
                )
                .font(.system(size: 12.5, weight: .medium))
                .padding(.horizontal, SidebarMetrics.rowPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: SidebarMetrics.headingHeight)
                .background(
                    Color.mayuFill,
                    in: .rect(cornerRadius: SidebarMetrics.rowRadius, style: .continuous)
                )
            } else {
                row
            }
        }
        .padding(.top, SidebarMetrics.headingSpacing)
    }

    private var row: some View {
        Button(action: toggle) {
            SidebarHeadingLabel(title: project.title, isExpanded: isExpanded, isHovered: isHovered)
        }
        .buttonStyle(SidebarHeadingStyle(
            trailingSpace: isHovered ? SidebarMetrics.buttonSize * 2 : (activity == nil ? 0 : SidebarMetrics.buttonSize)
        ))
        .accessibilityAddTraits(.isHeader)
        .accessibilityValue(isExpanded ? "Open" : "Closed")
        .help(project.projectPath ?? project.title)
        .overlay(alignment: .trailing) {
            HStack(spacing: 0) {
                SidebarRowMenu(title: project.title) { actions }
                IconButton(
                    "New chat in \(project.title)",
                    systemImage: "plus",
                    size: SidebarMetrics.buttonSize,
                    action: newChat
                )
            }
            .padding(.trailing, SidebarMetrics.buttonPadding)
            .opacity(isHovered ? 1 : 0)
        }
        .overlay(alignment: .trailing) {
            if let activity, !isHovered {
                AgentActivityIcon(activity: activity)
                    .padding(.trailing, SidebarMetrics.rowPadding)
            }
        }
        .onHover { isHovered = $0 }
        .onDisappear { isHovered = false }
        .contextMenu { actions }
    }

    @ViewBuilder
    private var actions: some View {
        Button("New Chat", systemImage: "square.and.pencil", action: newChat)

        if let path = project.projectPath {
            Button("Show in Finder", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
        }

        Divider()
        Button("Rename", systemImage: "pencil") { renamingID = project.persistentModelID }
        Button("Remove…", systemImage: "trash", role: .destructive, action: remove)
    }
}

enum RelativeTime {
    /// A short time like "now", "5m", or "3d".
    static func short(_ date: Date, now: Date = Date()) -> String {
        let seconds = Int(now.timeIntervalSince(date))

        switch seconds {
        case ..<60: return "now"
        case ..<3_600: return "\(seconds / 60)m"
        case ..<86_400: return "\(seconds / 3_600)h"
        default: return "\(seconds / 86_400)d"
        }
    }
}
