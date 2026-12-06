import SwiftUI
import UniformTypeIdentifiers

struct CodeBlockView: View {
    let language: String
    let code: String
    /// False while the code is still being written. Styling waits until it's done, because
    /// redoing it for every new word is slow.
    var isComplete = true

    var body: some View {
        // Only once it's finished: half an SVG can't be drawn, so it shows as code until then.
        if isComplete, SVGPicture.isSVG(code, language: language), let picture = SVGPicture.image(for: code) {
            SVGPictureView(image: picture, code: code)
        } else {
            codeCard
        }
    }

    private var codeCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language.lowercased())
                    .font(.mayuCodeSmall)
                    .foregroundStyle(Color.mayuTertiary)

                Spacer()

                CopyButton(title: "Copy code", size: 24) { code }
            }
            .padding(.leading, 14)
            .padding(.trailing, 7)
            .frame(height: 34)

            ScrollView(.horizontal) {
                HighlightedCode(code: code, language: isComplete ? language : "")
                    .padding(.horizontal, 14)
                    .padding(.bottom, 13)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .mayuCard(fill: .mayuCode)
    }
}

/// A picture a model wrote as SVG. Only the picture is shown, with a button to download it.
private struct SVGPictureView: View {
    let image: NSImage
    let code: String
    @Environment(\.showImage) private var showImage
    @State private var isHovering = false

    var body: some View {
        Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.mayuHairline)
            }
            .overlay(alignment: .topTrailing) {
                if isHovering {
                    IconButton("Download picture", systemImage: "arrow.down.to.line", size: 26) {
                        SVGPicture.save(code)
                    }
                    .padding(3)
                    .background(.regularMaterial, in: Capsule())
                    .padding(8)
                    .transition(.opacity)
                }
            }
            .onHover { isHovering = $0 }
            .animation(.easeOut(duration: 0.12), value: isHovering)
            .contentShape(.rect)
            .onTapGesture(perform: open)
            .pointerStyle(.link)
            .contextMenu {
                Button("Open") { open() }
                Button("Download Picture…") { SVGPicture.save(code) }
            }
            .frame(maxWidth: .infinity, maxHeight: 480, alignment: .leading)
            .accessibilityElement()
            .accessibilityLabel("Picture")
            .accessibilityAddTraits(.isImage)
            .accessibilityAction { open() }
            .accessibilityAction(named: "Download") { SVGPicture.save(code) }
    }

    private func open() {
        showImage(ViewedImage(image: image, name: "Picture.svg") { SVGPicture.save(code) })
    }
}

/// SVG a model writes, shown as the picture it draws rather than as code.
enum SVGPicture {
    private static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 16
        return cache
    }()

    /// Whether a code block is a whole SVG document. Models label it svg, xml, html, or
    /// nothing at all.
    static func isSVG(_ code: String, language: String) -> Bool {
        guard ["svg", "xml", "html", "image/svg+xml", ""].contains(language.lowercased()) else {
            return false
        }

        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let opens = trimmed.hasPrefix("<svg") || (trimmed.hasPrefix("<?xml") && trimmed.contains("<svg"))
        return opens && trimmed.hasSuffix("</svg>")
    }

    /// Nil if macOS can't draw it.
    static func image(for code: String) -> NSImage? {
        let key = "\(code.count)-\(code.hashValue)" as NSString

        if let cached = images.object(forKey: key) {
            return cached
        }

        guard let image = NSImage(data: Data(code.utf8)), image.size.width > 0, image.size.height > 0 else {
            return nil
        }

        images.setObject(image, forKey: key)
        return image
    }

    /// The picture as a PNG at twice its size, so it stays sharp on a Retina screen.
    static func pngData(for code: String, scale: CGFloat = 2) -> Data? {
        guard let image = image(for: code) else {
            return nil
        }

        let size = image.size

        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int((size.width * scale).rounded()),
            pixelsHigh: Int((size.height * scale).rounded()),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            return nil
        }

        bitmap.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: CGRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:])
    }

    /// Saves a PNG, or the SVG itself if the name ends in .svg.
    static func save(_ code: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Picture.png"
        panel.allowedContentTypes = [.png, .svg]
        panel.canCreateDirectories = true

        panel.begin { response in
            guard response == .OK, let url = panel.url else {
                return
            }

            let data = url.pathExtension.lowercased() == "svg" ? Data(code.utf8) : pngData(for: code)

            do {
                guard let data else {
                    throw CocoaError(.fileWriteUnknown)
                }

                try data.write(to: url, options: .atomic)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }
}

/// Code with its keywords, strings, and comments styled. It uses weight and shades of gray
/// rather than colour, to match the rest of the app.
struct HighlightedCode: View {
    let code: String
    let language: String

    var body: some View {
        Text(Self.attributed(code, language: language))
            .font(.mayuCodeText)
            .lineSpacing(4)
            .textSelection(.enabled)
            .fixedSize()
    }

    private static func attributed(_ code: String, language: String) -> AttributedString {
        SyntaxHighlighter.tokens(in: code, language: language).reduce(into: AttributedString()) { result, token in
            var piece = AttributedString(token.text)

            switch token.kind {
            case .plain:
                break
            case .keyword:
                piece.font = .system(size: 12.5, weight: .bold, design: .monospaced)
            case .string:
                piece.foregroundColor = .secondary
            case .comment:
                piece.foregroundColor = .mayuTertiary
                piece.font = .system(size: 12.5, design: .monospaced).italic()
            }

            result += piece
        }
    }
}
