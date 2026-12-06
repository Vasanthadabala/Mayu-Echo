import Foundation

/// How much memory a model on this Mac needs.
nonisolated struct ModelMemory: Codable, Hashable, Sendable {
    /// The model itself. About the size of its files.
    let modelBytes: Int
    /// What each token of context adds.
    let bytesPerToken: Int

    /// - Parameter bytesPerToken: See `bytesPerToken(layers:keyValueHeads:headSize:)`.
    init?(modelBytes: Int, bytesPerToken: Int?) {
        guard modelBytes > 0, let bytesPerToken, bytesPerToken > 0 else {
            return nil
        }

        self.modelBytes = modelBytes
        self.bytesPerToken = bytesPerToken
    }

    /// A model remembers two values, a key and a value, for each layer and head. Both engines
    /// store them as 2-byte numbers. Nil if the sizes can't be right.
    static func bytesPerToken(layers: Int?, keyValueHeads: Int?, headSize: Int?) -> Int? {
        guard let layers, let keyValueHeads, let headSize,
              (1...10_000).contains(layers),
              (1...10_000).contains(keyValueHeads),
              (1...100_000).contains(headSize) else {
            return nil
        }

        return layers * keyValueHeads * headSize * 2 * 2
    }

    /// What the model and its context may use: about two thirds of the Mac's memory, which
    /// is roughly what macOS lets the GPU use, less some working space. That also leaves some
    /// for other apps.
    static func usableBytes(physicalMemory: UInt64) -> Double {
        Double(physicalMemory) * 2 / 3 - 1_000_000_000
    }

    /// Whether the model and this much context should fit in memory.
    func fits(contextLength: Int, physicalMemory: UInt64) -> Bool {
        Double(modelBytes) + Double(contextLength) * Double(bytesPerToken) <= Self.usableBytes(physicalMemory: physicalMemory)
    }

    /// The largest context, up to `limit`, that should fit in memory with the model.
    func contextLength(upTo limit: Int, physicalMemory: UInt64) -> Int {
        let available = Self.usableBytes(physicalMemory: physicalMemory) - Double(modelBytes)
        let tokens = available / Double(bytesPerToken)
        let sizes = [4_096, 8_192, 16_384, 32_768].filter { $0 < limit } + [limit]

        return sizes.last { Double($0) <= tokens } ?? sizes[0]
    }
}
