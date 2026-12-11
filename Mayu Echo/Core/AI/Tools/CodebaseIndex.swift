import Foundation
import NaturalLanguage

/// Finds code by what it does, not only by exact text, as Cursor's codebase search does.
///
/// Each file is split into overlapping sections. A section is found two ways at once: by
/// meaning, with the sentence embeddings built into macOS, and by words, with identifiers
/// split into words ("saveChatMessages" is "save chat messages"). The two rankings are
/// combined. It all runs on this Mac: nothing is downloaded and nothing leaves it.
///
/// The index is built the first time a project is searched, and after that only files that
/// changed are read again.
nonisolated final class CodebaseIndex: @unchecked Sendable {
    struct Result: Equatable, Sendable {
        let path: String
        /// Counting from 1.
        let startLine: Int
        let endLine: Int
        let preview: String
    }

    private struct Section {
        let path: String
        let startLine: Int
        let endLine: Int
        let text: String
        /// How many times each word appears.
        let terms: [String: Int]
        let length: Int
        /// What's compared by meaning, as words.
        let embeddingText: String
        /// Nil if there's no embedding to compare with.
        var vector: [Float]?
    }

    private struct FileEntry {
        let modified: Date
        let size: Int
        var sections: [Section]
    }

    static let linesPerSection = 40
    static let linesBetweenSections = 30
    private static let maximumFileBytes = 1_000_000
    private static let maximumSections = 15_000

    private let lock = NSLock()
    private var files: [String: FileEntry] = [:]
    nonisolated(unsafe) private static var indexes: [String: CodebaseIndex] = [:]
    /// Projects by when their index was last used, most recent last.
    nonisolated(unsafe) private static var recentRoots: [String] = []
    private static let indexesLock = NSLock()
    /// An index can take tens of megabytes, so only the latest few projects keep theirs.
    private static let keptIndexes = 3

    /// One index for each of the projects used most recently.
    static func shared(for projectRoot: String) -> CodebaseIndex {
        indexesLock.withLock {
            recentRoots.removeAll { $0 == projectRoot }
            recentRoots.append(projectRoot)

            while recentRoots.count > keptIndexes {
                indexes[recentRoots.removeFirst()] = nil
            }

            if let index = indexes[projectRoot] {
                return index
            }

            let index = CodebaseIndex()
            indexes[projectRoot] = index
            return index
        }
    }

    /// Whether this Mac can compare meanings. Without it, the search is by words only.
    static var hasEmbeddings: Bool {
        embedding != nil
    }

    nonisolated(unsafe) private static let embedding: NLEmbedding? = NLEmbedding.sentenceEmbedding(for: .english)
    private static let embeddingLock = NSLock()

    // MARK: - Searching

    /// The sections that best match the query.
    ///
    /// - Parameter files: The project's files, from the same walk `find_files` uses.
    func search(_ query: String, in files: [String], projectRoot: String, limit: Int = 8) -> [Result] {
        let sections = update(files)
        let words = Self.words(in: query)
        let queryVector = Self.vector(for: Self.embeddingText(for: query))

        guard !sections.isEmpty, !words.isEmpty || queryVector != nil else {
            return []
        }

        let byWords = Self.rankByWords(sections, words: words)
        let byMeaning = queryVector.map { Self.rankByMeaning(sections, query: $0) } ?? []

        // Reciprocal rank fusion: a section near the top of either list rises.
        var scores: [Int: Double] = [:]

        for (rank, index) in byWords.prefix(60).enumerated() {
            scores[index, default: 0] += 1 / Double(60 + rank)
        }

        for (rank, index) in byMeaning.prefix(60).enumerated() {
            scores[index, default: 0] += 1 / Double(60 + rank)
        }

        var perFile: [String: Int] = [:]
        var results: [Result] = []

        for (index, _) in scores.sorted(by: { $0.value > $1.value }) {
            let section = sections[index]

            // At most two sections from one file, so one big file can't fill the list.
            guard perFile[section.path, default: 0] < 2 else {
                continue
            }

            perFile[section.path, default: 0] += 1
            results.append(Result(
                path: ProjectFileAccess.relativePath(section.path, projectRoot: projectRoot),
                startLine: section.startLine,
                endLine: section.endLine,
                preview: Self.preview(of: section)
            ))

            if results.count >= limit {
                break
            }
        }

        return results
    }

    /// How many files and sections are indexed.
    var size: (files: Int, sections: Int) {
        lock.withLock {
            // Files that aren't text are remembered, but not counted.
            (files.values.count { !$0.sections.isEmpty }, files.values.reduce(0) { $0 + $1.sections.count })
        }
    }

    // MARK: - Building

    /// Reads files that are new or changed, drops ones that are gone, and returns every section.
    private func update(_ paths: [String]) -> [Section] {
        lock.withLock {
            let wanted = Set(paths)
            files = files.filter { wanted.contains($0.key) }
            var total = files.values.reduce(0) { $0 + $1.sections.count }

            for path in paths {
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                      let size = (attributes[.size] as? NSNumber)?.intValue,
                      let modified = attributes[.modificationDate] as? Date,
                      size <= Self.maximumFileBytes else {
                    files[path] = nil
                    continue
                }

                if let entry = files[path], entry.modified == modified, entry.size == size {
                    continue
                }

                total -= files[path]?.sections.count ?? 0

                guard total < Self.maximumSections else {
                    files[path] = nil
                    continue
                }

                guard let data = ProjectFileAccess.boundedData(atPath: path, maxBytes: Self.maximumFileBytes),
                      !data.prefix(8_192).contains(0),
                      let text = String(data: data, encoding: .utf8) else {
                    // Remembered as having nothing to search, so pictures and other files that
                    // aren't text aren't read again on every search, until they change.
                    files[path] = FileEntry(modified: modified, size: size, sections: [])
                    continue
                }

                let sections = Self.sections(of: text, path: path)
                files[path] = FileEntry(modified: modified, size: size, sections: sections)
                pendingEmbeddings.append(path)
                total += sections.count
            }

            embedPendingSections()
            return files.keys.sorted().flatMap { files[$0]?.sections ?? [] }
        }
    }

    /// Files whose sections haven't been embedded yet.
    private var pendingEmbeddings: [String] = []

    /// Embeds the new sections on every core at once. Must be called with the lock held.
    private func embedPendingSections() {
        let paths = pendingEmbeddings
        pendingEmbeddings = []

        guard Self.hasEmbeddings, !paths.isEmpty else {
            return
        }

        let work = paths.flatMap { path in
            (files[path]?.sections.indices ?? 0..<0).map { (path, $0) }
        }
        let texts = work.map { files[$0.0]?.sections[$0.1].embeddingText ?? "" }
        // Each worker loads the embedding model, so no more of them than there's work for.
        let workers = max(1, min(ProcessInfo.processInfo.activeProcessorCount, 8, texts.count))
        let results = UnsafeMutableBufferPointer<[Float]?>.allocate(capacity: texts.count)
        results.initialize(repeating: nil)
        defer { results.deallocate() }

        // Each worker has its own embedding, so they don't wait for each other.
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            guard let embedding = NLEmbedding.sentenceEmbedding(for: .english) else {
                return
            }

            for index in stride(from: worker, to: texts.count, by: workers) where !texts[index].isEmpty {
                results[index] = embedding.vector(for: texts[index])?.map(Float.init)
            }
        }

        for (offset, item) in work.enumerated() {
            files[item.0]?.sections[item.1].vector = results[offset]
        }
    }

    /// Builds the index ahead of the first search, at low priority, so the agent doesn't wait.
    func warmUp(files paths: [String]) {
        _ = update(paths)
    }

    private static func sections(of text: String, path: String) -> [Section] {
        let lines = text.components(separatedBy: "\n")

        // Minified files are one huge line, and searching them by meaning finds nothing useful.
        if lines.contains(where: { $0.count > 2_000 }) {
            return []
        }

        let name = (path as NSString).lastPathComponent
        // The file's name and folders say a lot about what's in it, so they count three times.
        let pathWords = words(in: path.components(separatedBy: "/").suffix(3).joined(separator: " "))
        var sections: [Section] = []
        var start = 0

        repeat {
            let end = min(start + linesPerSection, lines.count)
            let sectionLines = lines[start..<end]
            let body = sectionLines.joined(separator: "\n")

            if !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let words = pathWords + pathWords + pathWords + words(in: body)
                let terms = Dictionary(words.map { ($0, 1) }, uniquingKeysWith: +)

                sections.append(Section(
                    path: path,
                    startLine: start + 1,
                    endLine: end,
                    text: body,
                    terms: terms,
                    length: words.count,
                    embeddingText: embeddingText(for: name + "\n" + meaningfulLines(of: sectionLines)),
                    vector: nil
                ))
            }

            start += linesBetweenSections
        } while start < lines.count

        return sections
    }

    // MARK: - Ranking

    /// BM25, the usual way of ranking by words.
    private static func rankByWords(_ sections: [Section], words: [String]) -> [Int] {
        guard !words.isEmpty else {
            return []
        }

        let count = Double(sections.count)
        let averageLength = max(1, Double(sections.reduce(0) { $0 + $1.length }) / count)
        let unique = Set(words)
        var documentFrequency: [String: Int] = [:]

        for section in sections {
            for word in unique where section.terms[word] != nil {
                documentFrequency[word, default: 0] += 1
            }
        }

        var scored: [(Int, Double)] = []

        for (index, section) in sections.enumerated() {
            var score = 0.0

            for word in unique {
                guard let frequency = section.terms[word], let documents = documentFrequency[word] else {
                    continue
                }

                let inverse = log(1 + (count - Double(documents) + 0.5) / (Double(documents) + 0.5))
                let tf = Double(frequency)
                score += inverse * (tf * 2.2) / (tf + 1.2 * (0.25 + 0.75 * Double(section.length) / averageLength))
            }

            if score > 0 {
                scored.append((index, score))
            }
        }

        return scored.sorted { $0.1 > $1.1 }.map(\.0)
    }

    private static func rankByMeaning(_ sections: [Section], query: [Float]) -> [Int] {
        sections.enumerated()
            .compactMap { index, section in
                section.vector.map { (index, cosine($0, query)) }
            }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
    }

    private static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0

        for index in 0..<min(a.count, b.count) {
            dot += a[index] * b[index]
            normA += a[index] * a[index]
            normB += b[index] * b[index]
        }

        return normA > 0 && normB > 0 ? dot / (normA.squareRoot() * normB.squareRoot()) : 0
    }

    // MARK: - Text

    /// Lowercase words, with identifiers split: "saveChatMessages" and "save_chat_messages"
    /// are both "save", "chat", "messages".
    static func words(in text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var previous: Character?

        func flush() {
            if current.count >= 2 {
                words.append(current.lowercased())
            }

            current = ""
        }

        for character in text {
            guard character.isLetter || character.isNumber else {
                flush()
                previous = nil
                continue
            }

            // A capital after a lowercase letter starts a new word: chatView is chat, view.
            if character.isUppercase, let previous, previous.isLowercase {
                flush()
            }

            current.append(character)
            previous = character
        }

        flush()
        return words
    }

    /// What's embedded: words rather than code, which the embedding understands better, and
    /// few of them. It's far quicker, and a short description matches a question better than
    /// a page of code does.
    private static func embeddingText(for text: String) -> String {
        String(words(in: text).joined(separator: " ").prefix(400))
    }

    private static let declarationWords: Set<String> = [
        "func", "class", "struct", "enum", "protocol", "extension", "actor", "var", "let", "case",
        "def", "function", "const", "interface", "type", "fn", "impl", "trait", "module", "export", "public", "private"
    ]

    /// The lines that say what a section is about: comments and declarations.
    private static func meaningfulLines(of lines: ArraySlice<String>) -> String {
        lines.filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("//") || trimmed.hasPrefix("#") || trimmed.hasPrefix("*") || trimmed.hasPrefix("/*") || trimmed.hasPrefix("\"\"\"") {
                return true
            }

            let firstWords = trimmed.split(separator: " ", maxSplits: 3).prefix(3).map { $0.lowercased() }
            return firstWords.contains { declarationWords.contains($0) }
        }
        .joined(separator: "\n")
    }

    private static func vector(for text: String) -> [Float]? {
        guard let embedding, !text.isEmpty else {
            return nil
        }

        return embeddingLock.withLock {
            embedding.vector(for: text)?.map(Float.init)
        }
    }

    private static func preview(of section: Section) -> String {
        section.text
            .components(separatedBy: "\n")
            .prefix(10)
            .enumerated()
            .map { "\(section.startLine + $0.offset)\t\($0.element)" }
            .joined(separator: "\n")
    }
}
