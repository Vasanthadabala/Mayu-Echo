import Foundation
import ImageIO

/// Pictures drawn by an image model when the chat model calls `generate_image`: the
/// chat model writes a prompt, the image model
/// draws it, and the picture appears in the chat.
///
/// They're drawn through one of the user's connections: Google's Gemini image models (with
/// a Gemini API key, or on Vertex AI), or OpenAI's image models.
nonisolated enum ImageGeneration {
    static let toolName = "generate_image"
    static let aspectRatios = ["1:1", "16:9", "9:16", "4:3", "3:4", "3:2", "2:3", "21:9"]
    private static let defaultAspectRatio = "1:1"

    /// Google's faster image model or its best one. It follows the chat's Intelligence, so
    /// there's nothing to set: Low and Medium draw fast, and High and above draw the best.
    enum Quality: String, CaseIterable, Sendable {
        case fast
        case best

        init(intelligence: LLMGenerationOptions.Intelligence) {
            switch intelligence {
            case .low, .medium: self = .fast
            case .high, .max: self = .best
            }
        }
    }

    // MARK: - The tool

    static let schema: [String: Any] = [
        "name": toolName,
        "description": "Draw a picture with an image model. It's shown to the user in the chat as soon as it's ready. Use it whenever the user asks for an image, picture, photo, drawing, illustration, logo, icon, poster, banner, or cover, instead of writing SVG or code (unless they ask for SVG or code). Write a detailed prompt: subject, style, composition, colors, lighting, and any exact text to show. To change a picture that's already in the chat, set edit_last_image.",
        "parameters": [
            "type": "object",
            "properties": [
                "prompt": ["type": "string", "description": "A detailed description of the picture to draw, or of the change to make."],
                "aspect_ratio": ["type": "string", "enum": aspectRatios, "description": "The picture's shape. 16:9 for banners and covers, 9:16 for phone screens, 1:1 for icons. Defaults to 1:1."],
                "edit_last_image": ["type": "boolean", "description": "Set true to change the latest picture in this chat (one the user attached or one you drew) instead of starting over."]
            ],
            "required": ["prompt"]
        ]
    ]

    /// For models that call tools by writing them out.
    static let textDescription = #"{"prompt": "<detailed description of the picture>", "aspect_ratio": "1:1|16:9|9:16|4:3|3:4", "edit_last_image": false} — draws a picture and shows it to the user. Use it whenever they ask for an image, instead of writing SVG."#

    /// Added to the system prompt when the tool is offered.
    static let instructions = """


    # Pictures
    You can draw pictures with the generate_image tool. When the user asks for an image, picture, photo, illustration, logo, icon, poster, banner, or cover, call it with a detailed prompt. Don't write SVG, HTML, or code for a picture unless the user asks for that. The picture is shown to the user as soon as it's drawn, so don't repeat the prompt or describe it at length afterwards; a short sentence is enough. To change a picture that's already in the chat, call it again with edit_last_image set to true.
    """

    /// What the model is told once a picture is drawn.
    static func resultText(for images: [MessageAttachment], request: Request) -> String {
        let shape = request.aspectRatio
        let sizes = images.compactMap(\.pixelSizeDescription).joined(separator: ", ")
        let kind = request.sourceImage == nil ? "drew" : "changed"
        return "The image model \(kind) \(images.count == 1 ? "the picture" : "\(images.count) pictures") (\(shape)\(sizes.isEmpty ? "" : ", \(sizes)")), and the user can see \(images.count == 1 ? "it" : "them") in the chat now. Don't include it, a link, or the prompt in your reply. Add at most a short sentence."
    }

    struct Request: Sendable, Equatable {
        var prompt: String
        var aspectRatio: String
        /// The picture to change, if the model asked to edit one.
        var sourceImage: MessageAttachment?
        var editsLastImage: Bool

        init(prompt: String, aspectRatio: String = "1:1", sourceImage: MessageAttachment? = nil) {
            self.prompt = prompt
            self.aspectRatio = aspectRatio
            self.sourceImage = sourceImage
            self.editsLastImage = sourceImage != nil
        }

        /// Reads a tool call's arguments. Nil without a prompt.
        init?(argumentsJSON: String) {
            let arguments = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any] ?? [:]
            let prompt = (arguments["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            guard !prompt.isEmpty else {
                return nil
            }

            let ratio = (arguments["aspect_ratio"] as? String)?.replacingOccurrences(of: " ", with: "") ?? ""
            self.prompt = prompt
            self.aspectRatio = ImageGeneration.aspectRatios.contains(ratio) ? ratio : ImageGeneration.defaultAspectRatio
            self.sourceImage = nil
            self.editsLastImage = arguments["edit_last_image"] as? Bool ?? false
        }
    }

    // MARK: - Choosing a connection

    static func canDraw(with config: APIProviderConfig) -> Bool {
        config.isGoogleGemini || config.isOpenAI
    }

    /// The connection that draws pictures, chosen without a setting: Google first, because its image models are what the Gemini app
    /// uses, then OpenAI. Nil if no connection can draw.
    static func connection(in configs: [APIProviderConfig]) -> APIProviderConfig? {
        configs.first(where: \.isGoogleGemini) ?? configs.first(where: \.isOpenAI)
    }

    // MARK: - Drawing

    /// Draws the picture. Throws `LLMEngineError.apiError` with a readable message.
    static func generate(_ request: Request, with config: APIProviderConfig, quality: Quality) async throws -> [MessageAttachment] {
        let secret = APIProviderCatalog.apiKey(for: config)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !secret.isEmpty else {
            throw LLMEngineError.dependencyMissing("API key for \(config.name)")
        }

        let credential = try await APICredentials.credential(for: config, secret: secret)

        if config.isOpenAI {
            return try await generateWithOpenAI(request, config: config, apiKey: credential)
        }

        return try await generateWithGoogle(request, config: config, credential: credential, quality: quality)
    }

    // MARK: Google

    /// Newest first. Google's image models have had other names, and the Gemini API adds
    /// "-preview" to some, so the first one that exists is used and remembered.
    static func googleModels(quality: Quality) -> [String] {
        let fast = ["gemini-3.1-flash-image", "gemini-3.1-flash-image-preview"]
        let best = ["gemini-3-pro-image", "gemini-3-pro-image-preview"]
        let older = ["gemini-3.1-flash-lite-image", "gemini-2.5-flash-image"]
        return (quality == .best ? best + fast : fast + best) + older
    }

    private static func generateWithGoogle(
        _ request: Request,
        config: APIProviderConfig,
        credential: String,
        quality: Quality
    ) async throws -> [MessageAttachment] {
        let remembered = await ImageModelMemory.shared.model(for: config.id, quality: quality)
        var models = googleModels(quality: quality)

        if let remembered {
            models.removeAll { $0 == remembered }
            models.insert(remembered, at: 0)
        }

        var lastError: Error?

        for model in models {
            let urlRequest = try googleRequest(request, model: model, config: config, credential: credential)
            let (data, response) = try await URLSession.shared.data(for: urlRequest)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0

            // This name isn't offered here. Try the next one.
            if status == 404 {
                lastError = LLMEngineError.apiError(RemoteAPIEngine.friendlyErrorMessage(from: String(decoding: data, as: UTF8.self), statusCode: status))
                continue
            }

            guard (200..<300).contains(status) else {
                throw LLMEngineError.apiError(RemoteAPIEngine.friendlyErrorMessage(from: String(decoding: data, as: UTF8.self), statusCode: status))
            }

            let images = try parseGoogleImages(data)
            await ImageModelMemory.shared.remember(model, for: config.id, quality: quality)
            return images
        }

        throw lastError ?? LLMEngineError.apiError("None of Google’s image models are available to this connection.")
    }

    static func googleRequest(
        _ request: Request,
        model: String,
        config: APIProviderConfig,
        credential: String
    ) throws -> URLRequest {
        var parts: [[String: Any]] = [["text": request.prompt]]

        if let source = request.sourceImage {
            parts.append(["inlineData": ["mimeType": source.mimeType, "data": source.data.base64EncodedString()]])
        }

        let body: [String: Any] = [
            "contents": [["role": "user", "parts": parts]],
            "generationConfig": [
                "responseModalities": ["TEXT", "IMAGE"],
                "imageConfig": ["aspectRatio": request.aspectRatio]
            ]
        ]
        // Drawing takes a while, especially the best model.
        return try GoogleAI.generateContentRequest(model: model, config: config, credential: credential, body: body, timeout: 180)
    }

    /// The pictures in a `generateContent` reply.
    static func parseGoogleImages(_ data: Data) throws -> [MessageAttachment] {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let candidate = (json["candidates"] as? [[String: Any]])?.first
        let parts = (candidate?["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []

        let images = parts.enumerated().compactMap { index, part -> MessageAttachment? in
            guard let inline = (part["inlineData"] ?? part["inline_data"]) as? [String: Any],
                  let base64 = inline["data"] as? String,
                  let bytes = Data(base64Encoded: base64) else {
                return nil
            }

            let mimeType = (inline["mimeType"] ?? inline["mime_type"]) as? String ?? "image/png"
            return MessageAttachment.generatedImage(bytes, mimeType: mimeType, number: index + 1)
        }

        guard images.isEmpty else {
            return images
        }

        // Google says why in different places, and the model may have written a note instead.
        let blocked = (json["promptFeedback"] as? [String: Any])?["blockReason"] as? String
        let finish = candidate?["finishReason"] as? String
        let note = parts.compactMap { $0["text"] as? String }.joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var reason = "Google didn’t return a picture"

        if let why = blocked ?? (finish == "STOP" ? nil : finish) {
            reason += " (\(why))"
        }

        throw LLMEngineError.apiError(note.isEmpty ? reason + ". Try a different prompt." : "\(reason): \(note)")
    }

    // MARK: OpenAI

    /// Newest first. The first one the key can use is remembered.
    static let openAIModels = ["gpt-image-2", "gpt-image-1.5", "gpt-image-1"]

    private static func generateWithOpenAI(
        _ request: Request,
        config: APIProviderConfig,
        apiKey: String
    ) async throws -> [MessageAttachment] {
        let remembered = await ImageModelMemory.shared.model(for: config.id, quality: .fast)
        var models = openAIModels

        if let remembered {
            models.removeAll { $0 == remembered }
            models.insert(remembered, at: 0)
        }

        var lastError: Error?

        for model in models {
            let urlRequest = try openAIRequest(request, model: model, config: config, apiKey: apiKey)
            let (data, response) = try await URLSession.shared.data(for: urlRequest)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = String(decoding: data, as: UTF8.self)

            // An unknown model is a 404, or a 400 that names the model.
            if status == 404 || (status == 400 && body.lowercased().contains("model")) {
                lastError = LLMEngineError.apiError(RemoteAPIEngine.friendlyErrorMessage(from: body, statusCode: status))
                continue
            }

            guard (200..<300).contains(status) else {
                throw LLMEngineError.apiError(RemoteAPIEngine.friendlyErrorMessage(from: body, statusCode: status))
            }

            let images = try parseOpenAIImages(data)
            await ImageModelMemory.shared.remember(model, for: config.id, quality: .fast)
            return images
        }

        throw lastError ?? LLMEngineError.apiError("None of OpenAI’s image models are available to this key.")
    }

    /// OpenAI draws in three shapes.
    static func openAISize(for aspectRatio: String) -> String {
        let parts = aspectRatio.split(separator: ":").compactMap { Double($0) }

        guard parts.count == 2, parts[0] != parts[1] else {
            return "1024x1024"
        }

        return parts[0] > parts[1] ? "1536x1024" : "1024x1536"
    }

    static func openAIRequest(_ request: Request, model: String, config: APIProviderConfig, apiKey: String) throws -> URLRequest {
        let isEdit = request.sourceImage != nil
        let address = "\(config.normalizedBaseURL)/images/\(isEdit ? "edits" : "generations")"

        guard let url = URL(string: address) else {
            throw LLMEngineError.invalidEndpoint(address)
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 180
        urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let fields = ["model": model, "prompt": request.prompt, "size": openAISize(for: request.aspectRatio), "n": "1"]

        guard let source = request.sourceImage else {
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            var body: [String: Any] = fields
            body["n"] = 1
            urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
            return urlRequest
        }

        // Edits take the picture as a file in a form.
        let boundary = "MayuEcho-\(UUID().uuidString)"
        var body = Data()

        func append(_ text: String) {
            body.append(Data(text.utf8))
        }

        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }

        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"image\"; filename=\"\(source.name)\"\r\nContent-Type: \(source.mimeType)\r\n\r\n")
        body.append(source.data)
        append("\r\n--\(boundary)--\r\n")

        urlRequest.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = body
        return urlRequest
    }

    static func parseOpenAIImages(_ data: Data) throws -> [MessageAttachment] {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let images = (json["data"] as? [[String: Any]] ?? []).enumerated().compactMap { index, item -> MessageAttachment? in
            guard let base64 = item["b64_json"] as? String, let bytes = Data(base64Encoded: base64) else {
                return nil
            }

            return MessageAttachment.generatedImage(bytes, mimeType: "image/png", number: index + 1)
        }

        guard !images.isEmpty else {
            throw LLMEngineError.apiError("OpenAI didn’t return a picture. Try a different prompt.")
        }

        return images
    }
}

/// The image model that worked for each connection, so later pictures don't try the others.
actor ImageModelMemory {
    static let shared = ImageModelMemory()

    private var models: [String: String] = [:]

    func model(for configID: String, quality: ImageGeneration.Quality) -> String? {
        models["\(configID)|\(quality.rawValue)"]
    }

    func remember(_ model: String, for configID: String, quality: ImageGeneration.Quality) {
        models["\(configID)|\(quality.rawValue)"] = model
    }
}

nonisolated extension MessageAttachment {
    static func generatedImage(_ data: Data, mimeType: String, number: Int) -> MessageAttachment {
        let ext: String

        switch mimeType {
        case "image/jpeg": ext = "jpg"
        case "image/webp": ext = "webp"
        default: ext = "png"
        }

        return MessageAttachment(kind: .image, name: "Image \(number).\(ext)", mimeType: mimeType, data: data)
    }

    /// Such as "1376×768", read from the picture's header.
    var pixelSizeDescription: String? {
        guard kind == .image,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }

        return "\(width)×\(height)"
    }
}
