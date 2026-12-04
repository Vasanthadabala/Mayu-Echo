import SwiftUI

/// A scroll view that's only as tall as its content, up to a limit.
///
/// A plain `ScrollView` with a maximum height takes up the full height even when it's nearly
/// empty, and can shrink to nothing when space is tight. Don't put lazy stacks in this: their
/// height isn't known until they've been scrolled.
struct FittingScrollView<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: Content
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            content
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { height in
                    contentHeight = height
                }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(contentHeight, max(maxHeight, 0)))
    }
}
