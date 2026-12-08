import SwiftUI

/// Shows a resizable panel beside some content.
///
/// This replaces SwiftUI's `inspector`. Inside a split view, in a small window, `inspector`
/// can make AppKit lay out the window endlessly, which freezes or crashes the app. Here, all
/// sizes come from the space that's available, so nothing has to be negotiated with AppKit.
struct SidePanelLayout<Content: View, Panel: View>: View {
    let isPresented: Bool
    /// Takes all of the space, covering the content.
    let isExpanded: Bool
    let sizing: SidePanelSizing
    let content: Content
    let panel: Panel

    @AppStorage private var preferredWidth: Double

    init(
        isPresented: Bool,
        isExpanded: Bool = false,
        sizing: SidePanelSizing = .inspector,
        @ViewBuilder content: () -> Content,
        @ViewBuilder panel: () -> Panel
    ) {
        self.isPresented = isPresented
        self.isExpanded = isExpanded
        self.sizing = sizing
        self.content = content()
        self.panel = panel()
        _preferredWidth = AppStorage(wrappedValue: sizing.defaultWidth, sizing.storageKey)
    }
    /// The panel's width when the current drag began.
    @State private var dragStartWidth: Double?
    /// The width while dragging. Saved when the drag ends: saving on every step redrew the
    /// panel in every open window, since they all share the setting.
    @State private var liveWidth: Double?

    var body: some View {
        GeometryReader { proxy in
            let available = proxy.size.width
            let panelWidth = !isPresented
                ? 0
                : (isExpanded ? available : sizing.panelWidth(preferred: liveWidth ?? preferredWidth, available: available))
            let isShown = panelWidth > 0
            let coversContent = isShown && panelWidth >= available

            HStack(spacing: 0) {
                content
                    // Keeps its size while it's covered, so it isn't laid out at zero width.
                    .frame(width: coversContent ? available : max(available - panelWidth, 0))
                    .frame(width: coversContent ? 0 : nil, alignment: .leading)
                    .clipped()
                    .accessibilityHidden(coversContent)

                if isShown {
                    panel
                        .frame(width: panelWidth)
                        .frame(maxHeight: .infinity, alignment: .top)
                        // A floating panel draws its own card on the canvas.
                        .background(sizing.isFloating ? Color.clear : Color.mayuSurface)
                        .overlay(alignment: .leading) {
                            if !coversContent {
                                resizeHandle(currentWidth: panelWidth, available: available)
                            }
                        }
                        .transition(.move(edge: .trailing))
                }
            }
            .frame(width: available, height: proxy.size.height, alignment: .trailing)
            .clipped()
            .animation(.mayuSmooth, value: isShown)
            .animation(.mayuSmooth, value: isExpanded)
        }
    }

    private func resizeHandle(currentWidth: CGFloat, available: CGFloat) -> some View {
        Rectangle()
            // A floating panel's card has its own edge, so only the drag area is left.
            .fill(sizing.isFloating ? Color.clear : Color.mayuHairline)
            .frame(width: 1)
            // Easier to grab than a thin line.
            .padding(.horizontal, 4)
            .contentShape(.rect)
            .offset(x: -4)
            .pointerStyle(.columnResize)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { drag in
                        let start = dragStartWidth ?? currentWidth
                        dragStartWidth = start
                        liveWidth = sizing.panelWidth(
                            preferred: start - drag.translation.width,
                            available: available
                        )
                    }
                    .onEnded { _ in
                        if let liveWidth {
                            preferredWidth = liveWidth
                        }
                        liveWidth = nil
                        dragStartWidth = nil
                    }
            )
            .onTapGesture(count: 2) {
                preferredWidth = sizing.defaultWidth
            }
            .help("Drag to resize. Double-click to reset.")
            .accessibilityElement()
            .accessibilityLabel("Panel width")
            .accessibilityValue("\(Int(currentWidth)) points")
            .accessibilityAdjustableAction { direction in
                let step: Double = direction == .increment ? 40 : -40
                preferredWidth = sizing.panelWidth(preferred: currentWidth + step, available: available)
            }
    }
}

/// How wide a side panel can be, and where its width is saved.
nonisolated struct SidePanelSizing: Sendable {
    let storageKey: String
    let defaultWidth: Double
    let minimumWidth: Double
    /// Whether the panel takes all of the space when there isn't room for both sides. If not,
    /// it isn't shown until there is.
    let coversWhenCramped: Bool
    /// A card on the canvas rather than a column with its own background and edge.
    var isFloating = false

    /// Changes, files, and edits.
    static let inspector = SidePanelSizing(
        storageKey: "mayu.sidePanelWidth.v1",
        defaultWidth: SidePanelMetrics.defaultWidth,
        minimumWidth: SidePanelMetrics.minimumWidth,
        coversWhenCramped: true
    )

    /// A chat's details, as a card beside the conversation. Only useful beside it, so it
    /// never covers it.
    static let details = SidePanelSizing(
        storageKey: "mayu.detailsPanelWidth.v1",
        defaultWidth: 300,
        minimumWidth: 250,
        coversWhenCramped: false,
        isFloating: true
    )

    /// Zero when the panel shouldn't be shown.
    func panelWidth(preferred: Double, available: Double) -> Double {
        let largest = available - SidePanelMetrics.minimumContentWidth

        guard largest >= minimumWidth else {
            return coversWhenCramped ? max(available, 0) : 0
        }

        return min(max(preferred, minimumWidth), largest)
    }
}

nonisolated enum SidePanelMetrics {
    static let defaultWidth: Double = 440
    static let minimumWidth: Double = 300
    static let minimumContentWidth: Double = 340

    /// How wide the panel should be. Both sides always get a usable width. If there isn't room
    /// for that, the panel takes all of the space.
    static func panelWidth(preferred: Double, available: Double) -> Double {
        SidePanelSizing.inspector.panelWidth(preferred: preferred, available: available)
    }
}
