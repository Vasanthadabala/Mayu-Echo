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
            fatalError("Could not create ModelContainer: \(error)")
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

/// Asks about unsaved changes in the file editor before quitting.
final class MayuAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let drafts = EditorDrafts.shared

        guard !drafts.drafts.isEmpty else {
            return .terminateNow
        }

        let count = drafts.drafts.count
        let alert = NSAlert()
        alert.messageText = count == 1
            ? "Save changes to “\((drafts.drafts.keys.first! as NSString).lastPathComponent)” before quitting?"
            : "Save changes to \(count) files before quitting?"
        alert.informativeText = "Your changes are lost if you don’t save them."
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
}
