import Foundation
import Testing
@testable import Mayu_Echo

struct BackgroundCommandTests {
    private func waitUntil(_ seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)

        while !condition() {
            guard Date() < deadline else {
                throw TestFailure("Timed out")
            }

            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test func readsOnlyWhatsNewEachTime() async throws {
        let project = try TemporaryProject([:])
        let command = BackgroundCommand(id: "bg1", command: "echo one; sleep 0.4; echo two")
        try command.start(workingDirectoryPath: project.context.rootPath, bookmarkData: nil)

        try await waitUntil { command.read(onlyNew: false, limit: 1_000).contains("one") }
        try await waitUntil { !command.isRunning }

        let all = command.read(onlyNew: false, limit: 1_000)
        #expect(all.hasPrefix("bg1 exited with code 0"))
        #expect(all.contains("one") && all.contains("two"))
        #expect(command.read(onlyNew: true, limit: 1_000).contains("(No new output.)"))
    }

    @Test func stoppingEndsWhatItStarted() async throws {
        let project = try TemporaryProject([:])
        let command = BackgroundCommand(id: "bg2", command: "sleep 30 & sleep 30; touch should-not-exist.txt")
        try command.start(workingDirectoryPath: project.context.rootPath, bookmarkData: nil)
        #expect(command.isRunning)

        command.stop()
        try await waitUntil { !command.isRunning }

        #expect(command.snapshot.wasStopped)
        #expect(command.read(onlyNew: false, limit: 100).hasPrefix("bg2 was stopped"))
        #expect(!project.exists("should-not-exist.txt"))
    }

    @Test func keepsOnlyTheEndOfLongOutput() async throws {
        let project = try TemporaryProject([:])
        let command = BackgroundCommand(id: "bg3", command: "for i in $(seq 1 20000); do echo line-$i-padding-padding; done")
        try command.start(workingDirectoryPath: project.context.rootPath, bookmarkData: nil)
        try await waitUntil(20) { !command.isRunning }
        // The readability handler may still be delivering the last chunk.
        try await waitUntil { command.read(onlyNew: false, limit: 300).contains("line-20000-") }

        let shown = command.read(onlyNew: false, limit: 300)
        #expect(shown.contains("earlier characters not shown"))
        #expect(shown.count < 600)
    }

    @Test func backgroundCommandsAreListedAsTasks() {
        let start = Date().addingTimeInterval(-30)
        let running = BackgroundCommand.Snapshot(id: "bg1", command: "npm run dev", startedAt: start, endedAt: nil, exitCode: nil, wasStopped: false, outputTail: "ready")
        let ended = BackgroundCommand.Snapshot(id: "bg2", command: "npm test -- --watch", startedAt: start, endedAt: Date(), exitCode: 1, wasStopped: false, outputTail: "")

        let tasks = ChatTasks.make(messages: [], isWorking: false, progress: nil, todos: [], liveCommand: nil, needsApproval: false, backgroundCommands: [running, ended])

        #expect(tasks.running.map(\.id) == ["background:bg1"])
        #expect(tasks.running.first?.title == "npm run dev")
        #expect(tasks.finished.first?.id == "background:bg2")
        #expect(tasks.finished.first?.status == .failed)
    }
}
