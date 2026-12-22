import AppKit
import SwiftUI

// MARK: - Chips under the message box

/// A button under the message box that opens a menu above it, like the model and mode
/// menus. The menus are AppKit menus, so they work with the keyboard and VoiceOver, open
/// their submenus on hover, and take number keys while they're open.
struct ComposerMenuChip<Label: View>: View {
    let help: String
    let accessibilityLabel: String
    let makeMenu: () -> NSMenu
    @ViewBuilder let label: Label
    @State private var anchor = MenuAnchor()
    @State private var isOpen = false

    var body: some View {
        Button {
            isOpen = true
            anchor.open(makeMenu())
            isOpen = false
        } label: {
            label
        }
        .buttonStyle(ComposerChipStyle(isOpen: isOpen))
        .background(MenuAnchorView(anchor: anchor))
        .fixedSize()
        .help(help)
        .accessibilityLabel(accessibilityLabel)
    }
}

/// Plain text until the pointer is over it, like the other controls under the message box.
private struct ComposerChipStyle: ButtonStyle {
    let isOpen: Bool

    func makeBody(configuration: Configuration) -> some View {
        StyledChip(configuration: configuration, isOpen: isOpen)
    }

    private struct StyledChip: View {
        @Environment(\.isEnabled) private var isEnabled
        let configuration: Configuration
        let isOpen: Bool
        @State private var isHovered = false

        var body: some View {
            let isHighlighted = isEnabled && (isOpen || isHovered || configuration.isPressed)

            configuration.label
                .font(.system(size: 13))
                .lineLimit(1)
                .foregroundStyle(Color.primary.opacity(isHighlighted ? 1 : 0.86))
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background {
                    RoundedRectangle(cornerRadius: MayuMetrics.smallRadius, style: .continuous)
                        .fill(isHighlighted ? Color.mayuFill : .clear)
                }
                .contentShape(.rect(cornerRadius: MayuMetrics.smallRadius))
                .onHover { isHovered = $0 }
                .animation(.mayuQuick, value: isHighlighted)
        }
    }
}

/// Where a menu opens from. A SwiftUI button can't place an AppKit menu by itself, so this
/// keeps hold of the view behind it.
final class MenuAnchor {
    fileprivate weak var view: NSView?
    /// Kept for a moment after it closes, in case AppKit sends the chosen item's action late. No
    /// longer than that: its items hold on to the chat, with every message and picture in it.
    private var menu: NSMenu?

    /// Opens the menu just above the view, lined up with its trailing edge.
    func open(_ menu: NSMenu) {
        guard let view else {
            return
        }

        self.menu = menu
        let size = menu.size
        let gap: CGFloat = 6
        let top = view.isFlipped ? view.bounds.minY - gap - size.height : view.bounds.maxY + gap + size.height
        menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.maxX - size.width, y: top), in: view)

        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            // Unless another has been opened since.
            if self?.menu === menu {
                self?.menu = nil
            }
        }
    }
}

private struct MenuAnchorView: NSViewRepresentable {
    let anchor: MenuAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        anchor.view = view
    }
}

// MARK: - Model menu

/// The model menu: recent models with number keys, Intelligence, and every other model.
enum ModelMenuBuilder {
    struct Actions {
        let choose: (LLMModel) -> Void
        let setIntelligence: (LLMGenerationOptions.Intelligence) -> Void
        let manageModels: () -> Void
    }

    static let intelligenceNote = "Higher intelligence gives more thorough answers, but replies take longer and use more tokens."

    static func make(
        selectedID: LLMModel.ID,
        quickModels: [LLMModel],
        readyModels: [LLMModel],
        intelligence: LLMGenerationOptions.Intelligence,
        groupName: ((LLMModel) -> String)? = nil,
        actions: Actions
    ) -> NSMenu {
        // Read once. Reading the saved connections again for each model added up with hundreds.
        let connections = APIProviderCatalog.all()
        let groupName = groupName ?? { Self.groupName(for: $0, connections: connections) }
        let menu = NSMenu(title: "Model")
        menu.autoenablesItems = false

        for (index, model) in quickModels.enumerated() {
            menu.addItem(modelItem(model, selectedID: selectedID, number: index + 1, choose: actions.choose))
        }

        if quickModels.isEmpty {
            let item = NSMenuItem(title: "No models are ready yet", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let intelligenceItem = NSMenuItem(title: "Intelligence", action: nil, keyEquivalent: "")
        intelligenceItem.badge = NSMenuItemBadge(string: intelligence.rawValue)
        intelligenceItem.submenu = intelligenceMenu(
            selection: intelligence,
            family: family(ofSelected: selectedID, in: readyModels),
            choose: actions.setIntelligence
        )
        menu.addItem(intelligenceItem)

        let quickIDs = Set(quickModels.map(\.id))
        let otherModels = readyModels.filter { !quickIDs.contains($0.id) }

        if !otherModels.isEmpty {
            let moreItem = NSMenuItem(title: "More models", action: nil, keyEquivalent: "")
            moreItem.submenu = moreModelsMenu(otherModels, selectedID: selectedID, groupName: groupName, choose: actions.choose)
            menu.addItem(moreItem)
        }

        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Manage Models…", handler: actions.manageModels))
        return menu
    }

    /// What kind of model is chosen, which changes what each level does.
    private static func family(ofSelected id: LLMModel.ID, in models: [LLMModel]) -> IntelligenceNotes.Family {
        guard let model = models.first(where: { $0.id == id }) else {
            return .api
        }

        let isGemini = model.provider == .api && APIProviderCatalog.all().contains { config in
            (config.id == model.apiProviderConfigID || config.llmModelID == model.id) && config.isGoogleGemini
        }

        return IntelligenceNotes.family(of: model, isGoogleGemini: isGemini)
    }

    static func intelligenceMenu(
        selection: LLMGenerationOptions.Intelligence,
        family: IntelligenceNotes.Family = .api,
        choose: @escaping (LLMGenerationOptions.Intelligence) -> Void
    ) -> NSMenu {
        let menu = NSMenu(title: "Intelligence")
        menu.autoenablesItems = false
        menu.addItem(MenuNote.item(intelligenceNote))

        for level in LLMGenerationOptions.Intelligence.allCases {
            let item = ActionMenuItem(level.rawValue) { choose(level) }
            item.state = level == selection ? .on : .off
            // What the level really does with the chosen model.
            item.subtitle = IntelligenceNotes.note(for: level, family: family)

            if level == .recommended {
                item.attributedTitle = MenuBadge.title(level.rawValue, badge: "Recommended")
            } else if IntelligenceNotes.isCostly(level, family: family), let caution = level.caution {
                item.attributedTitle = MenuBadge.title(
                    level.rawValue,
                    badge: caution,
                    symbol: "exclamationmark.triangle",
                    tint: .systemOrange
                )
            }

            menu.addItem(item)
        }

        return menu
    }

    /// Models on this Mac first, then each connection's models under its name.
    static func groupName(for model: LLMModel, connections: [APIProviderConfig] = APIProviderCatalog.all()) -> String {
        switch model.provider {
        case .mlx, .llamaCpp:
            return "On this Mac"
        case .api:
            let connection = connections.first {
                $0.id == model.apiProviderConfigID || $0.llmModelID == model.id
            }
            // A server's whole list goes under the connection's own name.
            if let connection, connection.followsServerList == true {
                return connection.name
            }

            return connection?.providerTag ?? "API"
        }
    }

    /// More models than this under one name go in a submenu.
    static let largeGroup = 12

    private static func moreModelsMenu(
        _ models: [LLMModel],
        selectedID: LLMModel.ID,
        groupName: (LLMModel) -> String,
        choose: @escaping (LLMModel) -> Void
    ) -> NSMenu {
        let menu = NSMenu(title: "More models")
        menu.autoenablesItems = false
        var groups: [(name: String, models: [LLMModel])] = []

        for model in models {
            let name = groupName(model)

            if let index = groups.firstIndex(where: { $0.name == name }) {
                groups[index].models.append(model)
            } else {
                groups.append((name, [model]))
            }
        }

        for group in groups {
            if menu.numberOfItems > 0 {
                menu.addItem(.separator())
            }

            // A server's whole list can run to hundreds, so it gets a menu of its own.
            if group.models.count > largeGroup {
                let item = NSMenuItem(title: group.name, action: nil, keyEquivalent: "")
                let submenu = NSMenu(title: group.name)
                submenu.autoenablesItems = false

                for model in group.models {
                    submenu.addItem(modelItem(model, selectedID: selectedID, number: nil, choose: choose))
                }

                item.submenu = submenu
                item.state = group.models.contains { $0.id == selectedID } ? .on : .off
                item.badge = NSMenuItemBadge(count: group.models.count)
                menu.addItem(item)
                continue
            }

            menu.addItem(.sectionHeader(title: group.name))

            for model in group.models {
                menu.addItem(modelItem(model, selectedID: selectedID, number: nil, choose: choose))
            }
        }

        return menu
    }

    private static func modelItem(
        _ model: LLMModel,
        selectedID: LLMModel.ID,
        number: Int?,
        choose: @escaping (LLMModel) -> Void
    ) -> NSMenuItem {
        let item = ActionMenuItem(model.compactDisplayName, keyEquivalent: number.map(String.init) ?? "") {
            choose(model)
        }
        item.keyEquivalentModifierMask = []
        item.state = model.id == selectedID ? .on : .off

        if model.compactDisplayName != model.displayName {
            item.toolTip = model.displayName
        }

        return item
    }
}

// MARK: - Mode menu

/// The mode menu: each mode with what it does, and a number key to choose it.
enum ModeMenuBuilder {
    static func make(
        selection: AgentMode,
        choose: @escaping (AgentMode) -> Void,
        openSettings: @escaping () -> Void
    ) -> NSMenu {
        let menu = NSMenu(title: "Mode")
        menu.autoenablesItems = false
        menu.addItem(.sectionHeader(title: "Mode"))

        for (index, mode) in AgentMode.allCases.enumerated() {
            let item = ActionMenuItem(mode.title, keyEquivalent: String(index + 1)) { choose(mode) }
            item.keyEquivalentModifierMask = []
            item.subtitle = mode.subtitle
            item.state = mode == selection ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Command Approval Settings…", handler: openSettings))
        return menu
    }
}

// MARK: - Menu pieces

/// A menu item that runs a closure.
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, keyEquivalent: String = "", handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(runHandler), keyEquivalent: keyEquivalent)
        target = self
    }

    required init(coder: NSCoder) {
        fatalError("ActionMenuItem isn't loaded from a nib")
    }

    @objc private func runHandler() {
        handler()
    }
}

/// Gray text at the top of a menu that explains its choices.
enum MenuNote {
    static func item(_ text: String, width: CGFloat = 250) -> NSMenuItem {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.isSelectable = false

        let height = ceil(label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 1_000)).height ?? 30)
        let insets = NSEdgeInsets(top: 4, left: 14, bottom: 6, right: 14)
        let container = NSView(frame: NSRect(
            x: 0,
            y: 0,
            width: width + insets.left + insets.right,
            height: height + insets.top + insets.bottom
        ))

        label.frame = NSRect(x: insets.left, y: insets.bottom, width: width, height: height)
        container.addSubview(label)

        let item = NSMenuItem()
        item.view = container
        item.isEnabled = false
        return item
    }
}

/// A small rounded tag after a menu item's title, such as "Recommended".
nonisolated enum MenuBadge {
    static func title(_ title: String, badge: String, symbol: String? = nil, tint: NSColor? = nil) -> NSAttributedString {
        let font = NSFont.menuFont(ofSize: 0)
        let image = pill(badge, symbol: symbol, tint: tint)
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(
            x: 0,
            y: ((font.capHeight - image.size.height) / 2).rounded(),
            width: image.size.width,
            height: image.size.height
        )

        let result = NSMutableAttributedString(string: title + "  ", attributes: [.font: font])
        result.append(NSAttributedString(attachment: attachment))
        return result
    }

    /// Drawn when it's shown, so its colours match the menu's appearance.
    static func pill(_ text: String, symbol: String?, tint: NSColor?) -> NSImage {
        let font = NSFont.systemFont(ofSize: 11, weight: .medium)
        let textSize = (text as NSString).size(withAttributes: [.font: font])
        let configuration = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
        let symbolSize = symbol
            .flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            .flatMap { $0.withSymbolConfiguration(configuration) }?
            .size
        let symbolWidth = symbolSize.map { $0.width + 4 } ?? 0
        let size = NSSize(width: ceil(textSize.width + symbolWidth + 12), height: ceil(textSize.height + 5))

        let image = NSImage(size: size, flipped: false) { rect in
            let color = tint ?? .secondaryLabelColor
            (tint?.withAlphaComponent(0.16) ?? NSColor.labelColor.withAlphaComponent(0.1)).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 4.5, yRadius: 4.5).fill()

            var x: CGFloat = 6

            if let symbol, let symbolSize,
               let symbolImage = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration.applying(.init(paletteColors: [color]))) {
                symbolImage.draw(in: CGRect(
                    x: x,
                    y: ((rect.height - symbolSize.height) / 2).rounded(),
                    width: symbolSize.width,
                    height: symbolSize.height
                ))
                x += symbolSize.width + 4
            }

            (text as NSString).draw(
                at: CGPoint(x: x, y: ((rect.height - textSize.height) / 2).rounded()),
                withAttributes: [.font: font, .foregroundColor: color]
            )
            return true
        }

        image.accessibilityDescription = text
        return image
    }
}

extension LLMModel {
    /// Leaves out the parts of a name that are the same for nearly every model.
    /// Also shortens very long names. Setting a maximum width instead would make the menu that
    /// wide even for short names.
    var compactDisplayName: String {
        let name = shortDisplayName

        return name.count > 30 ? "\(name.prefix(18))…\(name.suffix(10))" : name
    }
}
