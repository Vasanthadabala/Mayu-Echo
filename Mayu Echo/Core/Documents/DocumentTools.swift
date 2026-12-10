import Foundation

/// The agent making a finished document, like a report or a guide, as a PDF, a Word file, a
/// web page or Markdown. It writes Markdown and the app lays it out, so every model can make one.
/// The document shows in the chat to open or save. It isn't put in the project, so it works in
/// any chat and any mode.
nonisolated enum DocumentTools {
    static let toolName = "create_document"

    enum Format: String, CaseIterable, Sendable {
        case pdf
        case docx
        case html
        case markdown = "md"

        /// What a request calls it: "pdf", "word", "docx", "html", "markdown", "md".
        init?(name: String) {
            switch name.lowercased().trimmingCharacters(in: .whitespaces) {
            case "pdf": self = .pdf
            case "docx", "word", "doc": self = .docx
            case "html", "web", "htm": self = .html
            case "md", "markdown": self = .markdown
            default: return nil
            }
        }

        var label: String {
            switch self {
            case .pdf: return "PDF"
            case .docx: return "Word"
            case .html: return "HTML"
            case .markdown: return "Markdown"
            }
        }

        var fileExtension: String {
            rawValue
        }

        var mimeType: String {
            switch self {
            case .pdf: return "application/pdf"
            case .docx: return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
            case .html: return "text/html"
            case .markdown: return "text/markdown"
            }
        }
    }

    struct Request: Equatable, Sendable {
        let title: String
        let content: String
        let format: Format
    }

    /// More than this is more than any document needs, and would be slow to lay out.
    static let maximumLength = 400_000

    static let schema: [String: Any] = [
        "name": toolName,
        "description": """
        Make a finished, well-designed document for the user: a report, summary, guide, plan, \
        resume, letter or anything else they'd want as a file. Write the content in Markdown and \
        the app lays it out with proper typography: headings, paragraphs, bold and italic, links, \
        bulleted, numbered and task lists, tables, quotes, code blocks and horizontal rules. Make \
        it rich and complete: start with a short overview, organize it with headings, and use \
        tables and lists where they help. The user sees it in the chat and can open or save it. \
        Use this whenever they ask for a PDF, a Word document or a document to share, rather \
        than putting the content in your reply.
        """,
        "parameters": [
            "type": "object",
            "properties": [
                "title": ["type": "string", "description": "The document's title. It also names the file."],
                "content": ["type": "string", "description": "The whole document in Markdown, without the title."],
                "format": [
                    "type": "string",
                    "enum": ["pdf", "docx", "html", "md"],
                    "description": "pdf unless the user asks for Word (docx), a web page (html) or Markdown (md)."
                ]
            ],
            "required": ["title", "content"]
        ]
    ]

    static let textDescription = #"{"title": "<title>", "content": "<the document in Markdown>", "format": "pdf"} — makes a well-designed document (pdf, docx, html or md) for the user to open or save."#

    /// Offered like a tool from outside the project, so every engine and tool format carries it.
    static let spec: ExternalToolSpec = {
        let parameters = schema["parameters"] ?? [String: Any]()
        let json = (try? JSONSerialization.data(withJSONObject: parameters)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"

        return ExternalToolSpec(
            name: toolName,
            description: schema["description"] as? String ?? "",
            inputSchemaJSON: json,
            // It doesn't change the project, so Ask and Plan can make documents too.
            isReadOnly: true,
            serverID: "",
            serverName: "",
            toolName: toolName
        )
    }()

    /// The request in a call, or why it can't be made.
    static func parse(argumentsJSON: String) -> Result<Request, ParseError> {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any] else {
            return .failure(.unreadable)
        }

        let content = (object["content"] as? String ?? object["markdown"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !content.isEmpty else {
            return .failure(.noContent)
        }

        guard content.count <= maximumLength else {
            return .failure(.tooLong)
        }

        let format: Format

        if let name = object["format"] as? String, !name.isEmpty {
            guard let named = Format(name: name) else {
                return .failure(.unknownFormat(name))
            }

            format = named
        } else {
            format = .pdf
        }

        let title = (object["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        return .success(Request(
            title: title?.isEmpty == false ? title! : "Document",
            content: content,
            format: format
        ))
    }

    enum ParseError: Error, Equatable {
        case unreadable
        case noContent
        case tooLong
        case unknownFormat(String)

        /// What the model is told.
        var message: String {
            switch self {
            case .unreadable:
                return "Error: '\(toolName)' needs JSON arguments with a 'title' and the 'content' in Markdown."
            case .noContent:
                return "Error: '\(toolName)' needs the document's 'content', in Markdown."
            case .tooLong:
                return "Error: that document is too long. Keep it under \(maximumLength.formatted()) characters."
            case .unknownFormat(let name):
                return "Error: '\(name)' isn't a format \(toolName) makes. Use pdf, docx, html or md."
            }
        }
    }

    /// "Project Summary.pdf", safe as a file name.
    static func fileName(for title: String, format: Format) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        let cleaned = title.components(separatedBy: forbidden).joined(separator: " ")
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
        let stem = String((cleaned.isEmpty ? "Document" : cleaned).prefix(80))
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))

        return "\(stem.isEmpty ? "Document" : stem).\(format.fileExtension)"
    }

    /// What the model is told once the document is made.
    static func resultText(fileName: String, format: Format, pageCount: Int?, byteCount: Int) -> String {
        let pages = pageCount.map { $0 == 1 ? ", 1 page" : ", \($0) pages" } ?? ""
        let size = Int64(byteCount).formatted(ByteCountFormatStyle(style: .file))

        return "Created “\(fileName)” (\(format.label)\(pages), \(size)). The user can see it in the chat now, and open or save it from there. Don't repeat its contents in your reply. Add at most a short sentence about it."
    }
}
