//
//  Mayu_EchoApp.swift
//  Mayu Echo
//
//  Created by Vasanth on 06/05/26.
//

import AppKit
import SwiftUI
import SwiftData

@main
struct Mayu_EchoApp: App {
    @NSApplicationDelegateAdaptor(MayuAppDelegate.self) private var appDelegate
    @StateObject private var appSettings = AppSettings()

    init() {
        // Before anything reads the model list.
        if !AppEnvironment.isRunningTests {
            let downloader = HuggingFaceModelDownloader()

            LLMModelCatalog.keepDownloadedRetiredModels { model in
                switch model.provider {
                case .mlx: downloader.modelWithLocalStatus(model).isDownloaded
                case .llamaCpp: downloader.ggufModelWithLocalStatus(model).isDownloaded
                case .api: false
                }
            }
        }
    }

    var sharedModelContainer: ModelContainer = {
        let schema = Schema([
            Item.self,
            ChatFolder.self,
            ChatMessageRecord.self,
        ])
        let modelConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: AppEnvironment.isRunningTests)

        do {
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            // Crashing at every launch would leave no way back in. The store is moved aside,
            // never deleted, and the user is told where it is.
            guard let movedTo = MayuAppDelegate.moveAsideStore(at: modelConfiguration.url),
                  let container = try? ModelContainer(for: schema, configurations: [modelConfiguration]) else {
                fatalError("Could not create ModelContainer: \(error)")
            }

            MayuAppDelegate.storeProblem = (error.localizedDescription, movedTo)
            return container
        }
    }()

    var body: some Scene {
        WindowGroup(id: MayuCommands.mainWindowID) {
            if AppEnvironment.isRunningTests {
                Color.clear
            } else {
                ChatView()
                    .environmentObject(appSettings)
                    .preferredColorScheme(appSettings.colorScheme.swiftUIColorScheme)
            }
        }
        .commands { MayuCommands() }
        .modelContainer(sharedModelContainer)
        .defaultSize(width: 1_240, height: 820)
        .windowToolbarStyle(.unified)
    }
}

/// Asks about agents at work and unsaved changes in the file editor before quitting.
final class MayuAppDelegate: NSObject, NSApplicationDelegate {
    /// Set when the chats couldn't be opened at launch: why, and where they were moved.
    static var storeProblem: (reason: String, movedTo: URL)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !AppEnvironment.isRunningTests {
            TitleBarDoubleClick.install()
        }

        guard let problem = Self.storeProblem else {
            return
        }

        Self.storeProblem = nil

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Your chats couldn’t be opened"
        alert.informativeText = "Mayu Echo started with a new, empty list of chats. The old ones weren’t deleted: they were moved to “\(problem.movedTo.lastPathComponent)”.\n\n\(problem.reason)"
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Show in Finder")

        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([problem.movedTo])
        }
    }

    /// Moves a store that won't open, with its journal files, into a dated folder beside it.
    ///
    /// - Returns: The folder, or nil if nothing could be moved.
    static func moveAsideStore(at url: URL) -> URL? {
        let fileManager = FileManager.default

        guard fileManager.fileExists(atPath: url.path) else {
            return nil
        }

        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "-")
        let folder = url.deletingLastPathComponent()
            .appending(path: "Chats that couldn’t be opened \(stamp)", directoryHint: .isDirectory)

        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)

            for suffix in ["", "-wal", "-shm"] {
                let file = URL(filePath: url.path + suffix)

                if fileManager.fileExists(atPath: file.path) {
                    try fileManager.moveItem(at: file, to: folder.appending(path: file.lastPathComponent))
                }
            }

            return folder
        } catch {
            return nil
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // The quit dialog promises that what's been done is kept.
        ChatSessionViewModel.stopAllForQuit()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard confirmStoppingWork() else {
            return .terminateCancel
        }

        let drafts = EditorDrafts.shared

        guard !drafts.drafts.isEmpty else {
            return .terminateNow
        }

        let count = drafts.drafts.count
        let alert = NSAlert()
        alert.messageText = count == 1
            ? "Save changes to “\((drafts.drafts.keys.first! as NSString).lastPathComponent)” before quitting?"
            : "Save changes to \(count) files before quitting?"
        alert.informativeText = (["Your changes are lost if you don’t save them."] + Self.warnings(about: drafts.conflicts()))
            .joined(separator: "\n\n")
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Don’t Save")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let failed = drafts.saveAll()

            guard failed.isEmpty else {
                let problem = NSAlert()
                problem.messageText = "Some files couldn’t be saved."
                problem.informativeText = failed.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
                problem.runModal()
                return .terminateCancel
            }

            return .terminateNow
        case .alertThirdButtonReturn:
            drafts.discardAll()
            return .terminateNow
        default:
            return .terminateCancel
        }
    }

    /// What saving everything would replace or bring back, so it isn't a surprise.
    private static func warnings(about conflicts: (changed: [String], missing: [String])) -> [String] {
        func names(_ paths: [String]) -> String {
            paths.map { "“\(($0 as NSString).lastPathComponent)”" }.formatted(.list(type: .and))
        }

        var warnings: [String] = []

        if !conflicts.changed.isEmpty {
            warnings.append("\(names(conflicts.changed)) also changed on disk since you opened \(conflicts.changed.count == 1 ? "it" : "them"). Saving replaces those changes with yours.")
        }

        if !conflicts.missing.isEmpty {
            warnings.append("\(names(conflicts.missing)) \(conflicts.missing.count == 1 ? "was" : "were") deleted or moved. Saving puts \(conflicts.missing.count == 1 ? "it" : "them") back.")
        }

        return warnings
    }

    /// Quitting stops every agent and background command, so it asks first.
    ///
    /// - Returns: Whether to go on quitting.
    private func confirmStoppingWork() -> Bool {
        ChatSessionViewModel.runningWork.confirmStopping(
            title: { "Quit while \($0)?" },
            action: "Quitting",
            button: "Quit"
        )
    }
}
