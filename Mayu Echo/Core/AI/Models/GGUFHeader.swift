import Foundation

/// The details at the start of a GGUF file, the format llama.cpp uses for models.
///
/// Models are downloaded from the internet, so the file may be damaged or malicious. Every
/// length is checked before it's used.
nonisolated struct GGUFHeader: Equatable, Sendable {
    let contextLength: Int?
    let bytesPerToken: Int?

    /// The details come before the model's vocabulary, which can be several megabytes, so
    /// only the start of the file is needed.
    private static let bytesToRead = 1_048_576
    private static let maximumEntries = 10_000

    init?(fileAt url: URL) {
        guard let file = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? file.close() }

        guard let data = try? file.read(upToCount: Self.bytesToRead) else {
            return nil
        }
        self.init(data: data)
    }

    init?(data: Data) {
        var reader = Reader(data: data)

        // Version 1 used a different layout, and hasn't been used since 2023.
        guard reader.bytes(4) == Data("GGUF".utf8),
              let version = reader.integer(UInt32.self), (2...100).contains(version),
              reader.integer(UInt64.self) != nil,
              let entries = reader.integer(UInt64.self), entries <= Self.maximumEntries else {
            return nil
        }

        var architecture: String?
        var numbers: [String: Int] = [:]

        for _ in 0..<entries {
            guard let key = reader.string(), !key.hasPrefix("tokenizer."),
                  let type = reader.integer(UInt32.self),
                  let value = reader.value(ofType: type) else {
                // The end of the details, or of what was read.
                break
            }

            switch value {
            case .text(let text) where key == "general.architecture":
                architecture = text
            case .number(let number):
                numbers[key] = number
            case .text, .other:
                break
            }
        }

        guard let architecture else {
            return nil
        }

        func number(_ name: String) -> Int? {
            numbers["\(architecture).\(name)"].flatMap { $0 > 0 ? $0 : nil }
        }

        let heads = number("attention.head_count")
        let headSize = number("attention.key_length") ?? number("embedding_length").flatMap { size in
            heads.map { size / $0 }
        }

        contextLength = number("context_length")
        bytesPerToken = ModelMemory.bytesPerToken(
            layers: number("block_count"),
            // Without its own number, every head counts.
            keyValueHeads: number("attention.head_count_kv") ?? heads,
            headSize: headSize
        )
    }

    private enum Value {
        case number(Int)
        case text(String)
        case other
    }

    private struct Reader {
        let data: Data
        private var offset: Int

        init(data: Data) {
            self.data = data
            offset = data.startIndex
        }

        mutating func bytes(_ count: Int) -> Data? {
            guard count >= 0, count <= data.endIndex - offset else {
                return nil
            }
            defer { offset += count }
            return data[offset..<(offset + count)]
        }

        mutating func integer<T: FixedWidthInteger>(_ type: T.Type) -> T? {
            guard let bytes = bytes(MemoryLayout<T>.size) else {
                return nil
            }
            // Read a byte at a time, because values may not start at an aligned address.
            return bytes.reversed().reduce(T.zero) { ($0 << 8) | T(truncatingIfNeeded: $1) }
        }

        mutating func string() -> String? {
            guard let length = integer(UInt64.self).flatMap(Int.init(exactly:)),
                  let bytes = bytes(length) else {
                return nil
            }
            return String(data: bytes, encoding: .utf8)
        }

        private static func size(ofType type: UInt32) -> Int? {
            switch type {
            case 0, 1, 7: return 1
            case 2, 3: return 2
            case 4, 5, 6: return 4
            case 10, 11, 12: return 8
            default: return nil
            }
        }

        /// Nil if it's damaged, or continues past what was read.
        mutating func value(ofType type: UInt32) -> Value? {
            switch type {
            case 4:
                return integer(UInt32.self).map { .number(Int($0)) }
            case 5:
                return integer(Int32.self).map { .number(Int($0)) }
            case 10:
                return integer(UInt64.self).map { Int(exactly: $0).map(Value.number) ?? .other }
            case 11:
                return integer(Int64.self).map { .number(Int($0)) }
            case 8:
                return string().map(Value.text)
            case 9:
                return array()
            default:
                return Self.size(ofType: type).flatMap { bytes($0) }.map { _ in .other }
            }
        }

        /// Some models use a different number of heads in each layer. The largest is used,
        /// so the estimate is never too low.
        private mutating func array() -> Value? {
            guard let type = integer(UInt32.self),
                  let count = integer(UInt64.self).flatMap(Int.init(exactly:)) else {
                return nil
            }

            if let size = Self.size(ofType: type), [UInt32(4), 5].contains(type), count <= 10_000 {
                var largest = 0

                for _ in 0..<count {
                    guard let bytes = bytes(size) else {
                        return nil
                    }
                    let number = bytes.reversed().reduce(UInt32.zero) { ($0 << 8) | UInt32($1) }
                    largest = max(largest, type == 5 ? Int(Int32(bitPattern: number)) : Int(number))
                }

                return .number(largest)
            }

            if let size = Self.size(ofType: type) {
                let (total, overflow) = size.multipliedReportingOverflow(by: count)
                return overflow ? nil : bytes(total).map { _ in .other }
            }

            // Short lists of text, like a model's tags, often come before the details needed.
            guard type == 8, count <= 10_000 else {
                return nil
            }

            for _ in 0..<count {
                guard let length = integer(UInt64.self).flatMap(Int.init(exactly:)), bytes(length) != nil else {
                    return nil
                }
            }

            return .other
        }
    }
}
