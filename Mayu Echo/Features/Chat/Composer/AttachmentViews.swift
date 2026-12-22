import AppKit
import ImageIO
import SwiftUI

/// Attachments shown in the composer (where they can be removed) or on a sent message.
struct AttachmentStrip: View {
    let attachments: [MessageAttachment]
    var remove: ((MessageAttachment) -> Void)?
    @Environment(\.showImage) private var showImage

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { attachment in
                    AttachmentChip(attachment: attachment, isRemovable: remove != nil)
                        .contentShape(.rect)
                        .onTapGesture {
                            if attachment.kind == .image {
                                showImage(attachment)
                            }
                        }
                        .accessibilityAction {
                            if attachment.kind == .image {
                                showImage(attachment)
                            }
                        }
                        .overlay(alignment: .topTrailing) {
                            if let remove {
                                Button {
                                    remove(attachment)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 15))
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(Color.mayuOnInk, Color.mayuInk)
                                }
                                .buttonStyle(.plain)
                                .padding(3)
                                .contentShape(.rect)
                                .help("Remove \(attachment.name)")
                                .accessibilityLabel("Remove \(attachment.name)")
                            }
                        }
                }
            }
        }
        // The arrow, not the text cursor, even right after typing in the message box below.
        .pointerStyle(.default)
    }
}

private struct AttachmentChip: View {
    let attachment: MessageAttachment
    /// Leaves room for the remove button in the corner.
    let isRemovable: Bool

    /// Small copies for the 56-point chip. Drawing the stored image (up to 1568 pixels, about
    /// 10 MB once decoded) for each chip, on every redraw, cost memory and time.
    nonisolated(unsafe) private static let thumbnails: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 200
        return cache
    }()

    private static func thumbnail(for attachment: MessageAttachment) -> NSImage? {
        let key = attachment.id.uuidString as NSString

        if let cached = thumbnails.object(forKey: key) {
            return cached
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            // Sharp on a Retina screen at 56 points.
            kCGImageSourceThumbnailMaxPixelSize: 168
        ]

        guard let source = CGImageSourceCreateWithData(attachment.data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            // Kept too, since the message box redraws on every keystroke.
            let image = NSImage(data: attachment.data)

            if let image {
                thumbnails.setObject(image, forKey: key)
            }

            return image
        }

        let thumbnail = NSImage(cgImage: image, size: .zero)
        thumbnails.setObject(thumbnail, forKey: key)
        return thumbnail
    }

    var body: some View {
        Group {
            if attachment.kind == .image, let image = Self.thumbnail(for: attachment) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 56, height: 56)
            } else {
                HStack(spacing: 7) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.mayuSecondary)

                    Text(attachment.name)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                .padding(.leading, 12)
                .padding(.trailing, isRemovable ? 24 : 12)
                .frame(height: 56)
                .frame(maxWidth: 190)
            }
        }
        .background(Color.mayuSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.mayuHairline)
        }
        .help(attachment.name)
        .accessibilityElement()
        .accessibilityLabel(attachment.kind == .image ? "Image: \(attachment.name)" : "File: \(attachment.name)")
    }
}
