import SwiftUI

/// Shows a resizable panel beside some content.
///
/// This replaces SwiftUI's `inspector`. Inside a split view, in a small window, `inspector`
/// can make AppKit lay out the window endlessly, which freezes or crashes the app. Here, all
/// sizes come from the space that's available, so nothing has to be negotiated with AppKit.
struct SidePanelLayout<Content: View, Panel: View>: View {
    let isPresented: Bool
    @ViewBuilder let content: Content
    @ViewBuilder let panel: Panel

    @AppStorage("mayu.sidePanelWidth.v1") private var preferredWidth = SidePanelMetrics.defaultWidth
    /// The panel's width when the current drag began.
    @State private var dragStartWidth: Double?
    /// The width while dragging. Saved when the drag ends: saving on every step redrew the
    /// panel in every open window, since they all share the setting.
    @State private var liveWidth: Double?

    var body: some View {
        GeometryReader { proxy in
            let available = proxy.size.width
            let panelWidth = isPresented
                ? SidePanelMetrics.panelWidth(preferred: liveWidth ?? preferredWidth, available: available)
                : 0
            let coversContent = isPresented && panelWidth >= available

            HStack(spacing: 0) {
                content
                    // Keeps its size while it's covered, so it isn't laid out at zero width.
                    .frame(width: coversContent ? available : max(available - panelWidth, 0))
                    .frame(width: coversContent ? 0 : nil, alignment: .leading)
                    .clipped()
                    .accessibilityHidden(coversContent)

                if isPresented {
                    panel
                        .frame(width: panelWidth)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .background(Color.mayuSurface)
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
            .animation(.easeOut(duration: 0.18), value: isPresented)
        }
    }

    private func resizeHandle(currentWidth: CGFloat, available: CGFloat) -> some View {
        Rectangle()
            .fill(Color.mayuHairline)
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
                        liveWidth = SidePanelMetrics.panelWidth(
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
                preferredWidth = SidePanelMetrics.defaultWidth
            }
            .help("Drag to resize. Double-click to reset.")
            .accessibilityElement()
            .accessibilityLabel("Panel width")
            .accessibilityValue("\(Int(currentWidth)) points")
            .accessibilityAdjustableAction { direction in
                let step: Double = direction == .increment ? 40 : -40
                preferredWidth = SidePanelMetrics.panelWidth(preferred: currentWidth + step, available: available)
            }
    }
}

nonisolated enum SidePanelMetrics {
    static let defaultWidth: Double = 440
    static let minimumWidth: Double = 300
    static let minimumContentWidth: Double = 340

    /// How wide the panel should be. Both sides always get a usable width. If there isn't room
    /// for that, the panel takes all of the space.
    static func panelWidth(preferred: Double, available: Double) -> Double {
        let largest = available - minimumContentWidth

        guard largest >= minimumWidth else {
            return max(available, 0)
        }

        return min(max(preferred, minimumWidth), largest)
    }
}
