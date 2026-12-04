import SwiftUI

struct CodeBlockView: View {
    let language: String
    let code: String
    /// False while the code is still being written. Styling waits until it's done, because
    /// redoing it for every new word is slow.
    var isComplete = true

    var body: some View {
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
