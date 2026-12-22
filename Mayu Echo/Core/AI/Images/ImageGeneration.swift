import Foundation
import ImageIO

/// Pictures drawn by an image model when the chat model calls `generate_image`: the
/// chat model writes a prompt, the image model
/// draws it, and the picture appears in the chat.
///
/// They're drawn through the chat's own connection, never another one's key: Google's Gemini
/// image models (with a Gemini API key, or on Vertex AI), OpenAI's image models, or the image
/// models OpenRouter offers.
nonisolated enum ImageGeneration {
    static let toolName = "generate_image"
    static let aspectRatios = ["1:1", "16:9", "9:16", "4:3", "3:4", "3:2", "2:3", "21:9"]
    private static let defaultAspectRatio = "1:1"

    // MARK: - The tool

    static let schema: [String: Any] = [
        "name": toolName,
        "description": "Draw a picture with an image model. It's shown to the user in the chat as soon as it's ready. Use it whenever the user asks for an image, picture, photo, drawing, illustration, logo, icon, poster, banner, or cover, instead of writing SVG or code (unless they ask for SVG or code). Write a detailed prompt: subject, style, composition, colors, lighting, and any exact text to show. To change a picture that's already in the chat, set edit_last_image.",
        "parameters": [
            "type": "object",
            "properties": [
                "prompt": ["type": "string", "description": "A detailed description of the picture to draw, or of the change to make."],
                "aspect_ratio": ["type": "string", "enum": aspectRatios, "description": "The picture's shape. 16:9 for banners and covers, 9:16 for phone screens, 1:1 for icons. Defaults to 1:1."],
                "edit_last_image": ["type": "boolean", "description": "Set true to change the latest picture in this chat (one the user attached or one you drew) instead of starting over."],
                "model": ["type": "string", "description": "The image model to draw with. Choose it yourself for each picture, from the list in your instructions, or the one the user names."]
            ],
            "required": ["prompt", "model"]
        ]
    ]

    /// For models that call tools by writing them out.
    static let textDescription = #"{"prompt": "<detailed description of the picture>", "aspect_ratio": "1:1|16:9|9:16|4:3|3:4", "edit_last_image": false, "model": "<the image model you choose>"} — draws a picture and shows it to the user. Use it whenever they ask for an image, instead of writing SVG."#

    /// What the chat's Intelligence asks of pictures, from the newest models (see
    /// `newestModels`): Low wants the cheapest, fastest one, Medium better quality at a good
    /// speed, and High and Max the best quality. The app doesn't know which models are which;
    /// the chat model does.
    enum Preference: Equatable, Sendable {
        case fastest
        case balanced
        case best

        init(intelligence: LLMGenerationOptions.Intelligence) {
            switch intelligence {
            case .low: self = .fastest
            case .medium: self = .balanced
            case .high, .max: self = .best
            }
        }

        var guidance: String {
            switch self {
            case .fastest:
                return "The user's Intelligence setting is Low, which asks for cheap, quick pictures: of the newest models, choose the one that costs least and draws fastest, unless they ask for higher quality or name a model."
            case .balanced:
                return "The user's Intelligence setting is Medium, which asks for better pictures at a good speed: of the newest models, choose the one with better quality that's still quick, unless they ask for something else or name a model."
            case .best:
                return "The user's Intelligence setting is High or Max, which asks for the best pictures possible: of the newest models, choose the one with the best quality, even if it's slower or costs more, unless they ask for a quick one or name a model."
            }
        }

        /// How big the picture is drawn, in the tiers providers use: about 1, 4 and 16
        /// megapixels. Bigger is sharper, slower, and costs more.
        var resolution: String {
            switch self {
            case .fastest: return "1K"
            case .balanced: return "2K"
            case .best: return "4K"
            }
        }

        /// How carefully it's drawn, for providers with that setting, like OpenAI.
        var quality: String {
            switch self {
            case .fastest: return "low"
            case .balanced: return "medium"
            case .best: return "high"
            }
        }
    }

    /// Added to the system prompt when the tool is offered, with the image models the chat's
    /// connection offers, newest first (see `newestFirst`). The app doesn't know what each is
    /// good at: the chat model chooses, so a new model works without changing the app.
    static func instructions(models: [String], preference: Preference = .balanced) -> String {
        var text = """


        # Pictures
        You can draw pictures with the generate_image tool. When the user asks for an image, picture, photo, illustration, logo, icon, poster, banner, or cover, call it with a detailed prompt. Don't write SVG, HTML, or code for a picture unless the user asks for that. The picture is shown to the user as soon as it's drawn, so don't repeat the prompt or describe it at length afterwards; a short sentence is enough. To change a picture that's already in the chat, call it again with edit_last_image set to true.
        """

        if models.isEmpty {
            text += "\n\nSet the model argument to the image model to draw with, one your provider offers. Choose from the newest image models you know it offers: older ones draw worse. \(preference.guidance)"
        } else {
            let newest = newestModels(of: models)

            text += """


            Image models your connection offers, newest first:
            \(models.map { newest.contains($0) ? "- \($0) (newest)" : "- \($0)" }.joined(separator: "\n"))
            Set the model argument on every call. Choose from the newest models, marked (newest): older ones draw worse. \(preference.guidance)
            """
        }

        return text
    }

    // MARK: - Newest first

    /// An image model a connection offers, with its release date if the connection gives one.
    struct OfferedModel: Equatable, Sendable {
        let id: String
        var released: Date?
    }

    /// Newest first: by release date when the connection gives one for every model, and
    /// otherwise by the version in the name, so gemini-3.1-flash-image comes before
    /// gemini-3-pro-image. Nothing about particular models is written into the app.
    static func newestFirst(_ models: [OfferedModel]) -> [String] {
        var unique: [String: OfferedModel] = [:]

        for model in models where unique[model.id] == nil {
            unique[model.id] = model
        }

        let byDate = !unique.isEmpty && unique.values.allSatisfy { $0.released != nil }

        return unique.values.sorted { a, b in
            if byDate, let first = a.released, let second = b.released, first != second {
                return first > second
            }

            let (first, second) = (version(of: a.id), version(of: b.id))

            if first != second {
                return second.lexicographicallyPrecedes(first)
            }

            return a.id < b.id
        }
        .map(\.id)
    }

    /// How many of the newest models the chat model chooses from: one each for Low, Medium,
    /// and High.
    static let newestCount = 3

    /// The few newest models in a newest-first list. Releases of one model count as one, so
    /// gemini-3.1-flash-image and gemini-3.1-flash-image-preview leave room for two others.
    static func newestModels(of models: [String], count: Int = newestCount) -> Set<String> {
        var names: [String] = []

        for model in models {
            let name = baseName(of: model)

            if !names.contains(name) {
                guard names.count < count else {
                    break
                }

                names.append(name)
            }
        }

        return Set(models.filter { names.contains(baseName(of: $0)) })
    }

    /// A model's name without what marks one release of it, like a preview, a date, or a
    /// number such as -001.
    static func baseName(of id: String) -> String {
        id.lowercased().replacing(#/-(?:preview|exp|experimental|latest)\b.*$|-\d{3,}\b.*$/#, with: "")
    }

    /// The first version number in a model's name, like [3, 1] for "google/gemini-3.1-flash-image".
    /// Empty if it has none.
    static func version(of id: String) -> [Int] {
        guard let match = name(of: id).firstMatch(of: #/\d+(?:\.\d+)*/#) else {
            return []
        }

        return match.output.split(separator: ".").compactMap { Int($0) }
    }

    /// The name without the provider in front, like "gemini-3.1-flash-image" for "google/gemini-3.1-flash-image".
    private static func name(of id: String) -> Substring {
        id.split(separator: "/").last ?? Substring(id)
    }

    /// The release date in a model list's entry, which OpenAI and OpenRouter give in seconds.
    static func releaseDate(in entry: [String: Any]) -> Date? {
        (entry["created"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
    }

    /// What the model is told once a picture is drawn.
    /// It starts by naming the model, which the chat shows on the step and reads back with
    /// `model(inResult:)`.
    static func resultText(for drawing: Drawing, request: Request) -> String {
        let images = drawing.images
        let shape = request.aspectRatio
        let sizes = images.compactMap(\.pixelSizeDescription).joined(separator: ", ")
        let kind = request.sourceImage == nil ? "drew" : "changed"
        return "\(drawnWithPrefix)\(drawing.model). The image model \(kind) \(images.count == 1 ? "the picture" : "\(images.count) pictures") (\(shape)\(sizes.isEmpty ? "" : ", \(sizes)")), and the user can see \(images.count == 1 ? "it" : "them") in the chat now. Don't include it, a link, or the prompt in your reply. Add at most a short sentence. If the user asks which model drew it, say \(displayName(of: drawing.model))."
    }

    private static let drawnWithPrefix = "Drawn with "

    /// The model a drawing's result names. Nil for results from before it was recorded.
    static func model(inResult content: String) -> String? {
        guard content.hasPrefix(drawnWithPrefix),
              let end = content.range(of: ". The image model") else {
            return nil
        }

        let model = String(content[content.index(content.startIndex, offsetBy: drawnWithPrefix.count)..<end.lowerBound])
        return model.isEmpty ? nil : model
    }

    /// "Gemini 3 Pro Image" for gemini-3-pro-image, "GPT Image 2" for gpt-image-2, and
    /// "Flux.2 Pro" for black-forest-labs/flux.2-pro.
    static func displayName(of model: String) -> String {
        let name = model.split(separator: "/").last.map(String.init) ?? model

        return name.split(separator: "-").map { word in
            switch word.lowercased() {
            case "gpt": return "GPT"
            default: return word.prefix(1).uppercased() + word.dropFirst()
            }
        }
        .joined(separator: " ")
    }

    struct Request: Sendable, Equatable {
        var prompt: String
        var aspectRatio: String
        /// The picture to change, if the model asked to edit one.
        var sourceImage: MessageAttachment?
        var editsLastImage: Bool
        /// The image model the chat model chose, if it chose one.
        var model: String?
        /// The size and quality the chat's Intelligence asks for. Nil leaves them to the
        /// provider: about 1K.
        var preference: Preference?

        init(
            prompt: String,
            aspectRatio: String = "1:1",
            sourceImage: MessageAttachment? = nil,
            model: String? = nil,
            preference: Preference? = nil
        ) {
            self.prompt = prompt
            self.aspectRatio = aspectRatio
            self.sourceImage = sourceImage
            self.editsLastImage = sourceImage != nil
            self.model = model
            self.preference = preference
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
            let model = (arguments["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.model = model.isEmpty ? nil : model
            self.preference = nil
        }
    }

    /// Sends a drawing request. If the model turns down the size or quality, as an older
    /// model can, it's asked again at its own defaults, so the picture is still drawn.
    static func reply(
        to request: Request,
        sending send: (Request) async throws -> (Data, URLResponse)
    ) async throws -> (data: Data, response: URLResponse, status: Int, body: String) {
        var attempt = request

        while true {
            let (data, response) = try await send(attempt)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0

            if status == 400, attempt.preference != nil {
                attempt.preference = nil
                continue
            }

            // As text only when it's needed, to say what went wrong. A picture can be 30 MB.
            let body = (200..<300).contains(status) ? "" : String(decoding: data, as: UTF8.self)
            return (data, response, status, body)
        }
    }

    // MARK: - Choosing a connection

    static func canDraw(with config: APIProviderConfig) -> Bool {
        config.isGoogleGemini || config.isOpenAI || config.isOpenRouter
    }


    // MARK: - Drawing

    /// The models to try for a picture: the one the chat model chose, then, if that one isn't
    /// offered, the others the connection offers. Throws if there's nothing to try.
    static func candidates(chosen: String?, offered: [String]) throws -> [String] {
        let list = ([chosen].compactMap(\.self) + offered.filter { $0 != chosen })

        guard !list.isEmpty else {
            throw LLMEngineError.apiError("This connection didn’t say which image models it offers. Name one to draw with.")
        }

        // A few at most: a long list shouldn't mean a long wait.
        return Array(list.prefix(3))
    }

    /// A picture, and the image model that drew it.
    struct Drawing: Sendable {
        let images: [MessageAttachment]
        let model: String
    }

    /// Draws the picture. Throws `LLMEngineError.apiError` with a readable message.
    ///
    /// Off the main actor, whoever calls it: pictures are sent and arrive as tens of megabytes
    /// of text, and converting that froze the app.
    @concurrent
    static func generate(_ request: Request, with config: APIProviderConfig) async throws -> Drawing {
        let secret = APIProviderCatalog.apiKey(for: config)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !secret.isEmpty else {
            throw LLMEngineError.missingAPIKey(config.name)
        }

        let credential = try await APICredentials.credential(for: config, secret: secret)

        if config.isOpenAI {
            return try await generateWithOpenAI(request, config: config, apiKey: credential)
        }

        if config.isOpenRouter {
            return try await generateWithOpenRouter(request, config: config, apiKey: credential)
        }

        return try await generateWithGoogle(request, config: config, credential: credential)
    }

    /// A failure that waiting may fix: the provider is busy, or over its limit for the
    /// minute, like Vertex AI's "Resource exhausted".
    struct Busy: LocalizedError, Equatable {
        let message: String
        /// How long the provider asked to wait, if it said.
        let retryAfter: TimeInterval?
        /// True for a limit on pictures per minute (429), false for a busy server.
        var isLimit = false

        var errorDescription: String? { message }
    }

    static func busyOrFailed(status: Int, body: String, response: URLResponse) -> Error {
        let message = RemoteAPIEngine.friendlyErrorMessage(from: body, statusCode: status)

        guard [408, 429, 500, 502, 503, 504, 529].contains(status) else {
            return LLMEngineError.apiError(message)
        }

        let retryAfter = (response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Retry-After")
            .flatMap(TimeInterval.init)

        return Busy(message: message, retryAfter: retryAfter, isLimit: status == 429)
    }

    // MARK: OpenRouter

    private static func generateWithOpenRouter(
        _ request: Request,
        config: APIProviderConfig,
        apiKey: String
    ) async throws -> Drawing {
        let models = try candidates(chosen: request.model, offered: await ImageModelLists.shared.models(for: config, credential: apiKey))

        var lastError: Error?

        // A few at most: a long list shouldn't mean a long wait.
        for model in models.prefix(3) {
            let (data, response, status, body) = try await reply(to: request) { attempt in
                try await URLSession.shared.data(for: openRouterRequest(attempt, model: model, config: config, apiKey: apiKey))
            }

            // This model isn't offered to the key. Try the next one.
            if status == 404 || (status == 400 && body.lowercased().contains("model")) {
                lastError = LLMEngineError.apiError(RemoteAPIEngine.friendlyErrorMessage(from: body, statusCode: status))
                continue
            }

            guard (200..<300).contains(status) else {
                throw busyOrFailed(status: status, body: body, response: response)
            }

            return Drawing(images: try await parseOpenRouterImages(data), model: model)
        }

        throw lastError ?? LLMEngineError.apiError("None of OpenRouter’s image models are available to this key.")
    }

    /// The image models OpenRouter offers. Empty if it couldn't say.
    static func openRouterImageModels(config: APIProviderConfig, apiKey: String) async -> [OfferedModel] {
        guard let url = URL(string: "\(config.normalizedBaseURL)/images/models") else {
            return []
        }

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return []
        }

        return (json["data"] as? [[String: Any]] ?? []).compactMap { entry in
            (entry["id"] as? String).map { OfferedModel(id: $0, released: releaseDate(in: entry)) }
        }
    }

    static func openRouterRequest(_ request: Request, model: String, config: APIProviderConfig, apiKey: String) throws -> URLRequest {
        let address = "\(config.normalizedBaseURL)/images"

        guard let url = URL(string: address) else {
            throw LLMEngineError.invalidEndpoint(address)
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 180
        urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var body: [String: Any] = [
            "model": model,
            "prompt": request.prompt,
            "aspect_ratio": request.aspectRatio,
            "n": 1,
            "response_format": "b64_json"
        ]

        if let preference = request.preference {
            body["resolution"] = preference.resolution
            body["quality"] = preference.quality
        }

        // To change a picture, it goes along as the one to start from.
        if let source = request.sourceImage {
            body["input_references"] = [[
                "type": "image_url",
                "image_url": ["url": "data:\(source.mimeType);base64,\(source.data.base64EncodedString())"]
            ]]
        }

        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
        return urlRequest
    }

    /// The picture in an OpenRouter reply: as data, or at an address that lasts a day.
    static func parseOpenRouterImages(_ data: Data) async throws -> [MessageAttachment] {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]

        guard let item = (json["data"] as? [[String: Any]])?.first else {
            throw LLMEngineError.apiError("OpenRouter didn’t return a picture. Try a different prompt.")
        }

        let mimeType = item["media_type"] as? String ?? "image/png"

        if let base64 = item["b64_json"] as? String, let bytes = Data(base64Encoded: base64) {
            return [MessageAttachment.generatedImage(bytes, mimeType: mimeType, number: 1)]
        }

        if let address = item["url"] as? String, let url = URL(string: address) {
            let (bytes, _) = try await URLSession.shared.data(from: url)
            return [MessageAttachment.generatedImage(bytes, mimeType: mimeType, number: 1)]
        }

        throw LLMEngineError.apiError("OpenRouter didn’t return a picture. Try a different prompt.")
    }

    // MARK: Google

    private static func generateWithGoogle(
        _ request: Request,
        config: APIProviderConfig,
        credential: String
    ) async throws -> Drawing {
        let models = try candidates(
            chosen: request.model.map(GoogleAI.nativeModelName),
            offered: await ImageModelLists.shared.models(for: config, credential: credential)
        )

        var lastError: Error?

        for model in models {
            let (data, response, status, body) = try await reply(to: request) { attempt in
                try await URLSession.shared.data(for: googleRequest(attempt, model: model, config: config, credential: credential))
            }

            // This name isn't offered here. Try the next one.
            if status == 404 {
                lastError = LLMEngineError.apiError(RemoteAPIEngine.friendlyErrorMessage(from: body, statusCode: status))
                continue
            }

            guard (200..<300).contains(status) else {
                throw busyOrFailed(status: status, body: body, response: response)
            }

            return Drawing(images: try parseGoogleImages(data), model: model)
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

        var imageConfig: [String: Any] = ["aspectRatio": request.aspectRatio]

        if let preference = request.preference {
            imageConfig["imageSize"] = preference.resolution
        }

        let body: [String: Any] = [
            "contents": [["role": "user", "parts": parts]],
            "generationConfig": [
                "responseModalities": ["TEXT", "IMAGE"],
                "imageConfig": imageConfig
            ]
        ]
        // Drawing takes a while, especially the best model.
        return try GoogleAI.generateContentRequest(model: model, config: config, credential: credential, body: body, timeout: 180)
    }

    /// The picture in a `generateContent` reply.
    ///
    /// Google's best image model thinks before it draws, and sends rough drafts along the way,
    /// marked as thoughts. Only the finished picture is kept: showing the drafts too made one
    /// drawing look like two of the same picture.
    static func parseGoogleImages(_ data: Data) throws -> [MessageAttachment] {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let candidate = (json["candidates"] as? [[String: Any]])?.first
        let parts = (candidate?["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []

        let drawn = parts.compactMap { part -> (image: MessageAttachment, isDraft: Bool)? in
            guard let inline = (part["inlineData"] ?? part["inline_data"]) as? [String: Any],
                  let base64 = inline["data"] as? String,
                  let bytes = Data(base64Encoded: base64) else {
                return nil
            }

            let mimeType = (inline["mimeType"] ?? inline["mime_type"]) as? String ?? "image/png"
            return (MessageAttachment.generatedImage(bytes, mimeType: mimeType, number: 1), part["thought"] as? Bool == true)
        }

        // The last finished picture, or the last draft if that's all there is.
        if let picture = drawn.last(where: { !$0.isDraft }) ?? drawn.last {
            return [picture.image]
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

    /// The image models an OpenAI key can use. Empty if it couldn't say.
    static func openAIImageModels(config: APIProviderConfig, apiKey: String) async -> [OfferedModel] {
        guard let url = URL(string: "\(config.normalizedBaseURL)/models") else {
            return []
        }

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return []
        }

        return (json["data"] as? [[String: Any]] ?? []).compactMap { entry in
            (entry["id"] as? String).map { OfferedModel(id: $0, released: releaseDate(in: entry)) }
        }
        .filter { isOpenAIImageModel($0.id) }
    }

    /// Whether an OpenAI model draws pictures, by its name, since the list doesn't say.
    static func isOpenAIImageModel(_ id: String) -> Bool {
        let name = id.lowercased()
        return name.contains("image") || name.hasPrefix("dall-e")
    }

    /// The image models the chat's connection offers, for the chat model to choose from,
    /// newest first. Empty if it couldn't say.
    @concurrent
    static func offeredModels(for config: APIProviderConfig) async -> [String] {
        let secret = APIProviderCatalog.apiKey(for: config)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !secret.isEmpty, let credential = try? await APICredentials.credential(for: config, secret: secret) else {
            return []
        }

        let ranked = await ImageModelLists.shared.models(for: config, credential: credential)

        // Enough to choose from, and the instructions stay short. The oldest are left out.
        return Array(ranked.prefix(20))
    }

    private static func generateWithOpenAI(
        _ request: Request,
        config: APIProviderConfig,
        apiKey: String
    ) async throws -> Drawing {
        let models = try candidates(chosen: request.model, offered: await ImageModelLists.shared.models(for: config, credential: apiKey))

        var lastError: Error?

        for model in models {
            let (data, response, status, body) = try await reply(to: request) { attempt in
                try await URLSession.shared.data(for: openAIRequest(attempt, model: model, config: config, apiKey: apiKey))
            }

            // An unknown model is a 404, or a 400 that names the model.
            if status == 404 || (status == 400 && body.lowercased().contains("model")) {
                lastError = LLMEngineError.apiError(RemoteAPIEngine.friendlyErrorMessage(from: body, statusCode: status))
                continue
            }

            guard (200..<300).contains(status) else {
                throw busyOrFailed(status: status, body: body, response: response)
            }

            return Drawing(images: try parseOpenAIImages(data), model: model)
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

        var fields = ["model": model, "prompt": request.prompt, "size": openAISize(for: request.aspectRatio), "n": "1"]

        if let preference = request.preference {
            fields["quality"] = preference.quality
        }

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

/// The image models each connection offers, asked for once a day: often enough to pick up a
/// new model soon after it's released, without asking before every picture.
actor ImageModelLists {
    static let shared = ImageModelLists()
    private static let lifetime: TimeInterval = 24 * 60 * 60

    private var found: [String: (models: [String], date: Date)] = [:]

    func models(for config: APIProviderConfig, credential: String) async -> [String] {
        // When it couldn't say, it's asked again after an hour, not before every picture.
        if let entry = found[config.id],
           Date().timeIntervalSince(entry.date) < (entry.models.isEmpty ? 60 * 60 : Self.lifetime) {
            return entry.models
        }

        let models: [ImageGeneration.OfferedModel]

        if config.isOpenAI {
            models = await ImageGeneration.openAIImageModels(config: config, apiKey: credential)
        } else if config.isOpenRouter {
            models = await ImageGeneration.openRouterImageModels(config: config, apiKey: credential)
        } else {
            models = await GoogleAI.imageModels(for: config, credential: credential).map { ImageGeneration.OfferedModel(id: $0) }
        }

        // Newest first, so it's what's tried first if the chat model's choice isn't offered.
        let sorted = ImageGeneration.newestFirst(models)

        // Stopped, or offline: that says nothing about what the connection offers. Kept, it
        // meant an hour without pictures.
        if !sorted.isEmpty || (!Task.isCancelled && NetworkWatcher.shared.isOnline) {
            found[config.id] = (sorted, Date())
        }

        return sorted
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
