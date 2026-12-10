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

    /// Each chat only uses its own connection, never another one's key.
    @Test func onlyAChatsOwnConnectionDraws() {
        let openRouter = Self.config("https://openrouter.ai/api/v1")
        let openAI = Self.config(OpenAIModels.baseURL)
        let vertex = Self.config(GoogleAI.vertexBaseURL(project: "p", location: "global"), service: .vertexAI)
        let all = [openRouter, openAI, vertex]

        func draws(_ model: LLMModel) -> String? {
            ChatFeatures.choose(for: model, connections: all, isOnline: true, allowWebAccess: true).imageConnection?.id
        }

        #expect(draws(vertex.asLLMModel) == vertex.id)
        #expect(draws(openAI.asLLMModel) == openAI.id)
        // OpenRouter draws with its own key, through its image models.
        #expect(draws(openRouter.asLLMModel) == openRouter.id)
        // Anthropic can't draw, and doesn't borrow Vertex AI's or OpenAI's key.
        let anthropic = Self.config("https://api.anthropic.com/v1")
        let anthropicModel = anthropic.asLLMModel
        #expect(ChatFeatures.choose(for: anthropicModel, connections: all + [anthropic], isOnline: true, allowWebAccess: true).imageConnection == nil)
        // Nor does a model on this Mac.
        #expect(draws(LLMModel(id: "m", displayName: "MLX", provider: .mlx, repository: "m")) == nil)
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

    /// A drawn picture shows instead of the step that drew it. What drew it, and from what
    /// prompt, is under the picture.
    @Test func picturesShowInsteadOfTheStepThatDrewThem() {
        let call = ToolCallRequest(id: "c", name: ImageGeneration.toolName, argumentsJSON: #"{"prompt": "A fox"}"#)
        let picture = MessageAttachment(kind: .image, name: "Image 1.png", mimeType: "image/png", data: Data([1]))
        let messages = [
            LLMMessage(role: .user, content: "Draw a fox"),
            LLMMessage(role: .assistant, content: "", toolCalls: [call]),
            LLMMessage(role: .tool, content: "Drawn", toolCallID: "c", toolName: ImageGeneration.toolName, attachments: [picture]),
            LLMMessage(role: .assistant, content: "Here’s your fox.")
        ]
        let items = TranscriptBuilder.items(from: messages, isGenerating: false)

        #expect(items.map(Self.kind) == ["user", "images", "assistant"])
        if case .images(let result, let prompt) = items[1] {
            #expect(result.id == messages[2].id)
            #expect(prompt == "A fox")
        }
        #expect(ActivityGroup(id: "g", steps: [ActivityStep(call: call, result: messages[2])]).summary == "Drew 1 picture")
        #expect(ToolCallSummary(call: call).title == "Drew a picture of “A fox”")
    }

    /// While it's being drawn, or if it couldn't be, it's a step like any other.
    @Test func picturesBeingDrawnAreSteps() {
        let drawing = ToolCallRequest(id: "a", name: ImageGeneration.toolName, argumentsJSON: #"{"prompt": "A fox"}"#)
        let failing = ToolCallRequest(id: "b", name: ImageGeneration.toolName, argumentsJSON: #"{"prompt": "A cat"}"#)
        let messages = [
            LLMMessage(role: .user, content: "Draw two"),
            LLMMessage(role: .assistant, content: "", toolCalls: [drawing, failing]),
            LLMMessage(role: .tool, content: "Error: the image service is busy", toolCallID: "b", toolName: ImageGeneration.toolName)
        ]
        let items = TranscriptBuilder.items(from: messages, isGenerating: true)

        #expect(items.map(Self.kind) == ["user", "steps"])
        if case .activity(let group) = items[1] {
            #expect(group.steps.map(\.id) == ["a", "b"])
        }
    }

    private static func kind(_ item: TranscriptItem) -> String {
        switch item {
        case .message(let message): return message.role.rawValue
        case .activity: return "steps"
        case .images: return "images"
        case .terminal: return "terminal"
        }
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

struct PictureDraftAndRetryTests {
    /// Google's best image model sends drafts while it thinks. Showing them made one drawing
    /// look like two of the same picture.
    @Test func keepsOnlyTheFinishedPicture() throws {
        let draft = Data([1, 1, 1]).base64EncodedString()
        let final = Data([2, 2, 2]).base64EncodedString()
        let json = """
        {"candidates": [{"content": {"parts": [
            {"text": "Planning the shot", "thought": true},
            {"inlineData": {"mimeType": "image/png", "data": "\(draft)"}, "thought": true},
            {"inlineData": {"mimeType": "image/png", "data": "\(final)"}},
            {"text": "Here it is."}
        ]}}]}
        """

        let images = try ImageGeneration.parseGoogleImages(Data(json.utf8))
        #expect(images.count == 1)
        #expect(images.first?.data == Data([2, 2, 2]))

        // Only drafts came back: the last one is better than nothing.
        let onlyDrafts = #"{"candidates": [{"content": {"parts": [{"inlineData": {"mimeType": "image/png", "data": "\#(draft)"}, "thought": true}]}}]}"#
        #expect(try ImageGeneration.parseGoogleImages(Data(onlyDrafts.utf8)).count == 1)
    }

    /// "Resource exhausted" and other busy answers are tried again; other failures aren't.
    @Test func busyAnswersCanBeTriedAgain() throws {
        let url = try #require(URL(string: "https://example.com"))
        let limited = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "12"]))
        let refused = try #require(HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil))
        let body = #"{"error": {"message": "Resource exhausted."}}"#

        let busy = ImageGeneration.busyOrFailed(status: 429, body: body, response: limited) as? ImageGeneration.Busy
        #expect(busy?.retryAfter == 12)
        #expect(busy?.message == "Resource exhausted.")
        #expect(ImageGeneration.busyOrFailed(status: 400, body: body, response: refused) is LLMEngineError)
    }
}

struct OpenRouterPicturesTests {
    private let openRouter = APIProviderConfig(name: "OpenRouter", baseURL: "https://openrouter.ai/api/v1", format: .openAICompatible, modelID: "anthropic/claude")

    @Test func asksOpenRoutersImageAPIWithTheChatsOwnKey() throws {
        let source = MessageAttachment(kind: .image, name: "a.png", mimeType: "image/png", data: Data([1, 2, 3]))
        let request = try ImageGeneration.openRouterRequest(
            ImageGeneration.Request(prompt: "A bowl of oatmeal", aspectRatio: "16:9", sourceImage: source),
            model: "google/gemini-2.5-flash-image",
            config: openRouter,
            apiKey: "test-key"
        )

        #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/images")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")

        let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        #expect(body["model"] as? String == "google/gemini-2.5-flash-image")
        #expect(body["prompt"] as? String == "A bowl of oatmeal")
        #expect(body["aspect_ratio"] as? String == "16:9")
        #expect(body["response_format"] as? String == "b64_json")
        let reference = (body["input_references"] as? [[String: Any]])?.first?["image_url"] as? [String: Any]
        #expect(reference?["url"] as? String == "data:image/png;base64,AQID")
    }

    @Test func readsThePicture() async throws {
        let reply = #"{"created": 1, "data": [{"b64_json": "AQID", "media_type": "image/jpeg"}]}"#
        let images = try await ImageGeneration.parseOpenRouterImages(Data(reply.utf8))

        #expect(images.count == 1)
        #expect(images.first?.data == Data([1, 2, 3]))
        #expect(images.first?.mimeType == "image/jpeg")
        await #expect(throws: LLMEngineError.self) {
            try await ImageGeneration.parseOpenRouterImages(Data(#"{"data": []}"#.utf8))
        }
    }

    /// The chat model's choice is tried first. Others the connection offers are tried only if
    /// it isn't offered, and there's no list of names in the app to fall back on.
    @Test func triesTheChatModelsChoiceFirst() throws {
        let offered = ["black-forest-labs/flux.2-pro", "google/gemini-2.5-flash-image", "recraft/recraft-v4.1-flash-v2:free", "new/image-model"]

        #expect(try ImageGeneration.candidates(chosen: "google/gemini-2.5-flash-image", offered: offered)
            == ["google/gemini-2.5-flash-image", "black-forest-labs/flux.2-pro", "recraft/recraft-v4.1-flash-v2:free"])
        #expect(try ImageGeneration.candidates(chosen: "someone/new-model", offered: []) == ["someone/new-model"])
        #expect(throws: LLMEngineError.self) {
            try ImageGeneration.candidates(chosen: nil, offered: [])
        }
    }
}

struct GoogleImageModelsTests {
    /// Only Gemini's image models draw the way the app asks. Imagen and chat models are left out.
    @Test func knowsWhichModelsDraw() {
        #expect(GoogleAI.isGeminiImageModel("gemini-3-pro-image"))
        #expect(GoogleAI.isGeminiImageModel("gemini-9-ultra-image-preview"))
        #expect(!GoogleAI.isGeminiImageModel("imagen-4.0-generate-001"))
        #expect(!GoogleAI.isGeminiImageModel("gemini-3.5-flash"))
        #expect(ImageGeneration.isOpenAIImageModel("gpt-image-2"))
        #expect(!ImageGeneration.isOpenAIImageModel("gpt-5"))
    }

    @Test func readsTheImageModelsAConnectionLists() throws {
        let gemini = #"{"models": [{"name": "models/gemini-3.1-flash-image", "supportedGenerationMethods": ["generateContent"]}, {"name": "models/gemini-3.5-flash", "supportedGenerationMethods": ["generateContent"]}, {"name": "models/imagen-4.0-generate-001", "supportedGenerationMethods": ["predict"]}]}"#
        #expect(try GoogleAI.parseGeminiImageModels(Data(gemini.utf8)) == ["gemini-3.1-flash-image"])

        let vertex = #"{"publisherModels": [{"name": "publishers/google/models/gemini-3-pro-image"}, {"name": "publishers/google/models/gemini-3.5-flash"}, {"name": "publishers/google/models/gemini-3-pro-image"}]}"#
        #expect(try GoogleAI.parseVertexImageModels(Data(vertex.utf8)) == ["gemini-3-pro-image"])
    }
}

/// Intelligence decides how big and how carefully pictures are drawn, not only which model.
struct PictureSizeTests {
    @Test func intelligenceSetsTheSizeAndQuality() {
        let preferences = LLMGenerationOptions.Intelligence.allCases.map(ImageGeneration.Preference.init(intelligence:))
        #expect(preferences.map(\.resolution) == ["1K", "2K", "4K", "4K"])
        #expect(preferences.map(\.quality) == ["low", "medium", "high", "high"])
    }

    @Test func eachProviderIsAskedForTheSize() throws {
        let config = APIProviderConfig(name: "Gemini", baseURL: GoogleAI.geminiBaseURL, format: .openAICompatible, modelID: "gemini", service: .gemini)
        let best = ImageGeneration.Request(prompt: "Egg puff", aspectRatio: "4:3", preference: .best)

        let google = try ImageGeneration.googleRequest(best, model: "gemini-3.1-flash-image", config: config, credential: "k")
        let imageConfig = try #require(((try JSONSerialization.jsonObject(with: google.httpBody ?? Data()) as? [String: Any])?["generationConfig"] as? [String: Any])?["imageConfig"] as? [String: Any])
        #expect(imageConfig["imageSize"] as? String == "4K")
        #expect(imageConfig["aspectRatio"] as? String == "4:3")

        // Without a preference, the provider's own size is used.
        let plain = try ImageGeneration.googleRequest(ImageGeneration.Request(prompt: "Egg puff"), model: "m", config: config, credential: "k")
        let plainConfig = ((try JSONSerialization.jsonObject(with: plain.httpBody ?? Data()) as? [String: Any])?["generationConfig"] as? [String: Any])?["imageConfig"] as? [String: Any]
        #expect(plainConfig?["imageSize"] == nil)

        let openAIConfig = APIProviderConfig(name: "OpenAI", baseURL: OpenAIModels.baseURL, format: .openAICompatible, modelID: "gpt")
        let openAI = try ImageGeneration.openAIRequest(
            ImageGeneration.Request(prompt: "Egg puff", preference: .fastest), model: "gpt-image-1", config: openAIConfig, apiKey: "sk"
        )
        #expect((try JSONSerialization.jsonObject(with: openAI.httpBody ?? Data()) as? [String: Any])?["quality"] as? String == "low")

        let openRouterConfig = APIProviderConfig(name: "OpenRouter", baseURL: "https://openrouter.ai/api/v1", format: .openAICompatible, modelID: "a")
        let openRouter = try ImageGeneration.openRouterRequest(
            ImageGeneration.Request(prompt: "Egg puff", preference: .balanced), model: "google/gemini-3.1-flash-image", config: openRouterConfig, apiKey: "k"
        )
        let openRouterBody = try #require(try JSONSerialization.jsonObject(with: openRouter.httpBody ?? Data()) as? [String: Any])
        #expect(openRouterBody["resolution"] as? String == "2K")
        #expect(openRouterBody["quality"] as? String == "medium")
    }

    /// A model that turns down the size, as an older one can, still draws, at its own size.
    @Test func aModelThatCantDrawThatBigDrawsAtItsOwnSize() async throws {
        let url = URL(string: "https://example.com/draw")!
        var sent: [ImageGeneration.Preference?] = []

        let reply = try await ImageGeneration.reply(to: ImageGeneration.Request(prompt: "Egg puff", preference: .best)) { attempt in
            sent.append(attempt.preference)
            let status = attempt.preference == nil ? 200 : 400
            return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }

        #expect(reply.status == 200)
        #expect(sent == [.best, nil])

        // Other answers come straight back, and a request without a size isn't sent twice.
        var count = 0
        let refused = try await ImageGeneration.reply(to: ImageGeneration.Request(prompt: "Egg puff")) { _ in
            count += 1
            return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil)!)
        }

        #expect(refused.status == 400)
        #expect(count == 1)
    }
}

struct NewestImageModelsTests {
    /// Without release dates, as with Google's lists, the version in the name decides, not
    /// whether it says Pro or Flash.
    @Test func newerVersionsComeFirstWhateverTheirNames() {
        let google = ["gemini-3-pro-image-preview", "gemini-2.5-flash-image", "gemini-3.1-flash-image-preview", "gemini-3-pro-image-preview"]
            .map { ImageGeneration.OfferedModel(id: $0) }

        #expect(ImageGeneration.newestFirst(google) == ["gemini-3.1-flash-image-preview", "gemini-3-pro-image-preview", "gemini-2.5-flash-image"])
        // The three newest, one for each of Low, Medium and High. A preview and its finished
        // release count as one.
        let offered = ["gemini-3.1-flash-image-preview", "gemini-3.1-flash-image", "gemini-3-pro-image", "gemini-2.5-flash-image", "gemini-2.0-flash-image"]
        #expect(ImageGeneration.newestModels(of: offered) == ["gemini-3.1-flash-image-preview", "gemini-3.1-flash-image", "gemini-3-pro-image", "gemini-2.5-flash-image"])
        #expect(ImageGeneration.newestModels(of: ["new-image-model", "other"]) == ["new-image-model", "other"])
        #expect(ImageGeneration.baseName(of: "gemini-2.5-flash-image-preview-09-2025") == "gemini-2.5-flash-image")
        #expect(ImageGeneration.baseName(of: "gpt-image-1-2025-04-15") == "gpt-image-1")
        #expect(ImageGeneration.baseName(of: "gpt-image-1") == "gpt-image-1")
        #expect(ImageGeneration.version(of: "google/gemini-3.1-flash-image") == [3, 1])
        #expect(ImageGeneration.version(of: "gpt-image-1-2025-04-15") == [1])
    }

    /// When the connection dates every model, as OpenAI's does, the dates decide.
    @Test func releaseDatesDecideWhenEveryModelHasOne() {
        // dall-e-3's number is higher, but gpt-image-1 came out later.
        let openAI = [
            ImageGeneration.OfferedModel(id: "dall-e-3", released: Date(timeIntervalSince1970: 1_698_000_000)),
            ImageGeneration.OfferedModel(id: "gpt-image-1", released: Date(timeIntervalSince1970: 1_745_000_000))
        ]

        #expect(ImageGeneration.newestFirst(openAI) == ["gpt-image-1", "dall-e-3"])
        #expect(ImageGeneration.releaseDate(in: ["id": "gpt-image-1", "created": 1_745_000_000]) == Date(timeIntervalSince1970: 1_745_000_000))
        #expect(ImageGeneration.releaseDate(in: ["id": "gpt-image-1"]) == nil)
    }
}

struct ChatModelChoosesTheImageModelTests {
    /// The chat model sees the connection's image models and picks one for each picture.
    @Test func theChatModelIsToldWhichImageModelsItCanUse() {
        let text = ImageGeneration.instructions(models: ["gemini-3.1-flash-image", "gemini-3-pro-image", "gemini-2.5-flash-image", "gemini-2.0-flash-image"])

        // Newest first, with the three newest marked: the choice is among them.
        #expect(text.contains("newest first:\n- gemini-3.1-flash-image (newest)\n- gemini-3-pro-image (newest)\n- gemini-2.5-flash-image (newest)\n- gemini-2.0-flash-image\n"))
        #expect(text.contains("Choose from the newest models, marked (newest)"))
        #expect(text.contains("Set the model argument on every call"))
        #expect(text.contains("name a model"))

        // Intelligence still says what's wanted, but the chat model decides which model that is:
        // the cheapest and fastest at Low, better quality at a good speed at Medium, and the best
        // at High and Max.
        #expect(LLMGenerationOptions.Intelligence.allCases.map(ImageGeneration.Preference.init(intelligence:)) == [.fastest, .balanced, .best, .best])
        #expect(ImageGeneration.instructions(models: ["a", "b"], preference: .fastest).contains("of the newest models, choose the one that costs least and draws fastest"))
        #expect(ImageGeneration.instructions(models: ["a", "b"], preference: .balanced).contains("of the newest models, choose the one with better quality that's still quick"))
        #expect(ImageGeneration.instructions(models: ["a", "b"], preference: .best).contains("of the newest models, choose the one with the best quality"))
        // Without a list, it still chooses one itself, the newest it knows.
        #expect(ImageGeneration.instructions(models: []).contains("Set the model argument to the image model to draw with"))
        #expect(ImageGeneration.instructions(models: []).contains("Choose from the newest image models you know it offers"))

        let parameters = ImageGeneration.schema["parameters"] as? [String: Any]
        #expect((parameters?["properties"] as? [String: Any])?["model"] != nil)
        #expect((parameters?["required"] as? [String])?.contains("model") == true)
    }

    @Test func readsTheChosenModel() {
        #expect(ImageGeneration.Request(argumentsJSON: #"{"prompt": "Pancakes", "model": "gemini-3-pro-image"}"#)?.model == "gemini-3-pro-image")
        #expect(ImageGeneration.Request(argumentsJSON: #"{"prompt": "Pancakes", "model": " "}"#)?.model == nil)
        #expect(ImageGeneration.Request(argumentsJSON: #"{"prompt": "Pancakes"}"#)?.model == nil)
    }

}

struct WhichModelDrewTests {
    /// The chat shows which image model drew each picture, and the chat model is told too.
    @Test func theResultNamesTheModel() {
        let drawing = ImageGeneration.Drawing(images: [], model: "gemini-3-pro-image")
        let text = ImageGeneration.resultText(for: drawing, request: ImageGeneration.Request(prompt: "Pancakes"))

        #expect(text.hasPrefix("Drawn with gemini-3-pro-image. The image model drew"))
        #expect(text.contains("say Gemini 3 Pro Image"))
        #expect(ImageGeneration.model(inResult: text) == "gemini-3-pro-image")
        // Pictures from before this was recorded don't name one.
        #expect(ImageGeneration.model(inResult: "The image model drew the picture (1:1).") == nil)
    }

    @Test func modelNamesReadNaturally() {
        #expect(ImageGeneration.displayName(of: "gemini-3-pro-image") == "Gemini 3 Pro Image")
        #expect(ImageGeneration.displayName(of: "google/gemini-2.5-flash-image") == "Gemini 2.5 Flash Image")
        #expect(ImageGeneration.displayName(of: "gpt-image-2") == "GPT Image 2")
        #expect(ImageGeneration.displayName(of: "black-forest-labs/flux.2-pro") == "Flux.2 Pro")
    }

    @Test func theStepNamesTheChosenThenTheRealModel() {
        let call = ToolCallRequest(id: "1", name: ImageGeneration.toolName, argumentsJSON: #"{"prompt": "Pancakes", "model": "gemini-3.1-flash-image"}"#)
        #expect(ToolCallSummary(call: call).activeTitle == "Drawing a picture with Gemini 3.1 Flash Image of “Pancakes”…")

        // It fell back to another model, and the finished step says so.
        let result = LLMMessage(role: .tool, content: ImageGeneration.resultText(
            for: ImageGeneration.Drawing(images: [], model: "gemini-3-pro-image"),
            request: ImageGeneration.Request(prompt: "Pancakes")
        ), toolCallID: "1")
        #expect(ToolCallSummary.drawnTitle(call: call, result: result) == "Drew a picture with Gemini 3 Pro Image of “Pancakes”")
    }
}
