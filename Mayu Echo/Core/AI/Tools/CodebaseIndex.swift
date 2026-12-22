import CryptoKit
import Foundation
import NaturalLanguage

/// Finds code by what it does, not only by exact text, as Cursor's codebase search does.
///
/// Each file is split into overlapping sections. A section is found two ways at once: by
/// meaning, with the sentence embeddings built into macOS, and by words, with identifiers
/// split into words ("saveChatMessages" is "save chat messages"). The two rankings are
/// combined. It all runs on this Mac: nothing is downloaded and nothing leaves it.
///
/// The words are indexed when a project is opened, which takes a second or so, and after that
/// only files that changed are read again. Meanings cost about a hundred times as much, so
/// they're only worked out once the agent searches: the likeliest sections at once, and the
/// rest in the background afterwards. They're kept on disk, so it's done once per section.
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
        /// Its first lines, for the result.
        let preview: String
        /// How many times each word appears, in order of the words' numbers.
        let terms: [Term]
        let length: Int
        /// What's compared by meaning, as words. Empty once it has been, to save memory.
        var embeddingText: String
        let embeddingKey: EmbeddingStore.Key
        /// Nil until it's worked out, or if there's no embedding to compare with.
        var vector: [Float]?

        func count(of word: UInt32) -> Int? {
            var low = 0
            var high = terms.count

            while low < high {
                let middle = (low + high) / 2

                if terms[middle].word < word {
                    low = middle + 1
                } else {
                    high = middle
                }
            }

            return low < terms.count && terms[low].word == word ? Int(terms[low].count) : nil
        }
    }

    /// A word by its number in `vocabulary`. A project's sections share most of their words, and
    /// with the words themselves in each, the index took ten times the memory.
    private struct Term {
        let word: UInt32
        let count: UInt32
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
    /// Sections compared by meaning. In a bigger project, the files changed last come first.
    private static let maximumEmbeddedSections = 4_000
    /// Embedded during a search that finds them without a vector. Enough for all of a small
    /// project, and about a second's work in a big one.
    private static let embeddedWhileSearching = 48

    private let lock = NSLock()
    private var files: [String: FileEntry] = [:]
    private var vocabulary: [String: UInt32] = [:]
    /// Vectors worked out before, in this session or an earlier one.
    private let store: EmbeddingStore
    private var isEmbeddingInBackground = false
    nonisolated(unsafe) private static var indexes: [String: CodebaseIndex] = [:]
    /// Projects by when their index was last used, most recent last.
    nonisolated(unsafe) private static var recentRoots: [String] = []
    private static let indexesLock = NSLock()
    /// An index can take tens of megabytes, so only the latest few projects keep theirs, and none
    /// do when the Mac runs short of memory.
    private static let keptIndexes = 3
    nonisolated(unsafe) private static var memoryPressure: DispatchSourceMemoryPressure?

    init(projectRoot: String) {
        store = EmbeddingStore(projectRoot: projectRoot)
    }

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

            if memoryPressure == nil {
                let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
                source.setEventHandler { dropAll() }
                source.activate()
                memoryPressure = source
            }

            let index = CodebaseIndex(projectRoot: projectRoot)
            indexes[projectRoot] = index
            return index
        }
    }

    /// They're built again when they're next needed.
    private static func dropAll() {
        indexesLock.withLock {
            indexes = [:]
            recentRoots = []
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
        var sections = update(files)
        let words = Self.words(in: query)
        let queryVector = Self.vector(for: Self.embeddingText(for: query))

        guard !sections.isEmpty, !words.isEmpty || queryVector != nil else {
            return []
        }

        let byWords = rankByWords(sections, words: words)

        if queryVector != nil {
            embedLikeliest(&sections, byWords: byWords)
            embedTheRestInBackground()
        }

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
                preview: section.preview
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
                // Each file's text is let go of before the next is read.
                autoreleasepool {
                    guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                          let size = (attributes[.size] as? NSNumber)?.intValue,
                          let modified = attributes[.modificationDate] as? Date,
                          size <= Self.maximumFileBytes else {
                        files[path] = nil
                        return
                    }

                    if let entry = files[path], entry.modified == modified, entry.size == size {
                        return
                    }

                    total -= files[path]?.sections.count ?? 0

                    guard total < Self.maximumSections else {
                        files[path] = nil
                        return
                    }

                    guard let data = ProjectFileAccess.boundedData(atPath: path, maxBytes: Self.maximumFileBytes),
                          !data.prefix(8_192).contains(0),
                          let text = String(data: data, encoding: .utf8) else {
                        // Remembered as having nothing to search, so pictures and other files that
                        // aren't text aren't read again on every search, until they change.
                        files[path] = FileEntry(modified: modified, size: size, sections: [])
                        return
                    }

                    var sections = self.sections(of: text, path: path)

                    for index in sections.indices {
                        if let vector = store.vector(for: sections[index].embeddingKey) {
                            sections[index].vector = vector
                            sections[index].embeddingText = ""
                        }
                    }

                    files[path] = FileEntry(modified: modified, size: size, sections: sections)
                    total += sections.count
                }
            }

            return files.keys.sorted().flatMap { files[$0]?.sections ?? [] }
        }
    }

    // MARK: - Meanings

    /// Works out the vectors of the sections most likely to be wanted, for the search under way:
    /// those with the query's words, then others.
    private func embedLikeliest(_ sections: inout [Section], byWords: [Int]) {
        var chosen: [Int] = []

        for index in byWords where chosen.count < Self.embeddedWhileSearching && !sections[index].embeddingText.isEmpty {
            chosen.append(index)
        }

        let alreadyChosen = Set(chosen)

        for index in sections.indices where chosen.count < Self.embeddedWhileSearching {
            if !sections[index].embeddingText.isEmpty, !alreadyChosen.contains(index) {
                chosen.append(index)
            }
        }

        guard !chosen.isEmpty else {
            return
        }

        let vectors = Self.vectors(for: chosen.map { sections[$0].embeddingText }, workers: 4)

        for (index, vector) in zip(chosen, vectors) {
            sections[index].vector = vector
            sections[index].embeddingText = ""
        }

        keep(Dictionary(zip(chosen.map { sections[$0].embeddingKey }, vectors)) { first, _ in first })
    }

    /// Works out the other vectors a few at a time, resting between them, so the rest of the app
    /// and any model running on this Mac keep the processor. It ends with the index.
    private func embedTheRestInBackground() {
        let shouldStart = lock.withLock {
            guard !isEmbeddingInBackground else {
                return false
            }

            isEmbeddingInBackground = true
            return true
        }

        guard shouldStart else {
            return
        }

        DispatchQueue.global(qos: .background).async { [weak self] in
            var batches = 0

            // Taken up again at the next search if this stops early to spare the Mac.
            while !ProcessInfo.processInfo.isLowPowerModeEnabled,
                  ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue,
                  let batch = self?.nextBatch(), !batch.isEmpty {
                let started = Date()

                autoreleasepool {
                    // One worker keeps about two cores busy: the embedding has threads of its own.
                    let vectors = Self.vectors(for: batch.map(\.text), workers: 1)
                    self?.keep(Dictionary(zip(batch.map(\.key), vectors)) { first, _ in first })
                }

                // Twice as long as it worked, which leaves it under one core on average.
                Thread.sleep(forTimeInterval: min(Date().timeIntervalSince(started) * 2, 5))

                batches += 1

                // So that quitting partway doesn't lose it all.
                if batches.isMultiple(of: 32) {
                    self?.store.save()
                }
            }

            self?.finishEmbeddingInBackground()
        }
    }

    private func finishEmbeddingInBackground() {
        let wanted = lock.withLock {
            isEmbeddingInBackground = false
            return Set(files.values.lazy.flatMap(\.sections).map(\.embeddingKey))
        }

        store.save(keeping: wanted)
    }

    private func nextBatch() -> [(key: EmbeddingStore.Key, text: String)] {
        lock.withLock {
            var batch: [EmbeddingStore.Key: String] = [:]
            var embedded = 0

            for file in files.values.sorted(by: { $0.modified > $1.modified }) {
                for section in file.sections {
                    if section.embeddingText.isEmpty {
                        embedded += 1
                    } else if batch.count < 16 {
                        batch[section.embeddingKey] = section.embeddingText
                    }
                }
            }

            return embedded < Self.maximumEmbeddedSections ? batch.map { ($0.key, $0.value) } : []
        }
    }

    /// Gives the sections their vectors. By what was embedded, not where it was: the file may
    /// have changed meanwhile. A section with none, because its words mean nothing to the
    /// embedding, isn't tried again.
    private func keep(_ vectors: [EmbeddingStore.Key: [Float]?]) {
        store.add(vectors.compactMapValues { $0 })

        lock.withLock {
            for (path, file) in files {
                for index in file.sections.indices {
                    if !file.sections[index].embeddingText.isEmpty, let vector = vectors[file.sections[index].embeddingKey] {
                        files[path]?.sections[index].vector = vector
                        files[path]?.sections[index].embeddingText = ""
                    }
                }
            }
        }
    }

    private static func vectors(for texts: [String], workers: Int) -> [[Float]?] {
        // Each worker loads the embedding model, so no more of them than there's work for.
        let workers = max(1, min(ProcessInfo.processInfo.activeProcessorCount, workers, texts.count))
        // Each worker writes only its own places in it.
        nonisolated(unsafe) let results = UnsafeMutableBufferPointer<[Float]?>.allocate(capacity: texts.count)
        results.initialize(repeating: nil)
        defer {
            results.deinitialize()
            results.deallocate()
        }

        // Each worker has its own embedding, so they don't wait for each other.
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            guard let embedding = NLEmbedding.sentenceEmbedding(for: .english) else {
                return
            }

            for index in stride(from: worker, to: texts.count, by: workers) where !texts[index].isEmpty {
                results[index] = embedding.vector(for: texts[index])?.map(Float.init)
            }
        }

        return Array(results)
    }

    /// Indexes the words ahead of the first search, at low priority, so the agent doesn't wait.
    func warmUp(files paths: [String]) {
        _ = update(paths)
    }

    /// Must be called with the lock held.
    private func sections(of text: String, path: String) -> [Section] {
        let lines = text.components(separatedBy: "\n")

        // Minified files are one huge line, and searching them by meaning finds nothing useful.
        if lines.contains(where: { $0.count > 2_000 }) {
            return []
        }

        let name = (path as NSString).lastPathComponent
        // The file's name and folders say a lot about what's in it, so they count three times.
        let pathWords = Self.words(in: path.components(separatedBy: "/").suffix(3).joined(separator: " "))
        var sections: [Section] = []
        var start = 0

        repeat {
            let end = min(start + Self.linesPerSection, lines.count)
            let sectionLines = lines[start..<end]
            let body = sectionLines.joined(separator: "\n")

            if !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let words = pathWords + pathWords + pathWords + Self.words(in: body)
                let terms = Dictionary(words.map { (number(of: $0), UInt32(1)) }, uniquingKeysWith: +)
                    .map { Term(word: $0.key, count: $0.value) }
                    .sorted { $0.word < $1.word }
                let embeddingText = Self.embeddingText(for: name + "\n" + Self.meaningfulLines(of: sectionLines))

                sections.append(Section(
                    path: path,
                    startLine: start + 1,
                    endLine: end,
                    preview: Self.preview(of: sectionLines, startLine: start + 1),
                    terms: terms,
                    length: words.count,
                    embeddingText: embeddingText,
                    embeddingKey: EmbeddingStore.key(for: embeddingText),
                    vector: nil
                ))
            }

            start += Self.linesBetweenSections
        } while start < lines.count

        return sections
    }

    private func number(of word: String) -> UInt32 {
        if let number = vocabulary[word] {
            return number
        }

        let number = UInt32(vocabulary.count)
        vocabulary[word] = number
        return number
    }

    // MARK: - Ranking

    /// BM25, the usual way of ranking by words.
    private func rankByWords(_ sections: [Section], words: [String]) -> [Int] {
        // A word the project doesn't have can't be in any section.
        let unique = lock.withLock { Set(words.compactMap { vocabulary[$0] }) }

        guard !unique.isEmpty else {
            return []
        }

        let count = Double(sections.count)
        let averageLength = max(1, Double(sections.reduce(0) { $0 + $1.length }) / count)
        var documentFrequency: [UInt32: Int] = [:]

        for section in sections {
            for word in unique where section.count(of: word) != nil {
                documentFrequency[word, default: 0] += 1
            }
        }

        var scored: [(Int, Double)] = []

        for (index, section) in sections.enumerated() {
            var score = 0.0

            for word in unique {
                guard let frequency = section.count(of: word), let documents = documentFrequency[word] else {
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

    private static func preview(of lines: ArraySlice<String>, startLine: Int) -> String {
        lines
            .prefix(10)
            .enumerated()
            .map { "\(startLine + $0.offset)\t\($0.element)" }
            .joined(separator: "\n")
    }
}

/// The vectors of a project's sections, kept in the Caches folder. Each is stored under what was
/// embedded, so it's found again wherever that moves to, and never used for something else.
nonisolated final class EmbeddingStore: @unchecked Sendable {
    typealias Key = Data

    /// Goes up when what's embedded, or the file's layout, changes.
    private static let version: UInt32 = 1
    private static let keyLength = 16

    private let lock = NSLock()
    private let url: URL?
    /// Nil until it's first needed.
    private var vectors: [Key: [Float]]?
    private var hasChanges = false

    init(projectRoot: String, folder: URL? = EmbeddingStore.defaultFolder) {
        url = folder?.appendingPathComponent(Self.name(for: projectRoot) + ".vectors")
    }

    static var defaultFolder: URL? {
        let caches = AppEnvironment.isRunningTests
            ? FileManager.default.temporaryDirectory
            : FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        return caches?.appendingPathComponent("CodeIndex", isDirectory: true)
    }

    /// Projects not searched for this long lose their file.
    private static let maximumAge: TimeInterval = 60 * 24 * 60 * 60

    private static func removeOldFiles(in folder: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []

        for file in files {
            if let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               modified < Date() - maximumAge {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    static func key(for text: String) -> Key {
        Data(SHA256.hash(data: Data(text.utf8)).prefix(keyLength))
    }

    private static func name(for projectRoot: String) -> String {
        SHA256.hash(data: Data(projectRoot.utf8)).prefix(keyLength).map { String(format: "%02x", $0) }.joined()
    }

    func vector(for key: Key) -> [Float]? {
        lock.withLock {
            loadIfNeeded()
            return vectors?[key]
        }
    }

    func add(_ added: [Key: [Float]]) {
        guard !added.isEmpty else {
            return
        }

        lock.withLock {
            loadIfNeeded()
            vectors?.merge(added) { $1 }
            hasChanges = true
        }
    }

    /// Writes the vectors, if there are new ones. Given the ones still wanted, the rest are let
    /// go of, so changing a project doesn't make its file grow for ever.
    func save(keeping wanted: Set<Key>? = nil) {
        lock.withLock {
            guard hasChanges, let url, var kept = vectors else {
                return
            }

            if let wanted {
                kept = kept.filter { wanted.contains($0.key) }
                vectors = kept
            }

            let dimension = kept.values.first?.count ?? 0
            var data = Data()
            data.reserveCapacity(8 + kept.count * (Self.keyLength + dimension * 4))
            withUnsafeBytes(of: Self.version.littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(dimension).littleEndian) { data.append(contentsOf: $0) }

            for (key, vector) in kept where vector.count == dimension {
                data.append(key)
                vector.withUnsafeBytes { data.append(contentsOf: $0) }
            }

            // Only a cache: if it can't be written, it's worked out again.
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

            if (try? data.write(to: url, options: .atomic)) != nil {
                hasChanges = false
            }

            Self.removeOldFiles(in: url.deletingLastPathComponent())
        }
    }

    /// Must be called with the lock held.
    private func loadIfNeeded() {
        guard vectors == nil else {
            return
        }

        var loaded: [Key: [Float]] = [:]
        defer { vectors = loaded }

        guard let url, let data = try? Data(contentsOf: url), data.count > 8 else {
            return
        }

        data.withUnsafeBytes { bytes in
            let version = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            let dimension = Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self)))
            let recordLength = Self.keyLength + dimension * 4

            // Anything else was cut short, or is from another version.
            guard version == Self.version, (1...4_096).contains(dimension), (data.count - 8) % recordLength == 0 else {
                return
            }

            for start in stride(from: 8, to: data.count, by: recordLength) {
                let key = Data(bytes[start..<(start + Self.keyLength)])
                loaded[key] = [Float](unsafeUninitializedCapacity: dimension) { buffer, count in
                    UnsafeMutableRawBufferPointer(buffer).copyMemory(
                        from: UnsafeRawBufferPointer(rebasing: bytes[(start + Self.keyLength)..<(start + recordLength)])
                    )
                    count = dimension
                }
            }
        }
    }
}
