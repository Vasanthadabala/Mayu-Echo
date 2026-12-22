import SwiftUI
import UniformTypeIdentifiers

struct CodeBlockView: View {
    let language: String
    let code: String
    /// False while the code is still being written. Styling waits until it's done, because
    /// redoing it for every new word is slow.
    var isComplete = true

    var body: some View {
        if isComplete, SVGPicture.isSVG(code, language: language), let picture = SVGPicture.image(for: code) {
            SVGPictureView(image: picture, code: code)
        } else if !isComplete, SVGPicture.isBeingWritten(code, language: language) {
            // Half an SVG can't be drawn, and its code is no use to look at, so while it's
            // written the picture's place says it's being drawn.
            SVGDrawingPlaceholder(aspectRatio: SVGPicture.aspectRatio(of: code) ?? 4 / 3)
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
            .animation(.mayuQuick, value: isHovering)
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

/// Where an SVG picture will be, while the model is still writing it.
private struct SVGDrawingPlaceholder: View {
    let aspectRatio: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = -1

    var body: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color.mayuFill)
            .overlay {
                // A soft light passes over it, like a picture coming into view.
                if !reduceMotion {
                    GeometryReader { proxy in
                        LinearGradient(
                            colors: [.clear, Color.mayuFillStrong, .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: proxy.size.width * 0.6)
                        .offset(x: phase * proxy.size.width * 1.3)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
            .overlay {
                HStack(spacing: 8) {
                    InlineSpinner()
                    Text("Drawing an illustration…")
                        .font(.system(size: 13))
                        .foregroundStyle(Color.mayuSecondary)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.mayuHairline)
            }
            .aspectRatio(aspectRatio, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: 480, alignment: .leading)
            .onAppear {
                withAnimation(.linear(duration: 1.6).repeatForever(autoreverses: false)) {
                    phase = 1
                }
            }
            .accessibilityElement()
            .accessibilityLabel("Drawing an illustration")
    }
}

/// SVG a model writes, shown as the picture it draws rather than as code.
enum SVGPicture {
    /// Whether a code block that's still being written is going to be an SVG picture. A block
    /// labelled svg counts from its first line; others once they start with an svg tag.
    static func isBeingWritten(_ code: String, language: String) -> Bool {
        let label = language.lowercased()

        guard ["svg", "xml", "html", "image/svg+xml", ""].contains(label) else {
            return false
        }

        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.hasPrefix("<svg") || (trimmed.hasPrefix("<?xml") && trimmed.contains("<svg")) {
            return true
        }

        let isLabelledSVG = label == "svg" || label == "image/svg+xml"
        return isLabelledSVG && (trimmed.isEmpty || "<svg".hasPrefix(trimmed) || trimmed.hasPrefix("<?xml") || trimmed.hasPrefix("<!--"))
    }

    /// The picture's shape, from its viewBox or its width and height, so the space it'll take
    /// is kept while it's drawn. Nil if it doesn't say yet.
    static func aspectRatio(of code: String) -> CGFloat? {
        guard let tag = code.firstMatch(of: #/<svg\b[^>]*>/#).map({ String($0.0) }) else {
            return nil
        }

        func number(_ text: Substring) -> CGFloat? {
            Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "px", with: "")).map { CGFloat($0) }
        }

        if let viewBox = tag.firstMatch(of: #/viewBox\s*=\s*"([^"]+)"/#) {
            let values = viewBox.1.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap(number)

            if values.count == 4, values[2] > 0, values[3] > 0 {
                return values[2] / values[3]
            }
        }

        if let width = tag.firstMatch(of: #/\bwidth\s*=\s*"([0-9.]+)(px)?"/#).flatMap({ number($0.1) }),
           let height = tag.firstMatch(of: #/\bheight\s*=\s*"([0-9.]+)(px)?"/#).flatMap({ number($0.1) }),
           width > 0, height > 0 {
            return width / height
        }

        return nil
    }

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

    private final class Styled {
        let text: AttributedString

        init(_ text: AttributedString) {
            self.text = text
        }
    }

    /// Styled code by language and text. While a reply streams it's re-read on every token,
    /// and each block that's already finished would be styled again each time.
    private static let cache: NSCache<NSString, Styled> = {
        let cache = NSCache<NSString, Styled>()
        cache.totalCostLimit = 4_000_000
        return cache
    }()

    private static func attributed(_ code: String, language: String) -> AttributedString {
        // Nothing to style, which includes code still being written. Keeping every version of
        // that pushed the finished blocks out, and they were styled again on each update.
        guard !language.isEmpty else {
            return AttributedString(code)
        }

        let key = "\(language)\u{1}\(code)" as NSString

        if let styled = cache.object(forKey: key) {
            return styled.text
        }

        let text = styled(code, language: language)
        cache.setObject(Styled(text), forKey: key, cost: code.utf16.count)
        return text
    }

    /// A diff's lines in the colours for added and removed, the one place in code where
    /// colour means something.
    static func styledDiff(_ code: String) -> AttributedString {
        let lines = code.components(separatedBy: "\n")

        return lines.enumerated().reduce(into: AttributedString()) { result, line in
            var piece = AttributedString(line.element + (line.offset < lines.count - 1 ? "\n" : ""))

            if line.element.hasPrefix("+++") || line.element.hasPrefix("---") || line.element.hasPrefix("diff ")
                || line.element.hasPrefix("index ") {
                piece.foregroundColor = .mayuSecondary
            } else if line.element.hasPrefix("@@") {
                piece.foregroundColor = .mayuTertiary
            } else if line.element.hasPrefix("+") {
                piece.foregroundColor = .mayuAdded
            } else if line.element.hasPrefix("-") {
                piece.foregroundColor = .mayuRemoved
            }

            result += piece
        }
    }

    private static func styled(_ code: String, language: String) -> AttributedString {
        if ["diff", "patch"].contains(language.lowercased()) {
            return styledDiff(code)
        }

        return SyntaxHighlighter.tokens(in: code, language: language).reduce(into: AttributedString()) { result, token in
            var piece = AttributedString(token.text)

            switch token.kind {
            case .plain:
                break
            case .keyword:
                piece.font = .system(size: 12.5, weight: .bold, design: .monospaced)
            case .string:
                piece.foregroundColor = .mayuSecondary
            case .comment:
                piece.foregroundColor = .mayuTertiary
                piece.font = .system(size: 12.5, design: .monospaced).italic()
            }

            result += piece
        }
    }
}
