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

    /// The largest context, up to `limit`, that should fit in memory with the model.
    ///
    /// It's allowed about two thirds of the Mac's memory, which is roughly what macOS lets
    /// the GPU use. That also leaves some for other apps.
    func contextLength(upTo limit: Int, physicalMemory: UInt64) -> Int {
        let workingSpace = 1_000_000_000.0
        let available = Double(physicalMemory) * 2 / 3 - workingSpace - Double(modelBytes)
        let tokens = available / Double(bytesPerToken)
        let sizes = [4_096, 8_192, 16_384, 32_768].filter { $0 < limit } + [limit]

        return sizes.last { Double($0) <= tokens } ?? sizes[0]
    }
}
