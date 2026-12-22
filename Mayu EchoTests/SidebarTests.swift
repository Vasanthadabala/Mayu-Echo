import Foundation
import SwiftData
import Testing
@testable import Mayu_Echo

@MainActor
struct SidebarTests {
    private let container: ModelContainer
    private let now = Date()

    init() throws {
        container = try ModelContainer(
            for: Item.self, ChatMessageRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
    }

    private func add(_ item: Item) throws -> Item {
        container.mainContext.insert(item)
        try container.mainContext.save()
        return item
    }

    private func project(_ name: String) throws -> Item {
        try add(Item(timestamp: now, title: name, isProject: true, projectPath: "/\(name)"))
    }

    private func chat(_ title: String, in project: String? = nil, daysAgo: Int = 0, isPinned: Bool = false) throws -> Item {
        let date = Calendar.current.date(byAdding: .day, value: -daysAgo, to: now) ?? now
        let chat = Item(timestamp: date, title: title, parentProjectPath: project.map { "/\($0)" })
        chat.isPinned = isPinned
        return try add(chat)
    }

    private func describe(_ entries: [SidebarEntry]) -> [String] {
        entries.map { entry in
            switch entry {
            case .section(let section, let isExpanded, _): return "# \(section.title)\(isExpanded ? "" : " (closed)")"
            case .project(let project, let isExpanded, _): return "[\(project.title)]\(isExpanded ? "" : " (closed)")"
            case .folder(let folder, let isExpanded, _): return "(\(folder.name))\(isExpanded ? "" : " (closed)")"
            case .chat(let chat, .inFolder): return "  \(chat.title)"
            case .chat(let chat, _): return chat.title
            case .showMore(_, let hiddenCount, let isInFolder):
                return (isInFolder ? "  " : "") + (hiddenCount > 0 ? "+\(hiddenCount)" : "less")
            case .noProjects: return "no projects"
            case .noChats(_, let isInFolder): return isInFolder ? "  no chats" : "no chats"
            }
        }
    }

    @Test func eachModeShowsOnlyItsOwnChatsOnce() throws {
        let items = [
            try project("zebra"),
            try project("Apple 10"),
            try project("apple 2"),
            try chat("today"),
            try chat("in apple", in: "apple 2"),
            try chat("pinned in apple", in: "apple 2", isPinned: true),
            try chat("yesterday", daysAgo: 1),
            try chat("pinned old", daysAgo: 90, isPinned: true),
            try chat("old", daysAgo: 90)
        ]
        let chat = SidebarBuilder.entries(for: .chat, from: items)
        let code = SidebarBuilder.entries(for: .code, from: items)

        #expect(describe(chat) == ["# Pinned", "pinned old", "# Recents", "today", "yesterday", "old"])
        // Projects are sorted by name, the way Finder does it.
        #expect(describe(code) == [
            "# Pinned", "pinned in apple",
            "[apple 2]", "in apple", "[Apple 10]", "no chats", "[zebra]", "no chats"
        ])

        for entries in [chat, code] {
            #expect(Set(entries.map(\.id)).count == entries.count)
        }

        // Every chat is in exactly one mode.
        let listed = (describe(chat) + describe(code)).sorted()
        for item in items where !item.isProject {
            #expect(listed.filter { $0 == item.title }.count == 1, "\(item.title)")
        }
        #expect(items.map { SidebarMode(for: $0) } == [.code, .code, .code, .chat, .code, .code, .chat, .chat, .chat])
    }

    @Test func helpsWhenThereIsNothingYet() throws {
        #expect(describe(SidebarBuilder.entries(for: .chat, from: [])) == ["# Recents", "no chats"])
        #expect(describe(SidebarBuilder.entries(for: .code, from: [])) == ["no projects"])

        // With only pinned chats, it isn't empty.
        let items = [
            try project("App"),
            try chat("a", in: "App", isPinned: true),
            try chat("b", isPinned: true)
        ]
        #expect(describe(SidebarBuilder.entries(for: .chat, from: items)) == ["# Pinned", "b", "# Recents"])
        #expect(describe(SidebarBuilder.entries(for: .code, from: items)) == ["# Pinned", "a", "[App]"])
    }

    @Test func sectionsAndProjectsCanBeClosed() throws {
        let items = [
            try project("App"),
            try chat("in app", in: "App"),
            try chat("pinned", isPinned: true),
            try chat("recent")
        ]

        func shown(_ mode: SidebarMode, closed: Set<String>) -> [String] {
            describe(SidebarBuilder.entries(for: mode, from: items, collapsed: closed))
        }

        #expect(shown(.chat, closed: ["recents"]) == ["# Pinned", "pinned", "# Recents (closed)"])
        #expect(shown(.chat, closed: ["pinned"]) == ["# Pinned (closed)", "# Recents", "recent"])
        #expect(shown(.code, closed: ["/App"]) == ["[App] (closed)"])

        // A closed section still knows its chats, so it can show what the agent is doing.
        guard case .section(_, _, let chats) = SidebarBuilder.entries(
            for: .chat, from: items, collapsed: ["recents"]
        ).last else {
            Issue.record("Recents is missing")
            return
        }
        #expect(chats.map(\.title) == ["recent"])
    }

    @Test func longProjectsHideOlderChatsButNeverTheOpenOne() throws {
        let app = try project("App")
        let chats = try (1...8).map { try chat("\($0)", in: "App") }

        func shown(selected: Item? = nil, isFullyShown: Bool = false, count: Int = 8) -> [String] {
            Array(describe(SidebarBuilder.entries(
                for: .code,
                from: [app] + chats.prefix(count),
                fullyShown: isFullyShown ? ["/App"] : [],
                selectedID: selected?.persistentModelID
            )).dropFirst())
        }

        #expect(shown() == ["1", "2", "3", "4", "5", "+3"])
        #expect(shown(selected: chats[6]) == ["1", "2", "3", "4", "5", "7", "+2"])
        #expect(shown(isFullyShown: true) == chats.map(\.title) + ["less"])
        // There's nothing to show or hide.
        #expect(shown(isFullyShown: true, count: 5).last == "5")
        #expect(shown(selected: chats[5], count: 6).last == "6")
    }

    @Test func movesBetweenTheChatsThatAreShowing() throws {
        let items = [
            try project("Closed"),
            try project("Open"),
            try chat("first", in: "Open", isPinned: true),
            try chat("second", in: "Open"),
            try chat("third", in: "Open"),
            try chat("hidden", in: "Closed"),
            try chat("not in Code")
        ]
        let entries = SidebarBuilder.entries(for: .code, from: items, collapsed: ["/Closed"])

        func neighbor(_ offset: Int, of title: String?) -> String? {
            let selected = items.first { $0.title == title }
            return SidebarBuilder.chat(offsetBy: offset, from: selected?.persistentModelID, in: entries)?.title
        }

        #expect(neighbor(1, of: "first") == "second")
        #expect(neighbor(1, of: "second") == "third")
        #expect(neighbor(-1, of: "third") == "second")
        #expect(neighbor(-1, of: "first") == nil)
        #expect(neighbor(1, of: "third") == nil)
        #expect(neighbor(1, of: nil) == "first")
    }

    // MARK: Folders

    private func folder(_ name: String, isPinned: Bool = false, chats: [Item] = []) throws -> ChatFolder {
        let folder = ChatFolder(name: name)
        folder.isPinned = isPinned
        container.mainContext.insert(folder)
        chats.forEach { $0.folder = folder }
        try container.mainContext.save()
        return folder
    }

    @Test func foldersHoldTheirChatsAndPinnedOnesComeFirst() throws {
        let items = [
            try chat("workout"),
            try chat("roadmap"),
            try chat("concurrency"),
            try chat("pinned in ios", isPinned: true),
            try chat("pinned", isPinned: true),
            try chat("loose"),
            try chat("in a project", in: "App")
        ]
        let folders = [
            try folder("10 Later"),
            try folder("iOS", isPinned: true, chats: [items[2], items[3]]),
            try folder("2 Soon", chats: [items[0]]),
            try folder("AI", isPinned: true, chats: [items[1]])
        ]
        let entries = SidebarBuilder.entries(for: .chat, from: items, folders: folders)

        #expect(describe(entries) == [
            "# Pinned", "pinned in ios", "pinned", "(AI)", "  roadmap", "(iOS)", "  concurrency",
            // Numbers are in order, as in Finder.
            "# Folders", "(2 Soon)", "  workout", "(10 Later)", "  no chats",
            "# Recents", "loose"
        ])
        #expect(Set(entries.map(\.id)).count == entries.count)

        // Code has projects instead.
        let code = describe(SidebarBuilder.entries(for: .code, from: items, folders: folders))
        #expect(!code.contains { $0.hasPrefix("(") || $0 == "# Folders" })
    }

    @Test func foldersCanBeClosedAndLongOnesShortened() throws {
        let chats = try (1...7).map { try chat("\($0)") }
        let work = try folder("Work", chats: chats)

        func shown(closed: Set<String> = [], fullyShown: Set<String> = [], selected: Item? = nil) -> [String] {
            Array(describe(SidebarBuilder.entries(
                for: .chat, from: chats, folders: [work], collapsed: closed,
                fullyShown: fullyShown, selectedID: selected?.persistentModelID
            )).dropLast())
        }

        #expect(shown() == ["# Folders", "(Work)", "  1", "  2", "  3", "  4", "  5", "  +2"])
        #expect(shown(selected: chats[6]).suffix(3) == ["  5", "  7", "  +1"])
        #expect(shown(fullyShown: [work.sidebarKey]).last == "  less")
        #expect(shown(closed: [work.sidebarKey]) == ["# Folders", "(Work) (closed)"])
        #expect(shown(closed: ["folders"]) == ["# Folders (closed)"])
    }

    @Test func aFolderWithOnlyPinnedChatsIsNotEmpty() throws {
        let pinned = try chat("a", isPinned: true)
        let entries = SidebarBuilder.entries(for: .chat, from: [pinned], folders: [try folder("Work", chats: [pinned])])
        #expect(describe(entries) == ["# Pinned", "a", "# Folders", "(Work)", "# Recents"])
    }

    /// A chat that was just opened, created, or moved has to be somewhere the user can see.
    @Test func openingItsKeysAlwaysRevealsAnItem() throws {
        let app = try project("App")
        let items = [
            app,
            try chat("in app", in: "App"),
            try chat("pinned in app", in: "App", isPinned: true),
            try chat("loose"),
            try chat("pinned", isPinned: true),
            try chat("in folder"),
            try chat("in pinned folder"),
            try chat("pinned in folder", isPinned: true)
        ]
        let folders = [
            try folder("Work", chats: [items[5], items[7]]),
            try folder("Home", isPinned: true, chats: [items[6]])
        ]
        let everything: Set<String> = Set(["pinned", "folders", "recents", "/App"] + folders.map(\.sidebarKey))

        for item in items where !item.isProject {
            let entries = SidebarBuilder.entries(
                for: SidebarMode(for: item), from: items, folders: folders,
                collapsed: everything.subtracting(item.sidebarKeys)
            )
            #expect(entries.contains { $0.id == .model(item.persistentModelID) }, "\(item.title) is hidden")
        }
    }

    /// The store itself never deletes a folder's chats with it. Delete Folder in the sidebar
    /// deletes them first, on purpose, after asking.
    @Test func theStoreKeepsAFoldersChatsIfOnlyTheFolderIsDeleted() throws {
        let chats = [try chat("a"), try chat("b", isPinned: true)]
        container.mainContext.insert(ChatMessageRecord(message: LLMMessage(role: .user, content: "Keep me"), chat: chats[0]))
        let work = try folder("Work", chats: chats)
        let home = try folder("Home")
        #expect(work.chats.count == 2)

        container.mainContext.delete(work)
        try container.mainContext.save()

        // Read it back separately, to check what was really saved.
        let saved = ModelContext(container)
        let items = try saved.fetch(FetchDescriptor<Item>(sortBy: [SortDescriptor(\.title)]))
        #expect(items.map(\.title) == ["a", "b"])
        #expect(items.allSatisfy { $0.folder == nil })
        #expect(items.map(\.isPinned) == [false, true])
        #expect(items.first?.messages.map(\.content) == ["Keep me"])
        #expect(try saved.fetch(FetchDescriptor<ChatFolder>()).map(\.name) == [home.name])
    }

    @Test func deletingAChatKeepsItsFolder() throws {
        let chats = [try chat("a"), try chat("b")]
        let work = try folder("Work", chats: chats)
        container.mainContext.delete(chats[0])
        try container.mainContext.save()
        #expect(work.chats.map(\.title) == ["b"])
        #expect(try ModelContext(container).fetch(FetchDescriptor<ChatFolder>()).count == 1)
    }

    @Test func newFoldersGetTheirOwnNames() throws {
        #expect(SidebarBuilder.newFolderName(in: []) == "New folder")
        var folders = [try folder("new FOLDER")]
        #expect(SidebarBuilder.newFolderName(in: folders) == "New folder 2")
        folders += [try folder("New folder 2"), try folder("New folder 4")]
        #expect(SidebarBuilder.newFolderName(in: folders) == "New folder 3")
    }

    @Test func movingAChatDoesNotStopItsAgent() throws {
        let item = try chat("a")
        let viewModel = ChatSessionViewModel(engine: LocalAIEngineRouter())
        viewModel.configure(item: item, modelContext: container.mainContext)
        viewModel.send("Hello")
        #expect(viewModel.isGenerating)

        item.folder = try folder("Work")
        try container.mainContext.save()
        viewModel.configure(item: item, modelContext: container.mainContext)
        #expect(viewModel.isGenerating)
        viewModel.cancel()
    }

    @Test func draggedChatsKeepTheirIdentity() throws {
        let item = try chat("a")
        let data = try JSONEncoder().encode(DraggedChat(id: item.persistentModelID))
        #expect(try JSONDecoder().decode(DraggedChat.self, from: data).id == item.persistentModelID)
    }

    // MARK: Navigation

    private func everything(_ place: SidebarPlace) -> Bool { true }

    @Test func eachModeRemembersWhatWasOpen() throws {
        let chat = SidebarSelection.chat(try chat("a").persistentModelID)
        let code = SidebarSelection.chat(try self.chat("b", in: "App").persistentModelID)
        var navigation = SidebarNavigation()

        navigation.open(chat)
        navigation.switchMode(to: .code, where: everything)
        #expect(navigation.current == SidebarPlace(mode: .code, selection: .newChat(projectPath: nil)))

        navigation.open(code)
        navigation.switchMode(to: .chat, where: everything)
        #expect(navigation.current == SidebarPlace(mode: .chat, selection: chat))

        navigation.switchMode(to: .code, where: everything)
        #expect(navigation.current == SidebarPlace(mode: .code, selection: code))

        // Both modes share Models, so switching goes to a chat instead.
        navigation.open(.models)
        navigation.switchMode(to: .chat, where: everything)
        #expect(navigation.current == SidebarPlace(mode: .chat, selection: chat))
        navigation.switchMode(to: .code, where: everything)
        #expect(navigation.current == SidebarPlace(mode: .code, selection: code))

        // If what was open has been deleted, start fresh.
        navigation.switchMode(to: .chat) { $0.selection != chat }
        #expect(navigation.current == SidebarPlace(mode: .chat, selection: .newChat(projectPath: nil)))
    }

    @Test func goesBackAndForwardAcrossModes() throws {
        let first = SidebarSelection.chat(try chat("a").persistentModelID)
        let second = SidebarSelection.chat(try chat("b", in: "App").persistentModelID)
        var navigation = SidebarNavigation()
        #expect(!navigation.canGoBack(where: everything) && !navigation.canGoForward(where: everything))

        navigation.open(first)
        navigation.open(first)
        navigation.open(second, in: .code)
        navigation.open(.models)

        navigation.goBack(where: everything)
        #expect(navigation.current == SidebarPlace(mode: .code, selection: second))
        navigation.goBack(where: everything)
        #expect(navigation.current == SidebarPlace(mode: .chat, selection: first))
        navigation.goForward(where: everything)
        navigation.goForward(where: everything)
        #expect(navigation.current == SidebarPlace(mode: .code, selection: .models))
        #expect(!navigation.canGoForward(where: everything))

        // Opening something new clears what was ahead.
        navigation.goBack(where: everything)
        navigation.open(.newChat(projectPath: "/App"))
        #expect(!navigation.canGoForward(where: everything))
    }

    @Test func historySkipsDeletedChats() throws {
        let deleted = SidebarSelection.chat(try chat("a").persistentModelID)
        let kept = SidebarSelection.chat(try chat("b").persistentModelID)
        let isAvailable = { (place: SidebarPlace) in place.selection != deleted }
        var navigation = SidebarNavigation()

        navigation.open(kept)
        navigation.open(deleted)
        navigation.open(.models)
        navigation.goBack(where: isAvailable)
        #expect(navigation.current.selection == kept)

        // Only the deleted chat and the open one are left, so there's nowhere to go.
        navigation = SidebarNavigation()
        navigation.replaceCurrent(with: deleted)
        navigation.open(kept)
        #expect(!navigation.canGoBack(where: isAvailable))
        navigation.goBack(where: isAvailable)
        #expect(navigation.current.selection == kept)
    }

    @Test func aBlankPageIsReplacedByItsChat() throws {
        let first = SidebarSelection.chat(try chat("a").persistentModelID)
        let new = SidebarSelection.chat(try chat("b").persistentModelID)
        var navigation = SidebarNavigation()

        navigation.open(first)
        navigation.open(.newChat(projectPath: nil))
        navigation.replaceCurrent(with: new)
        navigation.goBack(where: everything)
        #expect(navigation.current.selection == first)
    }

    @Test func historyDoesNotGrowForever() throws {
        var navigation = SidebarNavigation()

        for number in 0..<500 {
            navigation.open(.newChat(projectPath: "/\(number)"))
        }

        var steps = 0
        while navigation.canGoBack(where: everything), steps < 1_000 {
            navigation.goBack(where: everything)
            steps += 1
        }
        #expect(steps == 50)
    }

    // MARK: Saving and status

    @Test func pinsAreSaved() throws {
        let item = try chat("a")
        #expect(!item.isPinned)

        item.isPinned = true
        try container.mainContext.save()

        let saved = try ModelContext(container).fetch(FetchDescriptor<Item>())
        #expect(saved.map(\.isPinned) == [true])
    }

    @Test func agentStatusFollowsTheChatTheAgentIsIn() throws {
        let busy = try chat("a")
        let other = try chat("b")
        let viewModel = ChatSessionViewModel(engine: LocalAIEngineRouter())
        let status = AgentStatus()
        status.follow(viewModel)

        viewModel.configure(item: busy, modelContext: container.mainContext)
        #expect(status.activity(for: busy) == nil)

        viewModel.send("Hello")
        #expect(viewModel.isGenerating)
        #expect(status.activity(for: busy) == .working)
        #expect(status.activity(for: other) == nil)

        viewModel.cancel()
        #expect(status.busyChats.isEmpty)
    }
}
