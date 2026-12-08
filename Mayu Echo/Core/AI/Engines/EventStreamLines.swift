import Foundation

/// The lines of a server's event stream, split only at a line feed (with a carriage return
/// before it, if there is one), as the event stream format says.
///
/// `AsyncBytes.lines` also splits at Unicode's other line breaks (U+2028, U+2029 and U+0085).
/// JSON may hold those as they are, so an event whose text had one arrived as two halves that
/// couldn't be read, and that part of the reply, or of a tool call, was lost.
///
/// Empty lines are left out, as `lines` leaves them out.
nonisolated struct EventStreamLines<Base: AsyncSequence>: AsyncSequence where Base.Element == UInt8 {
    typealias Element = String

    let base: Base

    nonisolated struct AsyncIterator: AsyncIteratorProtocol {
        var iterator: Base.AsyncIterator
        private var isFinished = false

        init(iterator: Base.AsyncIterator) {
            self.iterator = iterator
        }

        mutating func next() async throws -> String? {
            try await next(isolation: nil)
        }

        /// Reads on whichever actor the caller is on, as the bytes underneath do.
        mutating func next(isolation actor: isolated (any Actor)?) async throws -> String? {
            guard !isFinished else {
                return nil
            }

            var line: [UInt8] = []

            while let byte = try await iterator.next(isolation: actor) {
                guard byte == 0x0A else {
                    line.append(byte)
                    continue
                }

                if line.last == 0x0D {
                    line.removeLast()
                }

                if !line.isEmpty {
                    return String(decoding: line, as: UTF8.self)
                }
            }

            isFinished = true

            if line.last == 0x0D {
                line.removeLast()
            }

            return line.isEmpty ? nil : String(decoding: line, as: UTF8.self)
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(iterator: base.makeAsyncIterator())
    }
}

extension AsyncSequence where Element == UInt8 {
    /// See `EventStreamLines`.
    nonisolated var eventStreamLines: EventStreamLines<Self> {
        EventStreamLines(base: self)
    }
}
