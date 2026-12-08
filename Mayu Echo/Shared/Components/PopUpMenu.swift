import AppKit
import SwiftUI

/// Something in a menu opened with `PopUpMenuAnchor`.
enum PopUpMenuItem {
    case action(_ title: String, systemImage: String, isEnabled: Bool = true, perform: () -> Void)
    case separator
}

/// Opens a native menu from a SwiftUI view.
///
/// For a button whose label is a whole row. SwiftUI's `Menu` makes each part of a label like
/// that its own button, so a click between them does nothing. Put `PopUpMenuAnchorView`
/// behind the row, then call `show` from its button.
final class PopUpMenuAnchor {
    enum Placement {
        /// Under the view, lined up with its leading edge.
        case below
        /// Beside the view on its leading side, lined up with its top, with a gap.
        case leading(gap: CGFloat)
    }

    fileprivate weak var view: NSView?

    /// Returns when the menu closes.
    func show(_ items: [PopUpMenuItem], placement: Placement = .below) {
        guard let view else {
            return
        }

        let menu = NSMenu()
        menu.autoenablesItems = false

        for item in items {
            switch item {
            case .action(let title, let systemImage, let isEnabled, let perform):
                let menuItem = ActionMenuItem(title, handler: perform)
                menuItem.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil)
                menuItem.isEnabled = isEnabled
                menu.addItem(menuItem)
            case .separator:
                menu.addItem(.separator())
            }
        }

        // The point is where the menu's top-leading corner goes, in the view's coordinates.
        let top = view.isFlipped ? 0 : view.bounds.height
        let bottom = view.isFlipped ? view.bounds.height : 0
        let point: NSPoint

        switch placement {
        case .below:
            point = NSPoint(x: 0, y: bottom + (view.isFlipped ? 4 : -4))
        case .leading(let gap):
            point = NSPoint(x: -menu.size.width - gap, y: top)
        }

        menu.popUp(positioning: nil, at: point, in: view)
    }
}

/// Where a `PopUpMenuAnchor` opens its menu from.
struct PopUpMenuAnchorView: NSViewRepresentable {
    let anchor: PopUpMenuAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        anchor.view = nsView
    }
}
