import Foundation
import Testing
@testable import Mayu_Echo

/// A character split between tokens has to come out whole, and only once it's all there.
struct TokenTextJoinerTests {
    private func texts(_ pieces: [[UInt8]]) -> [String] {
        var joiner = TokenTextJoiner()
        return pieces.map { joiner.consume($0) }
    }

    @Test func joinsAnEmojiSplitBetweenTokens() {
        #expect(texts([[0xF0], [0x9F], [0xA6], [0x9C]]) == ["", "", "", "🦜"])
        #expect(texts([[0xF0, 0x9F], [0xA6, 0x9C]]) == ["", "🦜"])
        #expect(texts([Array("Hi ".utf8) + [0xF0], [0x9F, 0xA6, 0x9C] + Array("!".utf8)]) == ["Hi ", "🦜!"])
    }

    @Test func joinsTextSplitAtAnyByte() {
        let text = "a é € 日本語 தமிழ் 🦜 👩‍👩‍👧‍👦 🇮🇳 ✅ done"
        let bytes = Array(text.utf8)

        for size in 1...5 {
            let pieces = stride(from: 0, to: bytes.count, by: size).map { Array(bytes[$0..<min($0 + size, bytes.count)]) }
            let joined = texts(pieces)
            #expect(joined.joined() == text, "\(size) bytes at a time")
            #expect(!joined.joined().contains("\u{FFFD}"))
        }
    }

    @Test func leavesOutAnEmojiCutOffAtTheEnd() {
        let parrot = Array("🦜".utf8)

        for length in 1...3 {
            #expect(texts([Array("Hi ".utf8), Array(parrot.prefix(length))]) == ["Hi ", ""])
        }

        // Nothing is missing when the last byte is the end of the reply.
        #expect(texts([Array("Hi ".utf8)] + parrot.map { [$0] }).joined() == "Hi 🦜")
    }

    @Test func bytesThatAreNoTextDontHoldBackTheRest() {
        // The start of an emoji, then a letter: the emoji can't be finished any more.
        #expect(texts([[0xF0, 0x9F], Array("ok".utf8)]) == ["", "\u{FFFD}ok"])
        // Bytes that no character starts with.
        #expect(texts([[0x9C], [0xFF], Array("a".utf8)]) == ["\u{FFFD}", "\u{FFFD}", "a"])
        #expect(texts([[], Array("a".utf8)]) == ["", "a"])
    }
}

/// Runs whole replies through llama.cpp, with models made for each test.
@Suite(.serialized)
struct LlamaCppEngineTests {
    private struct Reply {
        var pieces: [String] = []
        var events: [LLMStreamEvent] = []

        var text: String { pieces.joined() }
    }

    private func stream(
        _ engine: LlamaCppEngine,
        _ model: LLMModel,
        _ question: String = "Hello",
        maxTokens: Int = 1_000,
        temperature: Double = 0.2
    ) async -> AsyncThrowingStream<LLMStreamEvent, Error> {
        await engine.streamChat(
            messages: [LLMMessage(role: .user, content: question)],
            model: model,
            options: LLMGenerationOptions(temperature: temperature, topP: 1, maxTokens: maxTokens),
            toolAccess: .none
        )
    }

    /// Reads a reply to its end, running `atFirstText` once some of it has arrived.
    private func read(
        _ stream: AsyncThrowingStream<LLMStreamEvent, Error>,
        atFirstText: () async throws -> Void = {}
    ) async throws -> Reply {
        var reply = Reply()

        for try await event in stream {
            if case .token(let text) = event {
                reply.pieces.append(text)

                if reply.pieces.count == 1 {
                    try await atFirstText()
                }
            } else {
                reply.events.append(event)
            }
        }

        return reply
    }

    @Test func keepsAnEmojiSplitBetweenTokens() async throws {
        let file = try TinyModel(replying: TinyModel.tokens("Hi 🦜!"))
        let engine = LlamaCppEngine()

        // Twice, because the second reply starts from what the first one left in the model.
        for _ in 1...2 {
            let reply = try await read(stream(engine, file.model))
            #expect(reply.pieces == ["H", "i", " ", "🦜", "!"])
            #expect(reply.events == [.completed])
        }

        await engine.unloadCurrentModel()
    }

    @Test func keepsAnEmojiAtTheVeryEnd() async throws {
        let file = try TinyModel(replying: TinyModel.tokens("Hi 🦜"))
        let engine = LlamaCppEngine()
        #expect(try await read(stream(engine, file.model)).text == "Hi 🦜")
        await engine.unloadCurrentModel()
    }

    @Test func leavesOutAnEmojiThatIsNeverFinished() async throws {
        // The model stops three bytes into it.
        let cutOff = try TinyModel(replying: Array(TinyModel.tokens("Hi 🦜").dropLast()))
        let engine = LlamaCppEngine()
        let ended = try await read(stream(engine, cutOff.model))
        #expect(ended.text == "Hi ")
        #expect(ended.events == [.completed])

        // The reply limit falls two bytes into it.
        let whole = try TinyModel(replying: TinyModel.tokens("Hi 🦜!"))
        let limited = try await read(stream(engine, whole.model, maxTokens: 5))
        #expect(limited.text == "Hi ")
        #expect(limited.events == [.reachedTokenLimit, .completed])
        await engine.unloadCurrentModel()
    }

    @Test func aReplyThatJustFitsTheLimitIsntCutOff() async throws {
        let file = try TinyModel(replying: TinyModel.tokens("Hi!"))
        let engine = LlamaCppEngine()
        let reply = try await read(stream(engine, file.model, maxTokens: 3))
        #expect(reply.text == "Hi!")
        #expect(reply.events == [.completed])
        await engine.unloadCurrentModel()
    }

    @Test func endsAtTheEndOfTheTurn() async throws {
        // Its end token isn't the one that ends a turn, and it would write on after the turn.
        let file = try TinyModel(replying: TinyModel.tokens("Hi") + [TinyModel.turnEnd] + TinyModel.tokens("no"))
        let engine = LlamaCppEngine()
        #expect(try await read(stream(engine, file.model)).text == "Hi")
        await engine.unloadCurrentModel()
    }

    @Test(.timeLimit(.minutes(1))) func stopsPartwayThroughAReply() async throws {
        let endless = try TinyModel(next: TinyModel.endless)
        let engine = LlamaCppEngine()

        let stopped = try await read(stream(engine, endless.model, maxTokens: 100_000)) {
            await engine.cancel()
        }
        // Left alone, it writes until the limit and says so.
        #expect(!stopped.pieces.isEmpty)
        #expect(!stopped.events.contains(.reachedTokenLimit))

        // The model is still loaded, and the stop doesn't reach the next reply.
        #expect(await engine.isLoaded(endless.model))
        let next = try await read(stream(engine, endless.model, maxTokens: 6))
        #expect(next.text == "ababab")
        #expect(next.events == [.reachedTokenLimit, .completed])
        await engine.unloadCurrentModel()
    }

    @Test(.timeLimit(.minutes(1))) func unloadingStopsTheReplyFirst() async throws {
        let endless = try TinyModel(next: TinyModel.endless)
        let engine = LlamaCppEngine()

        let stopped = try await read(stream(engine, endless.model, maxTokens: 100_000)) {
            try await engine.unload(model: endless.model)
            #expect(await !engine.isLoaded(endless.model))
        }
        #expect(!stopped.events.contains(.reachedTokenLimit))
    }

    @Test func saysWhenThePromptIsTooLong() async throws {
        let file = try TinyModel(replying: TinyModel.tokens("Hi"), contextLength: 2_048)
        let engine = LlamaCppEngine()

        // Every byte is a token in this model.
        await #expect {
            try await read(stream(engine, file.model, String(repeating: "a", count: 2_100)))
        } throws: { error in
            guard case LLMEngineError.contextOverflow = error else { return false }
            return true
        }

        // A shorter one still gets a reply.
        #expect(try await read(stream(engine, file.model)).text == "Hi")
        await engine.unloadCurrentModel()
    }

    @Test func tryingAgainGivesAnotherReply() async throws {
        // Any of 16 letters can follow any other.
        let letters = TinyModel.tokens("abcdefghijklmnop")
        let states = letters + [TinyModel.start]
        let file = try TinyModel(next: Dictionary(uniqueKeysWithValues: states.map { ($0, letters) }))
        let engine = LlamaCppEngine()
        let first = try await read(stream(engine, file.model, maxTokens: 40, temperature: 1)).text
        let second = try await read(stream(engine, file.model, maxTokens: 40, temperature: 1)).text
        #expect(first.count == 40)
        #expect(Set(first).count > 1)
        #expect(first != second)
        await engine.unloadCurrentModel()
    }
}

/// A GGUF model that's small enough to make for a test. Each token is one byte, and which token
/// comes next depends only on the one before, so what it writes is known in advance.
private final class TinyModel: Sendable {
    /// Ends the text.
    static let end = 2
    /// Ends a turn, as in the ChatML format that the engine uses for a model it doesn't know.
    static let turnEnd = 259
    /// The last token of a prompt, which is a line break.
    static let start = tokens("\n")[0]
    /// Writes "abababab…" for as long as it's let to.
    static let endless = [
        start: tokens("a"), tokens("a")[0]: tokens("b"), tokens("b")[0]: tokens("a"),
    ]

    let model: LLMModel
    private let folder: TemporaryProject

    static func tokens(_ text: String) -> [Int] {
        text.utf8.map { 3 + Int($0) }
    }

    /// - Parameter reply: The tokens it writes, each at most once.
    convenience init(replying reply: [Int], contextLength: Int = 4_096) throws {
        let path = [Self.start] + reply + [Self.end]
        try self.init(
            next: Dictionary(uniqueKeysWithValues: zip(path, path.dropFirst()).map { ($0, [$1]) }),
            contextLength: contextLength
        )
    }

    /// - Parameter next: The tokens that can follow each one, all as likely.
    init(next: [Int: [Int]], contextLength: Int = 16_384) throws {
        folder = try TemporaryProject([:])
        let url = folder.url("tiny.gguf")
        try Self.file(next: next, contextLength: contextLength).write(to: url)
        model = LLMModel(
            id: "tiny-\(UUID().uuidString)",
            displayName: "Tiny",
            provider: .llamaCpp,
            repository: "tests/tiny-\(UUID().uuidString)",
            localPath: url.path,
            contextLength: contextLength
        )
    }

    /// A one-layer Llama model. Its attention and feed-forward weights are all zero, so a token's
    /// embedding, a single 1 in its own column, reaches the output weights unchanged.
    private static func file(next: [Int: [Int]], contextLength: Int) -> Data {
        let vocabulary = ["<unk>", "<s>", "</s>"] + (0...255).map { String(format: "<0x%02X>", $0) } + ["<|im_end|>"]
        // Unknown, control and byte tokens, by the numbers GGUF has for them.
        let types: [UInt32] = [2, 3, 3] + Array(repeating: 6, count: 256) + [3]
        let width = 320
        let hidden = 32

        var details = Data()
        var detailCount = 0

        func detail(_ key: String, _ type: UInt32, _ value: Data) {
            details += string(key) + number(type) + value
            detailCount += 1
        }

        func list(_ key: String, _ type: UInt32, _ values: [Data]) {
            detail(key, 9, number(type) + number(UInt64(values.count)) + values.reduce(Data(), +))
        }

        detail("general.architecture", 8, string("llama"))
        detail("llama.context_length", 4, number(UInt32(contextLength)))
        detail("llama.embedding_length", 4, number(UInt32(width)))
        detail("llama.block_count", 4, number(UInt32(1)))
        detail("llama.feed_forward_length", 4, number(UInt32(hidden)))
        detail("llama.attention.head_count", 4, number(UInt32(4)))
        detail("llama.attention.layer_norm_rms_epsilon", 6, number(Float(1e-5).bitPattern))
        detail("tokenizer.ggml.model", 8, string("llama"))
        list("tokenizer.ggml.tokens", 8, vocabulary.map(string))
        list("tokenizer.ggml.scores", 6, vocabulary.map { _ in number(Float(0).bitPattern) })
        list("tokenizer.ggml.token_type", 5, types.map { number($0) })
        detail("tokenizer.ggml.bos_token_id", 4, number(UInt32(1)))
        detail("tokenizer.ggml.eos_token_id", 4, number(UInt32(end)))
        detail("tokenizer.ggml.add_space_prefix", 7, Data([0]))

        var tensors = Data()
        var tensorCount = 0
        var weights = Data()

        func tensor(_ name: String, _ size: [Int], _ values: (inout [Float]) -> Void = { _ in }) {
            var numbers = [Float](repeating: 0, count: size.reduce(1, *))
            values(&numbers)
            tensors += string(name) + number(UInt32(size.count))
            tensors += size.reduce(Data()) { $0 + number(UInt64($1)) }
            tensors += number(UInt32(0)) + number(UInt64(weights.count))
            weights += numbers.withUnsafeBytes { Data($0) }
            weights += padding(after: weights.count)
            tensorCount += 1
        }

        let ones: (inout [Float]) -> Void = { $0 = $0.map { _ in 1 } }
        tensor("token_embd.weight", [width, vocabulary.count]) { numbers in
            for token in vocabulary.indices {
                numbers[token * width + token] = 1
            }
        }
        tensor("output.weight", [width, vocabulary.count]) { numbers in
            for (token, following) in next {
                for other in following {
                    numbers[other * width + token] = 5
                }
            }
        }
        tensor("output_norm.weight", [width], ones)
        tensor("blk.0.attn_norm.weight", [width], ones)
        tensor("blk.0.ffn_norm.weight", [width], ones)
        tensor("blk.0.attn_q.weight", [width, width])
        tensor("blk.0.attn_k.weight", [width, width])
        tensor("blk.0.attn_v.weight", [width, width])
        tensor("blk.0.attn_output.weight", [width, width])
        tensor("blk.0.ffn_gate.weight", [width, hidden])
        tensor("blk.0.ffn_up.weight", [width, hidden])
        tensor("blk.0.ffn_down.weight", [hidden, width])

        var file = Data("GGUF".utf8) + number(UInt32(3)) + number(UInt64(tensorCount)) + number(UInt64(detailCount))
        file += details + tensors
        file += padding(after: file.count)
        return file + weights
    }

    private static func number(_ value: some FixedWidthInteger) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    private static func string(_ text: String) -> Data {
        number(UInt64(text.utf8.count)) + Data(text.utf8)
    }

    /// GGUF keeps the weights at multiples of 32 bytes.
    private static func padding(after count: Int) -> Data {
        Data(count: (32 - count % 32) % 32)
    }
}
