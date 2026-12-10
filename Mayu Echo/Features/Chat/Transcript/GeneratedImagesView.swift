import AppKit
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

                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .accessibilityHidden(true)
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
        if let image = PictureFiles.image(for: attachment) {
            let size = Self.fitted(image.size)

            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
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
                    Button("Copy Picture") { PictureFiles.copy(image) }
                    Button("Open in Preview") { PictureFiles.open(attachment) }
                }
                .accessibilityElement()
                .accessibilityLabel("Picture")
                .accessibilityAddTraits([.isImage, .isButton])
                .accessibilityAction { showImage(attachment) }
                .accessibilityAction(named: "Save") { PictureFiles.save(attachment) }
                .accessibilityAction(named: "Copy") { PictureFiles.copy(image) }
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
                if let image = PictureFiles.image(for: attachment) {
                    PictureFiles.copy(image)
                }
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

/// Saving, copying, and opening pictures, whether they were drawn or written as SVG.
enum PictureFiles {
    private static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 24
        return cache
    }()

    /// Decoded once, because the transcript redraws often.
    static func image(for attachment: MessageAttachment) -> NSImage? {
        let key = attachment.id.uuidString as NSString

        if let cached = images.object(forKey: key) {
            return cached
        }

        guard let image = NSImage(data: attachment.data) else {
            return nil
        }

        images.setObject(image, forKey: key)
        return image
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
