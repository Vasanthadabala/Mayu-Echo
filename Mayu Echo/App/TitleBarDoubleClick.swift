import AppKit

/// Zooms a window when the empty part of its title bar is double-clicked, or does what the
/// system setting asks instead. macOS does it for the bare title bar, but not over the
/// toolbar's title area, which covers most of the bar above a chat.
enum TitleBarDoubleClick {
    enum Action: Equatable {
        case zoom
        case minimize
        case nothing
    }

    /// What a double-click should do, from the "Double-click a window's title bar" setting.
    nonisolated static func action(for setting: String?, minimizes: Bool) -> Action {
        switch setting {
        case "Minimize":
            .minimize
        case "None":
            .nothing
        case "Maximize", "Fill":
            .zoom
        default:
            // The setting before it had a choice of actions.
            minimizes ? .minimize : .zoom
        }
    }

    /// Whether a click on views of these classes, innermost first, is on empty title bar.
    /// Toolbar items, controls and the app's own views take their clicks themselves.
    nonisolated static func isEmptyTitleBar(_ classNames: [String]) -> Bool {
        !classNames.isEmpty && classNames.allSatisfy { name in
            (name.hasPrefix("NS") || name.hasPrefix("_NS"))
                && !name.contains("ToolbarItem")
                && !name.contains("Hosting")
        }
    }

    private static var monitor: Any?

    static func install() {
        guard monitor == nil else {
            return
        }

        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            handle(event) ? nil : event
        }
    }

    /// - Returns: True if the click was used.
    private static func handle(_ event: NSEvent) -> Bool {
        guard event.clickCount == 2,
              let window = event.window,
              window.styleMask.contains(.titled),
              !window.styleMask.contains(.fullScreen),
              window.attachedSheet == nil,
              event.locationInWindow.y >= window.contentLayoutRect.maxY,
              let frame = window.contentView?.superview,
              let hit = frame.hitTest(event.locationInWindow)
        else {
            return false
        }

        var classNames: [String] = []
        var view: NSView? = hit

        while let current = view, current !== frame {
            if current is NSControl {
                return false
            }

            classNames.append(String(describing: type(of: current)))
            view = current.superview
        }

        guard isEmptyTitleBar(classNames) else {
            return false
        }

        let defaults = UserDefaults.standard

        switch action(
            for: defaults.string(forKey: "AppleActionOnDoubleClick"),
            minimizes: defaults.bool(forKey: "AppleMiniaturizeOnDoubleClick")
        ) {
        case .zoom:
            window.zoom(nil)
        case .minimize:
            window.miniaturize(nil)
        case .nothing:
            break
        }

        return true
    }
}
