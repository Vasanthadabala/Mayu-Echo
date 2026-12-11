import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// A document the agent made, in the chat: its first page, name and size, with Open and Save.
struct DocumentCard: View {
    let attachment: MessageAttachment
    @State private var isHovered = false

    private var details: String {
        let kind = DocumentFiles.formatLabel(of: attachment)
        let pages = DocumentFiles.pageCount(of: attachment).map { $0 == 1 ? "1 page" : "\($0) pages" }
        let size = Int64(attachment.data.count).formatted(ByteCountFormatStyle(style: .file))
        return [kind, pages, size].compactMap(\.self).joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 14) {
            DocumentThumbnail(attachment: attachment, width: 46)

            VStack(alignment: .leading, spacing: 3) {
                Text((attachment.name as NSString).deletingPathExtension)
                    .font(.system(size: 13.5, weight: .medium))
                    .lineLimit(2)
                    .truncationMode(.middle)

                Text(details)
                    .font(.mayuCaption)
                    .monospacedDigit()
                    .foregroundStyle(Color.mayuTertiary)
            }

            Spacer(minLength: 10)

            Button("Open") { DocumentFiles.open(attachment) }
                .buttonStyle(.mayuSecondary)
                .help("Open in its app, like Preview or Pages")

            IconButton("Save…", systemImage: "arrow.down.to.line", size: 28) {
                DocumentFiles.save(attachment)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .frame(maxWidth: 480, alignment: .leading)
        .background(isHovered ? Color.mayuFill : Color.clear, in: .rect(cornerRadius: 14, style: .continuous))
        .mayuCard(fill: .mayuSurface, stroke: .mayuHairline, radius: 14)
        .contentShape(.rect)
        .onHover { isHovered = $0 }
        .animation(.mayuQuick, value: isHovered)
        .onTapGesture(count: 2) { DocumentFiles.open(attachment) }
        .contextMenu {
            Button("Open") { DocumentFiles.open(attachment) }
            Button("Save…") { DocumentFiles.save(attachment) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Document: \(attachment.name), \(details)")
        .accessibilityAction { DocumentFiles.open(attachment) }
        .accessibilityAction(named: "Save") { DocumentFiles.save(attachment) }
    }
}

/// A PDF's first page, or an icon for other kinds of document.
struct DocumentThumbnail: View {
    let attachment: MessageAttachment
    var width: CGFloat = 46

    private var height: CGFloat {
        (width * 1.3).rounded()
    }

    var body: some View {
        Group {
            if let image = DocumentFiles.thumbnail(of: attachment) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else {
                ZStack {
                    Color.white

                    Image(systemName: DocumentFiles.symbol(of: attachment))
                        .font(.system(size: width * 0.4))
                        .foregroundStyle(Color(white: 0.4))
                }
            }
        }
        .frame(width: width, height: height, alignment: .top)
        .clipShape(.rect(cornerRadius: max(3, width * 0.08), style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: max(3, width * 0.08), style: .continuous)
                .strokeBorder(Color.black.opacity(0.12))
        }
        .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
        .accessibilityHidden(true)
    }
}

enum DocumentFiles {
    private static let thumbnails: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 24
        return cache
    }()

    /// Nil for a PDF that couldn't be read, so it isn't read again on every redraw.
    private static var pageCounts: [UUID: Int?] = [:]

    private static func isPDF(_ attachment: MessageAttachment) -> Bool {
        attachment.mimeType == "application/pdf" || attachment.name.lowercased().hasSuffix(".pdf")
    }

    static func formatLabel(of attachment: MessageAttachment) -> String {
        let ext = (attachment.name as NSString).pathExtension.lowercased()
        return DocumentTools.Format(name: ext)?.label ?? ext.uppercased()
    }

    static func symbol(of attachment: MessageAttachment) -> String {
        switch (attachment.name as NSString).pathExtension.lowercased() {
        case "docx", "doc": return "doc.richtext"
        case "html", "htm": return "globe"
        case "md": return "doc.plaintext"
        default: return "doc"
        }
    }

    /// A PDF's page count, worked out once.
    static func pageCount(of attachment: MessageAttachment) -> Int? {
        guard isPDF(attachment) else {
            return nil
        }

        if let count = pageCounts[attachment.id] {
            return count
        }

        let count = PDFDocument(data: attachment.data)?.pageCount
        pageCounts[attachment.id] = count
        return count
    }

    /// A PDF's first page, drawn once, because the transcript redraws often.
    static func thumbnail(of attachment: MessageAttachment) -> NSImage? {
        guard isPDF(attachment) else {
            return nil
        }

        let key = attachment.id.uuidString as NSString

        if let cached = thumbnails.object(forKey: key) {
            return cached
        }

        guard let page = PDFDocument(data: attachment.data)?.page(at: 0) else {
            return nil
        }

        let image = page.thumbnail(of: NSSize(width: 160, height: 210), for: .mediaBox)
        thumbnails.setObject(image, forKey: key)
        return image
    }

    static func save(_ attachment: MessageAttachment) {
        let ext = (attachment.name as NSString).pathExtension
        let type = UTType(filenameExtension: ext) ?? UTType(mimeType: attachment.mimeType) ?? .data
        PictureFiles.save(data: attachment.data, name: attachment.name, type: type)
    }

    /// Opens a copy in its app: Preview for a PDF, Pages or Word for a Word file, and so on.
    static func open(_ attachment: MessageAttachment) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent(attachment.id.uuidString, isDirectory: true)
        let url = folder.appendingPathComponent(attachment.name)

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
