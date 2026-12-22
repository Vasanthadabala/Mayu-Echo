import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// What the agent made, shown in the chat: pictures the image model drew, with buttons to
/// save, copy and open each one, and documents, each as a card.
struct GeneratedImagesView: View, Equatable {
    let message: LLMMessage
    /// What the picture was asked to be.
    var prompt: String?

    private var images: [MessageAttachment] {
        (message.attachments ?? []).filter { $0.kind == .image }
    }

    private var documents: [MessageAttachment] {
        (message.attachments ?? []).filter { $0.kind == .document }
    }

    /// The image model that drew it, by name, if the result says.
    private var model: String? {
        ImageGeneration.model(inResult: message.content).map(ImageGeneration.displayName(of:))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(images) { image in
                VStack(alignment: .leading, spacing: 6) {
                    GeneratedImageView(attachment: image)

                    if model != nil || prompt != nil {
                        PictureAbout(model: model, prompt: prompt)
                    }
                }
            }

            ForEach(documents) { document in
                DocumentCard(attachment: document)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message.id == rhs.message.id
            && lhs.message.attachments?.map(\.id) == rhs.message.attachments?.map(\.id)
            && lhs.prompt == rhs.prompt
    }
}

/// "About this picture ›" under a picture, which opens to say which model drew it and what
/// it was asked to draw.
private struct PictureAbout: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let model: String?
    let prompt: String?
    @State private var isExpanded = false
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(reduceMotion ? nil : .mayuSmooth) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Text("About this picture")
                    DisclosureChevron(isExpanded: isExpanded)
                }
                .font(.system(size: 12.5))
                .foregroundStyle(isHovered || isExpanded ? Color.mayuSecondary : Color.mayuTertiary)
                .frame(minHeight: 22)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

            if isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    if let model {
                        Text("Drawn using \(model)")
                            .foregroundStyle(Color.mayuSecondary)
                    }

                    if let prompt {
                        Text("“\(prompt)”")
                            .foregroundStyle(Color.mayuTertiary)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(.system(size: 12.5))
                .textSelection(.enabled)
                .frame(maxWidth: 560, alignment: .leading)
                .transition(.opacity)
            }
        }
    }
}

private struct GeneratedImageView: View {
    let attachment: MessageAttachment
    @Environment(\.showImage) private var showImage
    @State private var isHovering = false

    /// Large enough to see, small enough to keep the conversation readable.
    private static let largestSize = CGSize(width: 560, height: 480)

    var body: some View {
        // The size comes from the start of the file, so the conversation doesn't move when the
        // picture itself is ready.
        if let pictureSize = PictureCopies.size(of: attachment) {
            let size = Self.fitted(pictureSize)

            PictureCopyView(attachment: attachment, copy: .preview) { image in
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                } else {
                    Color.mayuFill
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.mayuHairline)
            }
            .overlay(alignment: .topTrailing) {
                if isHovering {
                    buttons
                        .padding(8)
                        .transition(.opacity)
                }
            }
            .onHover { isHovering = $0 }
            .animation(.mayuQuick, value: isHovering)
            .contentShape(.rect)
            .onTapGesture { showImage(attachment) }
            .pointerStyle(.link)
            .contextMenu {
                Button("Open") { showImage(attachment) }
                Button("Save Picture…") { PictureFiles.save(attachment) }
                Button("Copy Picture") { PictureFiles.copy(attachment) }
                Button("Open in Preview") { PictureFiles.open(attachment) }
            }
            .accessibilityElement()
            .accessibilityLabel("Picture")
            .accessibilityAddTraits([.isImage, .isButton])
            .accessibilityAction { showImage(attachment) }
            .accessibilityAction(named: "Save") { PictureFiles.save(attachment) }
            .accessibilityAction(named: "Copy") { PictureFiles.copy(attachment) }
        } else {
            Label("This picture can’t be shown.", systemImage: "photo")
                .foregroundStyle(Color.mayuSecondary)
        }
    }

    private var buttons: some View {
        HStack(spacing: 2) {
            IconButton("Download picture", systemImage: "arrow.down.to.line", size: 26) {
                PictureFiles.save(attachment)
            }
            IconButton("Copy picture", systemImage: "doc.on.doc", size: 26) {
                PictureFiles.copy(attachment)
            }
        }
        .padding(3)
        .background(.regularMaterial, in: Capsule())
    }

    /// The picture's size, scaled down to fit, never up.
    static func fitted(_ size: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else {
            return largestSize
        }

        let scale = min(1, largestSize.width / size.width, largestSize.height / size.height)
        return CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }
}

/// Shows a small copy of a picture once it has been made.
struct PictureCopyView<Content: View>: View {
    let attachment: MessageAttachment
    let copy: PictureCopies.Copy
    /// Given nil until then.
    @ViewBuilder let content: (NSImage?) -> Content
    @State private var made: NSImage?

    var body: some View {
        content(made ?? PictureCopies.cached(copy, of: attachment))
            .task(id: attachment.id) {
                made = await PictureCopies.make(copy, of: attachment)
            }
    }
}

/// Copies of pictures no larger than they're shown. A picture drawn at 4K takes 64 MB once it's
/// decoded, and a chat can have dozens, some shown no bigger than an icon.
enum PictureCopies {
    enum Copy: Int, Sendable {
        /// For the list of outputs.
        case icon = 64
        /// For the conversation, sharp on a Retina screen at the largest size shown there.
        case preview = 1_120

        /// Of the longer side, in pixels.
        nonisolated var largestSide: Int {
            rawValue
        }
    }

    private static let copies: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        // About twenty of the largest previews.
        cache.totalCostLimit = 96_000_000
        return cache
    }()

    /// One at a time: decoding a large picture briefly takes all of its memory.
    private actor Maker {
        static let shared = Maker()

        func image(from data: Data, largestSide: Int) -> CGImage? {
            guard !Task.isCancelled else {
                return nil
            }

            return autoreleasepool {
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: largestSide
                ]

                return CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
                    .flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options as CFDictionary) }
            }
        }
    }

    private static func key(_ copy: Copy, _ attachment: MessageAttachment) -> NSString {
        "\(copy.rawValue) \(attachment.id.uuidString)" as NSString
    }

    static func cached(_ copy: Copy, of attachment: MessageAttachment) -> NSImage? {
        copies.object(forKey: key(copy, attachment))
    }

    static func make(_ copy: Copy, of attachment: MessageAttachment) async -> NSImage? {
        if let cached = cached(copy, of: attachment) {
            return cached
        }

        // A kind that can't be made smaller this way, like SVG, is shown as it is.
        guard let made = await Maker.shared.image(from: attachment.data, largestSide: copy.largestSide) else {
            return Task.isCancelled ? nil : PictureFiles.fullSize(attachment)
        }

        let image = NSImage(cgImage: made, size: .zero)
        copies.setObject(image, forKey: key(copy, attachment), cost: made.bytesPerRow * made.height)
        return image
    }

    /// The picture's size in points, read from the start of the file without decoding the rest.
    /// Nil if it isn't a picture.
    static func size(of attachment: MessageAttachment) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(attachment.data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0 else {
            return PictureFiles.fullSize(attachment)?.size
        }

        func points(_ pixels: Double, _ resolution: CFString) -> Double {
            let dotsPerInch = (properties[resolution] as? NSNumber)?.doubleValue ?? 72
            return dotsPerInch > 0 ? pixels * 72 / dotsPerInch : pixels
        }

        let size = CGSize(width: points(width, kCGImagePropertyDPIWidth), height: points(height, kCGImagePropertyDPIHeight))
        // From 5 up, the picture is stored on its side.
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return orientation >= 5 ? CGSize(width: size.height, height: size.width) : size
    }
}

/// Saving, copying, and opening pictures, whether they were drawn or written as SVG.
enum PictureFiles {
    /// The whole picture, for looking at closely or copying. Not kept, because it can take tens
    /// of megabytes.
    static func fullSize(_ attachment: MessageAttachment) -> NSImage? {
        NSImage(data: attachment.data)
    }

    static func copy(_ attachment: MessageAttachment) {
        if let image = fullSize(attachment) {
            copy(image)
        }
    }

    static func save(_ attachment: MessageAttachment) {
        save(data: attachment.data, name: attachment.name, type: UTType(mimeType: attachment.mimeType) ?? .png)
    }

    static func save(data: Data, name: String, type: UTType) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [type]
        panel.canCreateDirectories = true

        panel.begin { response in
            guard response == .OK, let url = panel.url else {
                return
            }

            do {
                try data.write(to: url, options: .atomic)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    static func copy(_ image: NSImage) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
    }

    /// Opens a copy in the app the user views pictures with, usually Preview.
    static func open(_ attachment: MessageAttachment) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Pictures", isDirectory: true)
        let stem = (attachment.name as NSString).deletingPathExtension
        let ext = (attachment.name as NSString).pathExtension.isEmpty ? "png" : (attachment.name as NSString).pathExtension
        let url = folder.appendingPathComponent("\(stem) \(attachment.id.uuidString.prefix(8)).\(ext)")

        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

            if !FileManager.default.fileExists(atPath: url.path) {
                try attachment.data.write(to: url, options: .atomic)
            }

            NSWorkspace.shared.open(url)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}
