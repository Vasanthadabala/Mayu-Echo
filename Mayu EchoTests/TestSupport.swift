import Foundation
import Testing
@testable import Mayu_Echo

struct TestFailure: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

/// A project folder that's deleted when the test ends.
final class TemporaryProject: Sendable {
    let root: URL

    var context: ProjectAgentContext {
        ProjectAgentContext(rootPath: root.path, bookmarkData: nil)
    }

    init(_ files: [String: String]) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mayu-tests-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        for (path, content) in files {
            write(path, content)
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func url(_ path: String) -> URL {
        root.appendingPathComponent(path)
    }

    func path(_ relativePath: String) -> String {
        url(relativePath).path
    }

    func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: self.path(path))
    }

    func read(_ path: String) -> String? {
        try? String(contentsOf: url(path), encoding: .utf8)
    }

    func write(_ path: String, _ content: String) {
        let url = url(path)

        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try content.write(to: url, atomically: false, encoding: .utf8)
        } catch {
            Issue.record("Couldn't write \(path): \(error)")
        }
    }
}

/// Checks the rules strict APIs enforce: each tool call is followed right away by exactly one
/// result, there are no other results, and no assistant message is empty.
func expectValid(_ messages: [LLMMessage], sourceLocation: SourceLocation = #_sourceLocation) {
    var expected: [String] = []

    for message in messages {
        if message.role == .tool {
            let id = message.toolCallID ?? "missing"
            #expect(expected.contains(id), "A result without a call: \(id)", sourceLocation: sourceLocation)
            expected.removeAll { $0 == id }
            continue
        }

        #expect(expected.isEmpty, "Calls without results: \(expected)", sourceLocation: sourceLocation)
        expected = []

        if message.role == .assistant {
            expected = message.toolCalls?.map(\.id) ?? []
            #expect(
                !message.content.isEmpty || !expected.isEmpty,
                "An empty assistant message",
                sourceLocation: sourceLocation
            )
        }
    }

    #expect(expected.isEmpty, "Calls without results: \(expected)", sourceLocation: sourceLocation)
}

extension ProjectGitChangeLoader {
    /// The project's changes, read afresh.
    static func loadSnapshot(projectPath: String, bookmarkData: Data?) -> ProjectChangesSnapshot {
        load(projectPath: projectPath, bookmarkData: bookmarkData, unless: nil)?.snapshot
            ?? ProjectChangesSnapshot(projectPath: projectPath)
    }

    /// Every line of each file in the diff.
    static func parseDiff(_ diff: String) -> [String: [ProjectDiffLine]] {
        parseDiff(diff, maximumLinesPerFile: .max).mapValues(\.lines)
    }
}
