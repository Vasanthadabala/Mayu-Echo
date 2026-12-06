import AppKit
import Foundation
import Testing
@testable import Mayu_Echo

struct ImageGenerationTests {
    // MARK: - The tool call

    @Test func readsWhatTheModelAskedFor() throws {
        let request = try #require(ImageGeneration.Request(
            argumentsJSON: #"{"prompt": " A gold film strip ", "aspect_ratio": "16:9", "edit_last_image": true}"#
        ))
        #expect(request.prompt == "A gold film strip")
        #expect(request.aspectRatio == "16:9")
        #expect(request.editsLastImage)

        // A shape the image models don't take falls back to a square.
        #expect(ImageGeneration.Request(argumentsJSON: #"{"prompt": "x", "aspect_ratio": "7:5"}"#)?.aspectRatio == "1:1")
        #expect(ImageGeneration.Request(argumentsJSON: #"{"prompt": "  "}"#) == nil)
        #expect(ImageGeneration.Request(argumentsJSON: "not json") == nil)
    }

    @Test func choosesWhichConnectionDraws() {
        let openRouter = Self.config("https://openrouter.ai/api/v1")
        let openAI = Self.config(OpenAIModels.baseURL)
        let vertex = Self.config(GoogleAI.vertexBaseURL(project: "p", location: "global"), service: .vertexAI)
        let all = [openRouter, openAI, vertex]

        // Google first, because its image models are what Gemini's app uses, then OpenAI.
        #expect(ImageGeneration.connection(in: all)?.id == vertex.id)
        #expect(ImageGeneration.connection(in: [openRouter, openAI])?.id == openAI.id)
        #expect(ImageGeneration.connection(in: [openRouter]) == nil)
    }

    @Test func qualityFollowsIntelligence() {
        let qualities = LLMGenerationOptions.Intelligence.allCases.map(ImageGeneration.Quality.init(intelligence:))
        #expect(qualities == [.fast, .fast, .best, .best])
    }

    // MARK: - Google

    @Test func googlePicturesGoWhereEachKindOfKeyWorks() throws {
        let request = ImageGeneration.Request(prompt: "A fox", aspectRatio: "16:9")

        var vertexKey = Self.config(GoogleAI.vertexBaseURL(project: "p", location: "global"), service: .vertexAI)
        vertexKey.googleCloudAuth = .apiKey
        let withKey = try ImageGeneration.googleRequest(request, model: "gemini-3.1-flash-image", config: vertexKey, credential: "AQ.key")
        #expect(withKey.url?.absoluteString == "https://aiplatform.googleapis.com/v1/publishers/google/models/gemini-3.1-flash-image:generateContent")
        #expect(withKey.value(forHTTPHeaderField: "x-goog-api-key") == "AQ.key")
        #expect(withKey.value(forHTTPHeaderField: "Authorization") == nil)

        var serviceAccount = Self.config(GoogleAI.vertexBaseURL(project: "p", location: "us-central1"), service: .vertexAI)
        serviceAccount.googleCloudProject = "p"
        serviceAccount.googleCloudLocation = "us-central1"
        let withToken = try ImageGeneration.googleRequest(request, model: "gemini-3-pro-image", config: serviceAccount, credential: "ya29.token")
        #expect(withToken.url?.absoluteString == "https://us-central1-aiplatform.googleapis.com/v1/projects/p/locations/us-central1/publishers/google/models/gemini-3-pro-image:generateContent")
        #expect(withToken.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.token")

        let gemini = Self.config(GoogleAI.geminiBaseURL, service: .gemini)
        let withGeminiKey = try ImageGeneration.googleRequest(request, model: "gemini-3.1-flash-image", config: gemini, credential: "AIza")
        #expect(withGeminiKey.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.1-flash-image:generateContent")
        #expect(withGeminiKey.value(forHTTPHeaderField: "x-goog-api-key") == "AIza")
    }

    @Test func asksGoogleForAPictureOfTheRightShape() throws {
        let source = MessageAttachment(kind: .image, name: "a.png", mimeType: "image/png", data: Data([1, 2, 3]))
        let request = ImageGeneration.Request(prompt: "Make it blue", aspectRatio: "9:16", sourceImage: source)
        let urlRequest = try ImageGeneration.googleRequest(
            request, model: "m", config: Self.config(GoogleAI.geminiBaseURL, service: .gemini), credential: "k"
        )
        let bodyData = try #require(urlRequest.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        let config = try #require(body["generationConfig"] as? [String: Any])
        #expect(config["responseModalities"] as? [String] == ["TEXT", "IMAGE"])
        #expect((config["imageConfig"] as? [String: Any])?["aspectRatio"] as? String == "9:16")

        let parts = try #require(((body["contents"] as? [[String: Any]])?.first?["parts"]) as? [[String: Any]])
        #expect(parts.first?["text"] as? String == "Make it blue")
        // The picture to change goes with the prompt.
        let inline = try #require(parts.last?["inlineData"] as? [String: Any])
        #expect(inline["data"] as? String == Data([1, 2, 3]).base64EncodedString())
    }

    @Test func readsTheGooglePicture() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let json = """
        {"candidates": [{"content": {"parts": [
          {"text": "Here you go"},
          {"inlineData": {"mimeType": "image/png", "data": "\(png.base64EncodedString())"}, "thoughtSignature": "s"}
        ]}, "finishReason": "STOP"}]}
        """
        let images = try ImageGeneration.parseGoogleImages(Data(json.utf8))
        #expect(images.count == 1)
        #expect(images.first?.kind == .image)
        #expect(images.first?.data == png)
        #expect(images.first?.name.hasSuffix(".png") == true)
    }

    @Test func saysWhyGoogleDidNotDraw() {
        let blocked = #"{"candidates": [{"content": {"parts": []}, "finishReason": "IMAGE_SAFETY"}]}"#

        do {
            _ = try ImageGeneration.parseGoogleImages(Data(blocked.utf8))
            Issue.record("Expected an error")
        } catch {
            #expect(error.localizedDescription.contains("IMAGE_SAFETY"))
        }
    }

    @Test func triesGooglesModelsInTheOrderAsked() {
        #expect(ImageGeneration.googleModels(quality: .fast).first == "gemini-3.1-flash-image")
        #expect(ImageGeneration.googleModels(quality: .best).first == "gemini-3-pro-image")
        #expect(Set(ImageGeneration.googleModels(quality: .fast)) == Set(ImageGeneration.googleModels(quality: .best)))
    }

    // MARK: - OpenAI

    @Test func asksOpenAIForAPicture() throws {
        #expect(ImageGeneration.openAISize(for: "16:9") == "1536x1024")
        #expect(ImageGeneration.openAISize(for: "9:16") == "1024x1536")
        #expect(ImageGeneration.openAISize(for: "1:1") == "1024x1024")

        let openAI = Self.config(OpenAIModels.baseURL)
        let request = try ImageGeneration.openAIRequest(
            ImageGeneration.Request(prompt: "A fox", aspectRatio: "16:9"), model: "gpt-image-1", config: openAI, apiKey: "sk"
        )
        #expect(request.url?.absoluteString == "https://api.openai.com/v1/images/generations")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk")
        let bodyData = try #require(request.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect(body["model"] as? String == "gpt-image-1")
        #expect(body["size"] as? String == "1536x1024")
        #expect(body["n"] as? Int == 1)

        let source = MessageAttachment(kind: .image, name: "a.png", mimeType: "image/png", data: Data([9]))
        let edit = try ImageGeneration.openAIRequest(
            ImageGeneration.Request(prompt: "Bluer", sourceImage: source), model: "gpt-image-1", config: openAI, apiKey: "sk"
        )
        #expect(edit.url?.path == "/v1/images/edits")
        #expect(edit.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
        let form = String(decoding: try #require(edit.httpBody), as: UTF8.self)
        #expect(form.contains(#"name="image"; filename="a.png""#))
        #expect(form.contains("Bluer"))

        let images = try ImageGeneration.parseOpenAIImages(Data(#"{"data": [{"b64_json": "AQID"}]}"#.utf8))
        #expect(images.first?.data == Data([1, 2, 3]))
    }

    // MARK: - Offering the tool

    @Test func theToolIsOfferedOnlyWhenSomethingCanDraw() {
        func names(_ schemas: [[String: Any]]) -> [String] {
            schemas.compactMap { ($0["function"] as? [String: Any])?["name"] as? String ?? $0["name"] as? String }
        }

        #expect(names(ProjectAgentTools.toolSchemas(for: .none, images: true)) == [ImageGeneration.toolName])
        #expect(!names(ProjectAgentTools.toolSchemas(for: .readOnly)).contains(ImageGeneration.toolName))
        #expect(names(ProjectAgentTools.toolSchemas(for: .readOnly, images: true)).contains(ImageGeneration.toolName))
        #expect(names(ProjectAgentTools.anthropicToolSchemas(for: .none, images: true)) == [ImageGeneration.toolName])
        #expect(names(ProjectAgentTools.responsesToolSchemas(for: .none, images: true)) == [ImageGeneration.toolName])
    }

    @Test func plainChatsOfferTheToolToAPIModels() {
        func payload(images: Bool) -> [String: Any] {
            var options = LLMGenerationOptions()
            options.canGenerateImages = images
            return RemoteChatRequest(
                config: Self.config("https://api.example.com/v1"),
                apiKey: "k",
                messages: [LLMMessage(role: .user, content: "Draw a fox")],
                options: options,
                toolAccess: .none
            ).payload(adjustments: [])
        }

        #expect(payload(images: false)["tools"] == nil)
        let tools = payload(images: true)["tools"] as? [[String: Any]]
        #expect((tools?.first?["function"] as? [String: Any])?["name"] as? String == ImageGeneration.toolName)
    }

    @Test func modelsOnThisMacCanAskForPicturesToo() throws {
        let instructions = LocalToolProtocol.systemInstructions(for: .none, images: true)
        #expect(instructions.contains("generate_image"))
        #expect(!instructions.contains("search_files"))
        #expect(!LocalToolProtocol.systemInstructions(for: .readOnly).contains("generate_image"))

        let reply = "Sure.\n\n```tool_call\n{\"name\": \"generate_image\", \"arguments\": {\"prompt\": \"A fox\"}}\n```"
        let parsed = try #require(LocalToolProtocol.parseToolCalls(in: reply))
        #expect(parsed.calls.map(\.name) == [ImageGeneration.toolName])
    }

    @Test func whetherPicturesCanBeDrawnIsNotSaved() throws {
        var options = LLMGenerationOptions()
        options.canGenerateImages = true
        let data = try JSONEncoder().encode(options)
        #expect(!String(decoding: data, as: UTF8.self).contains("canGenerateImages"))
        #expect(try JSONDecoder().decode(LLMGenerationOptions.self, from: data).canGenerateImages == false)
    }

    @Test func theModelIsToldHowToDraw() {
        #expect(PromptInstructions(canGenerateImages: true).promptSection.contains("generate_image"))
        #expect(!PromptInstructions().promptSection.contains("generate_image"))
    }

    // MARK: - In the chat

    @Test func picturesAppearUnderTheStepThatDrewThem() {
        let call = ToolCallRequest(id: "c", name: ImageGeneration.toolName, argumentsJSON: #"{"prompt": "A fox"}"#)
        let picture = MessageAttachment(kind: .image, name: "Image 1.png", mimeType: "image/png", data: Data([1]))
        let messages = [
            LLMMessage(role: .user, content: "Draw a fox"),
            LLMMessage(role: .assistant, content: "", toolCalls: [call]),
            LLMMessage(role: .tool, content: "Drawn", toolCallID: "c", toolName: ImageGeneration.toolName, attachments: [picture]),
            LLMMessage(role: .assistant, content: "Here’s your fox.")
        ]

        let kinds = TranscriptBuilder.items(from: messages, isGenerating: false).map { item -> String in
            switch item {
            case .message(let message): return message.role.rawValue
            case .activity: return "steps"
            case .images: return "images"
            case .terminal: return "terminal"
            }
        }
        #expect(kinds == ["user", "steps", "images", "assistant"])
        #expect(ActivityGroup(id: "g", steps: [ActivityStep(call: call, result: messages[2])]).summary == "Drew 1 picture")
        #expect(ToolCallSummary(call: call).title == "Drew a picture of “A fox”")
    }

    /// They stay in the chat, but aren't sent, so they don't count as images the user attached.
    @Test func drawnPicturesAreNotSentBack() {
        let picture = MessageAttachment(kind: .image, name: "Image 1.png", mimeType: "image/png", data: Data(count: 400_000))
        let result = LLMMessage(role: .tool, content: "Drawn", toolCallID: "c", attachments: [picture])

        #expect(ConversationHistory.estimatedTokens(in: result) == ConversationHistory.estimatedTokens(in: "Drawn"))
        #expect(ConversationHistory.replacingImages(in: [result]).first?.attachments?.count == 1)

        let request = RemoteChatRequest(
            config: Self.config("https://api.example.com/v1"), apiKey: "k", messages: [result],
            options: LLMGenerationOptions(), toolAccess: .none
        )
        #expect(!request.hasImages)
    }

    // MARK: - SVG

    @MainActor
    @Test func svgCodeIsDrawnAsAPicture() throws {
        let svg = ##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 100"><rect width="200" height="100" fill="#0B0A08"/></svg>"##

        #expect(SVGPicture.isSVG(svg, language: "xml"))
        #expect(SVGPicture.isSVG("\n" + svg + "\n", language: ""))
        #expect(SVGPicture.isSVG("<?xml version=\"1.0\"?>\n" + svg, language: "svg"))
        // Not while it's half written, and not in another language's code.
        #expect(!SVGPicture.isSVG(String(svg.dropLast(6)), language: "xml"))
        #expect(!SVGPicture.isSVG(svg, language: "swift"))

        #expect(SVGPicture.image(for: svg)?.size == CGSize(width: 200, height: 100))

        // Downloads are PNGs at twice the size, so they stay sharp.
        let png = try #require(SVGPicture.pngData(for: svg))
        let bitmap = try #require(NSBitmapImageRep(data: png))
        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        #expect(bitmap.pixelsWide == 400 && bitmap.pixelsHigh == 200)
    }

    // MARK: - Helpers

    private static func config(_ baseURL: String, service: APIService? = nil) -> APIProviderConfig {
        APIProviderConfig(name: baseURL, baseURL: baseURL, format: .openAICompatible, modelID: "m", service: service)
    }
}
