    //
//  Mayu_EchoApp.swift
//  Mayu Echo
//
//  Created by Vasanth on 06/05/26.
//

import SwiftUI
import SwiftData

@main
struct Mayu_EchoApp: App {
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
