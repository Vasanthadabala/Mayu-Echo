import AppKit
import Foundation
import PDFKit
import Testing
@testable import Mayu_Echo

/// Documents the agent makes with `create_document`: PDF, Word, HTML and Markdown.
@MainActor
struct DocumentTests {
    private nonisolated static let rich = """
    # Project Summary

    NexScene is an **Android** app for discovering *movies* and `TV shows`. See [TMDB](https://www.themoviedb.org).

    ## Features

    - Discover featured picks
      - Filter by genre
    - Library with cloud sync
    1. Sign in
    2. Browse
    - [x] Offline mode
    - [ ] Widgets

    > Built with Jetpack Compose and Material 3.

    ## Tech stack

    | Layer | Library | Notes |
    | --- | --- | --- |
    | UI | Jetpack Compose | Material 3 |
    | Data | Room | Offline-first |
    | Network | Retrofit | TMDB API |

    ```kotlin
    fun greet(name: String) = "Hello, $name"
    ```

    ---

    Last paragraph of the summary.
    """

    private func request(_ content: String = rich, format: DocumentTools.Format = .pdf) -> DocumentTools.Request {
        DocumentTools.Request(title: "Project Summary", content: content, format: format)
    }

    // MARK: - The request

    @Test func readsTheRequest() throws {
        let parsed = try DocumentTools.parse(argumentsJSON: #"{"title": "Report", "content": "Hello"}"#).get()
        #expect(parsed == DocumentTools.Request(title: "Report", content: "Hello", format: .pdf))

        #expect(try DocumentTools.parse(argumentsJSON: #"{"content": "x", "format": "Word"}"#).get().format == .docx)
        #expect(try DocumentTools.parse(argumentsJSON: #"{"content": "x"}"#).get().title == "Document")
        #expect(DocumentTools.parse(argumentsJSON: #"{"title": "x"}"#) == .failure(.noContent))
        #expect(DocumentTools.parse(argumentsJSON: #"{"content": "x", "format": "pptx"}"#) == .failure(.unknownFormat("pptx")))
        #expect(DocumentTools.parse(argumentsJSON: "not json") == .failure(.unreadable))
    }

    @Test func namesTheFileSafely() {
        #expect(DocumentTools.fileName(for: "Q3 Report: Sales/Costs", format: .pdf) == "Q3 Report Sales Costs.pdf")
        #expect(DocumentTools.fileName(for: "  ", format: .docx) == "Document.docx")
        #expect(DocumentTools.fileName(for: String(repeating: "a", count: 200), format: .markdown).count == 83)
    }

    @Test func isOfferedInEveryMode() {
        #expect(DocumentTools.spec.name == DocumentTools.toolName)
        #expect(DocumentTools.spec.isReadOnly)
        #expect(DocumentTools.spec.schema["parameters"] != nil)
    }

    // MARK: - Formats

    @Test func makesAPDFWithAllOfTheContent() throws {
        let rendered = try DocumentRenderer.render(request())
        let pdf = try #require(PDFDocument(data: rendered.data))
        let text = try #require(pdf.string)

        #expect(rendered.pageCount == pdf.pageCount)
        #expect(text.contains("Project Summary"))
        #expect(text.contains("Jetpack Compose"))
        #expect(text.contains("Offline-first"))
        #expect(text.contains("Hello, $name"))
        #expect(text.contains("Last paragraph of the summary."))
        // The title isn't there twice.
        #expect(text.components(separatedBy: "Project Summary").count == 2)
    }

    @Test func breaksALongDocumentIntoPagesWithoutLosingText() throws {
        let long = (1...160).map { "Paragraph number \($0) has a few words to fill the line." }.joined(separator: "\n\n")
        let rendered = try DocumentRenderer.render(request(long))
        let pdf = try #require(PDFDocument(data: rendered.data))
        let text = try #require(pdf.string)

        #expect(pdf.pageCount > 3)
        #expect(text.contains("Paragraph number 1 "))
        #expect(text.contains("Paragraph number 80 "))
        #expect(text.contains("Paragraph number 160 "))
        // Each page is numbered.
        #expect(pdf.page(at: 1)?.string?.contains("2 / \(pdf.pageCount)") == true)
    }

    @Test func makesAWordDocument() throws {
        let rendered = try DocumentRenderer.render(request(format: .docx))

        // A .docx is a zip file.
        #expect(rendered.data.prefix(2) == Data("PK".utf8))

        let reopened = try NSAttributedString(
            data: rendered.data,
            options: [.documentType: NSAttributedString.DocumentType.officeOpenXML],
            documentAttributes: nil
        )
        #expect(reopened.string.contains("Project Summary"))
        #expect(reopened.string.contains("Jetpack Compose"))
    }

    @Test func makesAWebPage() throws {
        let html = String(decoding: try DocumentRenderer.render(request(format: .html)).data, as: UTF8.self)

        #expect(html.contains("<title>Project Summary</title>"))
        #expect(html.contains("<h2>Features</h2>"))
        #expect(html.contains("<table>") && html.contains("<th>Layer</th>"))
        #expect(html.contains("<strong>Android</strong>"))
        #expect(html.contains("<a href=\"https://www.themoviedb.org\">TMDB</a>"))
        #expect(html.contains("<blockquote>"))
        #expect(html.contains("checked"))

        let unsafe = String(decoding: try DocumentRenderer.render(request("<script>alert(1)</script>", format: .html)).data, as: UTF8.self)
        #expect(!unsafe.contains("<script>alert"))
    }

    @Test func makesMarkdownWithItsTitleOnce() throws {
        let markdown = String(decoding: try DocumentRenderer.render(request(format: .markdown)).data, as: UTF8.self)
        #expect(markdown.hasPrefix("# Project Summary\n"))
        #expect(markdown.components(separatedBy: "# Project Summary").count == 2)

        let untitled = String(decoding: try DocumentRenderer.render(request("Just text.", format: .markdown)).data, as: UTF8.self)
        #expect(untitled == "# Project Summary\n\nJust text.\n")
    }

    // MARK: - In the chat

    @Test func showsInsteadOfItsStep() {
        let call = ToolCallRequest(id: "d", name: DocumentTools.toolName, argumentsJSON: #"{"title": "Report", "content": "x"}"#)
        let document = MessageAttachment(kind: .document, name: "Report.pdf", mimeType: "application/pdf", data: Data([1]))
        let messages = [
            LLMMessage(role: .user, content: "Make a report"),
            LLMMessage(role: .assistant, content: "", toolCalls: [call]),
            LLMMessage(role: .tool, content: "Created", toolCallID: "d", toolName: DocumentTools.toolName, attachments: [document]),
            LLMMessage(role: .assistant, content: "Here it is.")
        ]
        let items = TranscriptBuilder.items(from: messages, isGenerating: false)

        #expect(items.count == 3)
        if case .images(let result, let prompt) = items[1] {
            #expect(result.attachments?.first?.kind == .document)
            #expect(prompt == nil)
        } else {
            Issue.record("Expected the document")
        }

        #expect(ChatOutput.outputs(in: messages).map(\.name) == ["Report.pdf"])
        #expect(ToolCallSummary(call: call).title == "Created Report.pdf")
        // It isn't sent back to the model.
        #expect(document.textContent == nil)
    }

    @Test func tellsTheModelWhatItMade() {
        let text = DocumentTools.resultText(fileName: "Report.pdf", format: .pdf, pageCount: 3, byteCount: 120_000)
        #expect(text.contains("“Report.pdf”"))
        #expect(text.contains("3 pages"))
        #expect(text.contains("Don't repeat its contents"))

        let made = ChatSessionViewModel.makeDocument(for: ToolCallRequest(id: "1", name: DocumentTools.toolName, argumentsJSON: ##"{"title": "Notes", "content": "# Hi"}"##))
        #expect(made.document?.name == "Notes.pdf")
        #expect(made.result.hasPrefix("Created “Notes.pdf”"))

        let failed = ChatSessionViewModel.makeDocument(for: ToolCallRequest(id: "2", name: DocumentTools.toolName, argumentsJSON: "{}"))
        #expect(failed.document == nil)
        #expect(failed.result.hasPrefix("Error:"))
    }
}
