import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Turns files, dropped items, and pasted images into message attachments.
nonisolated enum AttachmentLoader {
    enum LoadError: LocalizedError {
        case unreadable(String)
        case notText(String)
        case tooLarge(String)

        var errorDescription: String? {
            switch self {
            case .unreadable(let name):
                return "Couldn't open “\(name)”."
            case .notText(let name):
                return "“\(name)” can't be attached. Only images and text files are supported."
            case .tooLarge(let name):
                return "“\(name)” is too large to attach. Text files can be up to 400 KB."
            }
        }
    }

    /// Larger images cost more and take longer without helping: providers shrink them to
    /// about this size anyway.
    private static let maximumImageDimension = 1_568
    private static let maximumTextBytes = 400_000

    static func load(_ url: URL) throws -> MessageAttachment {
        let name = url.lastPathComponent
        let isAccessing = url.startAccessingSecurityScopedResource()

        defer {
            if isAccessing {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let type = UTType(filenameExtension: url.pathExtension)

        // SVG is an image type, but it's really text, and models can't view it as an image.
        if let type, type.conforms(to: .image), !type.conforms(to: .svg) {
            // Mapped rather than read: only a small copy is kept, and a huge photo or TIFF
            // needn't be loaded whole to make it.
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let attachment = image(from: data, name: name) else {
                throw LoadError.unreadable(name)
            }

            return attachment
        }

        // Check the size before reading, in case it's something like a multi-gigabyte model.
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            throw LoadError.unreadable(name)
        }

        guard size <= maximumTextBytes else {
            throw LoadError.tooLarge(name)
        }

        guard let data = try? Data(contentsOf: url) else {
            throw LoadError.unreadable(name)
        }

        guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
            throw LoadError.notText(name)
        }

        return .text(name: name, content: text)
    }

    /// Resizes an image and converts it to a format every provider accepts. That also turns
    /// HEIC and TIFF (what macOS uses for screenshots on the clipboard) into PNG or JPEG, and
    /// removes metadata such as where a photo was taken.
    static func image(from data: Data, name: String) -> MessageAttachment? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumImageDimension
        ]

        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }

        // PNG keeps screenshots sharp and supports transparency, but makes photos very large.
        // Use it unless it gets too big.
        if let png = encode(image, as: .png), png.count <= 2_000_000 {
            return MessageAttachment(kind: .image, name: name, mimeType: "image/png", data: png)
        }

        guard let jpeg = encode(image, as: .jpeg) else {
            return nil
        }

        return MessageAttachment(kind: .image, name: name, mimeType: "image/jpeg", data: jpeg)
    }

    private static func encode(_ image: CGImage, as type: UTType) -> Data? {
        let output = NSMutableData()

        guard let destination = CGImageDestinationCreateWithData(
            output,
            type.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let properties = [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary
        CGImageDestinationAddImage(destination, image, properties)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
