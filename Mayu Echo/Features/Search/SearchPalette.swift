import SwiftData
import SwiftUI

/// Finds chats, messages, and projects. Opens with ⌘K.
struct SearchPaletteOverlay: View {
    let items: [Item]
    @Binding var isPresented: Bool
    let selectItem: (Item) -> Void
    /// Opens Find on this text in the chat that was just opened.
    var findInChat: (String) -> Void = { _ in }

    @Environment(\.modelContext) private var modelContext
    @State private var query = ""
    @State private var results: [SearchResult] = []
    /// What `results` are for. They arrive a moment after the text changes.
    @State private var searchedQuery = ""
    @State private var highlightedIndex = 0
    @FocusState private var isFieldFocused: Bool

    private static let maximumResults = 50

    struct SearchResult: Identifiable {
        let item: Item
        /// The part of a message that matched, if the title didn't.
        let snippet: String?

        var id: PersistentIdentifier { item.persistentModelID }
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.18)
                .ignoresSafeArea()
                .contentShape(.rect)
                .onTapGesture(perform: dismiss)
                .accessibilityHidden(true)

            panel
                .mayuPopIn()
                .padding(.top, 72)
                .padding(.horizontal, 24)
        }
        .onAppear { isFieldFocused = true }
        .task(id: query) { await search() }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
        .onKeyPress(.downArrow) {
            moveHighlight(by: 1)
            return .handled
        }
        .onKeyPress(.upArrow) {
            moveHighlight(by: -1)
            return .handled
        }
    }

    private var panel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.mayuSecondary)

                TextField("Search chats, messages, and projects", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .focused($isFieldFocused)
                    .onSubmit(openHighlighted)
            }
            .padding(.horizontal, 18)
            .frame(height: 52)

            Hairline()

            if results.isEmpty {
                Group {
                    if query.isEmpty {
                        Text("Your chats will appear here")
                    } else if isCurrent {
                        Text("No results for “\(trimmedQuery)”")
                    } else {
                        // Still searching: "No results" would be about the last search.
                        InlineSpinner()
                            .accessibilityLabel("Searching")
                    }
                }
                .font(.mayuLabel)
                .foregroundStyle(Color.mayuSecondary)
                .frame(maxWidth: .infinity, minHeight: 88)
            } else {
                resultList
            }

            Hairline()

            HStack(spacing: 14) {
                hint("↑↓", "Move")
                hint("↩", "Open")
                hint("esc", "Close")
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(height: 36)
        }
        .frame(maxWidth: 600)
        .mayuFloatingPanel(radius: MayuMetrics.panelRadius)
        .shadow(color: .black.opacity(0.22), radius: 32, y: 16)
    }

    private var resultList: some View {
        ScrollViewReader { proxy in
            FittingScrollView(maxHeight: 380) {
                VStack(spacing: 1) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, result in
                        SearchResultRow(
                            result: result,
                            placeName: placeName(for: result.item),
                            isHighlighted: index == highlightedIndex,
                            open: { open(result) },
                            highlight: { highlightedIndex = index }
                        )
                        .id(result.id)
                    }
                }
                .padding(8)
            }
            .onChange(of: highlightedIndex) {
                if results.indices.contains(highlightedIndex) {
                    proxy.scrollTo(results[highlightedIndex].id)
                }
            }
        }
    }

    private func hint(_ keys: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            KeyHint(keys)
            Text(label)
                .font(.mayuCaption)
                .foregroundStyle(Color.mayuSecondary)
        }
    }

    /// The folder or project a chat is in.
    private func placeName(for item: Item) -> String? {
        item.folder?.name ?? item.parentProjectPath.map { ($0 as NSString).lastPathComponent }
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether the results are for what's typed now, not for an earlier search.
    private var isCurrent: Bool {
        searchedQuery == trimmedQuery
    }

    private func search() async {
        let text = trimmedQuery

        if !text.isEmpty {
            // Searching every message takes a moment, so wait for a pause in typing.
            try? await Task.sleep(for: .milliseconds(200))

            if Task.isCancelled {
                return
            }
        }

        guard !text.isEmpty else {
            results = items.prefix(Self.maximumResults).map { SearchResult(item: $0, snippet: nil) }
            searchedQuery = text
            highlightedIndex = 0
            return
        }

        // Off the main thread: a common word can match most messages in a long history.
        let container = modelContext.container
        let scan = Task.detached(priority: .userInitiated) {
            Self.messageSnippets(matching: text, in: container)
        }
        // Typing on ends it, so the searches for each stage of a word don't pile up.
        let snippets = await withTaskCancellationHandler {
            await scan.value
        } onCancel: {
            scan.cancel()
        }

        guard !Task.isCancelled else {
            return
        }

        var found: [SearchResult] = []

        for item in items where found.count < Self.maximumResults {
            if item.title.localizedCaseInsensitiveContains(text) {
                found.append(SearchResult(item: item, snippet: nil))
            } else if let snippet = snippets[item.persistentModelID] {
                found.append(SearchResult(item: item, snippet: snippet))
            }
        }

        results = found
        searchedQuery = text
        highlightedIndex = 0
    }

    /// The first matching message in each chat. The store does the matching, rather than every
    /// chat's messages being loaded and kept in memory, and the search's own context lets go of
    /// the messages it read when it's done.
    nonisolated private static func messageSnippets(
        matching text: String,
        in container: ModelContainer
    ) -> [PersistentIdentifier: String] {
        let context = ModelContext(container)
        // Tool results are full of file contents, which would hide what people said. Summaries
        // repeat it.
        let toolRole = LLMMessage.Role.tool.rawValue
        let systemRole = LLMMessage.Role.system.rawValue
        var descriptor = FetchDescriptor<ChatMessageRecord>(
            predicate: #Predicate { record in
                record.roleRawValue != toolRole && record.roleRawValue != systemRole
                    && record.content.localizedStandardContains(text)
            },
            sortBy: [SortDescriptor(\.createdAt)]
        )
        descriptor.propertiesToFetch = [\.content, \.roleRawValue, \.createdAt]

        guard !Task.isCancelled, let records = try? context.fetch(descriptor) else {
            return [:]
        }

        var snippets: [PersistentIdentifier: String] = [:]
        for record in records {
            if Task.isCancelled {
                return [:]
            }

            // Only what the chat shows, as Find looks for. A model's thinking isn't.
            guard let chatID = record.chat?.persistentModelID, snippets[chatID] == nil,
                  let role = LLMMessage.Role(rawValue: record.roleRawValue),
                  let shown = ConversationFind.text(record.content, by: role),
                  shown.localizedStandardContains(text) else {
                continue
            }
            snippets[chatID] = Self.snippet(of: shown, around: text)
        }
        return snippets
    }

    nonisolated private static func snippet(of content: String, around query: String) -> String {
        guard let range = content.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else {
            return String(content.prefix(90))
        }

        let start = content.index(range.lowerBound, offsetBy: -30, limitedBy: content.startIndex) ?? content.startIndex
        let end = content.index(range.upperBound, offsetBy: 60, limitedBy: content.endIndex) ?? content.endIndex
        let text = content[start..<end].split(whereSeparator: \.isNewline).joined(separator: " ")

        return (start > content.startIndex ? "…" : "") + text + (end < content.endIndex ? "…" : "")
    }

    private func moveHighlight(by offset: Int) {
        guard !results.isEmpty else {
            return
        }

        highlightedIndex = min(max(highlightedIndex + offset, 0), results.count - 1)
    }

    private func openHighlighted() {
        // Not a result of an earlier search, which Return would open by surprise.
        if isCurrent, results.indices.contains(highlightedIndex) {
            open(results[highlightedIndex])
        }
    }

    private func open(_ result: SearchResult) {
        selectItem(result.item)

        // Found in a message, not the title: show where.
        if result.snippet != nil {
            findInChat(query.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        dismiss()
    }

    private func dismiss() {
        isPresented = false
    }
}

private struct SearchResultRow: View {
    let result: SearchPaletteOverlay.SearchResult
    let placeName: String?
    let isHighlighted: Bool
    let open: () -> Void
    let highlight: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 11) {
                Image(systemName: result.item.isProject ? "folder" : "bubble")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.mayuSecondary)
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 2) {
                    Text(result.item.title)
                        .font(.mayuLabel)
                        .lineLimit(1)
                        .help(result.item.title)

                    if let detail = result.snippet ?? placeName {
                        Text(detail)
                            .font(.mayuCaption)
                            .foregroundStyle(Color.mayuSecondary)
                            .lineLimit(1)
                            .help(detail)
                    }
                }

                Spacer(minLength: 8)

                Text(RelativeTime.short(result.item.timestamp))
                    .font(.mayuCaption)
                    .monospacedDigit()
                    .foregroundStyle(Color.mayuSecondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isHighlighted ? Color.mayuFillStrong : .clear, in: .rect(cornerRadius: 9))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        // Only when the pointer moves. Otherwise a still pointer would take over as the list
        // scrolls under it while using the arrow keys.
        .onContinuousHover { phase in
            if case .active = phase, !isHighlighted, NSApp.currentEvent?.type == .mouseMoved {
                highlight()
            }
        }
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
    }
}
