import AppKit
import SwiftUI

/// A picture opened from the chat or the message box, shown over the window.
struct ViewedImage: Identifiable {
    let id = UUID()
    let image: NSImage
    let name: String
    let save: () -> Void

    init(image: NSImage, name: String, save: @escaping () -> Void) {
        self.image = image
        self.name = name
        self.save = save
    }

    /// Nil if the attachment isn't a picture that can be shown.
    init?(attachment: MessageAttachment) {
        guard attachment.kind == .image, let image = PictureFiles.image(for: attachment) else {
            return nil
        }

        self.init(image: image, name: attachment.name) {
            PictureFiles.save(attachment)
        }
    }
}

/// Opens a picture over the window.
struct ShowImageAction {
    let action: (ViewedImage) -> Void

    func callAsFunction(_ image: ViewedImage) {
        action(image)
    }

    func callAsFunction(_ attachment: MessageAttachment) {
        if let image = ViewedImage(attachment: attachment) {
            action(image)
        }
    }
}

extension EnvironmentValues {
    @Entry var showImage = ShowImageAction { _ in }
}

/// The picture as large as the window allows, never larger than it really is, on a dark
/// background. Clicking outside it, Esc, or the close button puts it away.
struct ImageViewerOverlay: View {
    let item: ViewedImage
    let close: () -> Void

    var body: some View {
        GeometryReader { proxy in
            let size = Self.fitted(
                item.image.size,
                in: CGSize(width: proxy.size.width - 120, height: proxy.size.height - 150)
            )

            ZStack {
                Color.black.opacity(0.86)
                    .ignoresSafeArea()
                    .contentShape(.rect)
                    .onTapGesture(perform: close)
                    .accessibilityHidden(true)

                Image(nsImage: item.image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size.width, height: size.height)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .shadow(color: .black.opacity(0.4), radius: 30, y: 10)
                    .mayuPopIn()
                    // Clicking the picture itself doesn't close it.
                    .onTapGesture {}
                    .accessibilityLabel("Picture: \(item.name)")
                    .accessibilityAddTraits(.isImage)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .overlay(alignment: .top) {
            HStack(spacing: 4) {
                Text(item.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 16)

                IconButton("Download", systemImage: "arrow.down.to.line", size: 30, action: item.save)

                IconButton("Copy", systemImage: "doc.on.doc", size: 30) {
                    PictureFiles.copy(item.image)
                }

                IconButton("Close (Esc)", systemImage: "xmark", size: 30, action: close)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
        }
        // Light buttons on the dark background, whatever the app's theme.
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    /// Scaled down to fit, never up.
    static func fitted(_ size: CGSize, in bounds: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else {
            return CGSize(width: max(bounds.width, 0), height: max(bounds.height, 0))
        }

        let scale = min(1, bounds.width / size.width, bounds.height / size.height)
        return CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }
}
