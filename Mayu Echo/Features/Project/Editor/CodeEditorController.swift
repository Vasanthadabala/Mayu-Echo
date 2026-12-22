import AppKit
import Combine
import SwiftUI

/// How the editor writes code with the chat's model.
struct CodeAssistant {
    /// What comes next at the cursor, or "" for nothing.
    var complete: (CodeAssist.CompletionRequest) async throws -> String
    /// New code for the request's lines.
    var edit: (CodeAssist.EditRequest) async throws -> String
    /// Why it can't use the model now, or nil if it can.
    var busyReason: String?
    /// The chat it writes with.
    var owner: ObjectIdentifier?
}

/// Unsaved changes to files, kept while the app is open. Choosing another file, closing the
/// editor, or switching chats never throws them away, and quitting asks about them.
@MainActor
final class EditorDrafts: ObservableObject {
    static let shared = EditorDrafts()

    struct Draft: Equatable {
        /// What's in the editor.
        var text: String
        /// What was on disk when it was last opened or saved, to tell if the file changed since.
        var base: String
        /// The project folder's bookmark, for saving from outside the editor.
        var bookmarkData: Data?
    }

    /// The files with unsaved changes. Only this is published: the drafts themselves change
    /// as the user types, and publishing them redrew the whole Files panel on each keystroke.
    @Published private(set) var editedPaths: Set<String> = []

    private(set) var drafts: [String: Draft] = [:] {
        didSet {
            let paths = Set(drafts.keys)

            if paths != editedPaths {
                editedPaths = paths
            }
        }
    }

    func draft(for path: String) -> Draft? {
        drafts[path]
    }

    func set(_ draft: Draft?, for path: String) {
        drafts[path] = draft
    }

    /// Saves every draft. Returns the paths that couldn't be saved.
    @discardableResult
    func saveAll() -> [String] {
        var failed: [String] = []

        for (path, draft) in drafts {
            if CodeEditorController.write(draft.text, toPath: path, bookmarkData: draft.bookmarkData) == nil {
                drafts[path] = nil
            } else {
                failed.append(path)
            }
        }

        return failed
    }

    /// The files with unsaved changes that also changed on disk since they were opened, or
    /// aren't there any more, so saving them doesn't quietly undo someone else's work.
    func conflicts() -> (changed: [String], missing: [String]) {
        var changed: [String] = []
        var missing: [String] = []

        for (path, draft) in drafts {
            if let disk = CodeEditorController.read(path: path, bookmarkData: draft.bookmarkData) {
                if disk.text != draft.base, disk.text != draft.text {
                    changed.append(path)
                }
            } else if CodeEditorController.isMissing(path, bookmarkData: draft.bookmarkData) {
                missing.append(path)
            }
        }

        return (changed.sorted(), missing.sorted())
    }

    func discardAll() {
        drafts = [:]
    }
}

/// A file being edited in Files: its text view, saving, and writing code with the model.
@MainActor
final class CodeEditorController: NSObject, ObservableObject, NSTextViewDelegate {
    enum Content: Equatable {
        case none
        case loading
        case editing
        case unavailable
    }

    enum InlineEdit: Equatable {
        case idle
        /// The user is describing what to do with the marked lines.
        case prompting
        case generating
        case reviewing(added: Int, removed: Int)
    }

    @Published private(set) var content: Content = .none
    @Published private(set) var isDirty = false
    /// Files with enormous lines, like minified ones, are shown cut short, so they can't be
    /// edited.
    @Published private(set) var isReadOnly = false
    /// The file changed on disk while it had unsaved changes here.
    @Published private(set) var changedOnDisk = false
    /// The file was deleted or moved while it was open.
    @Published private(set) var isMissing = false
    @Published private(set) var inlineEdit: InlineEdit = .idle
    /// What the user wants done to the marked lines (⌘K).
    @Published var instruction = ""
    @Published private(set) var inlineEditError: String?
    /// Whether ⌘K writes new lines rather than changing some.
    @Published private(set) var isInsertingCode = false
    @Published private(set) var cursor = (line: 1, column: 1)
    @Published private(set) var saveError: String?
    /// Saving found the file changed on disk since it was opened.
    @Published var isConfirmingOverwrite = false
    /// Changes each time ⌘K wants the instruction field focused.
    @Published private(set) var instructionFocusRequest = 0

    var assistant: CodeAssistant?
    var suggestsCode = true

    private(set) var path: String?
    private var projectPath = ""
    private var bookmarkData: Data?
    /// What's on disk, as last read or written.
    private(set) var savedText = ""
    private var savedModificationDate: Date?
    private var lineEnding = "\n"
    private var indentUnit = "    "
    private var language = ""

    let scrollView: NSScrollView
    let textView: CodeTextView

    /// Gray text after the cursor, until it's accepted with Tab or anything else is pressed.
    private var suggestion: (range: NSRange, text: String)?
    /// What's left of a suggestion the user is typing out letter by letter.
    private var carryOver: String?
    private var suggestionTask: Task<Void, Never>?
    /// Where the suggestion being written is for.
    private var suggestionLocation: Int?

    /// The lines ⌘K works on, and whether they're new lines to write.
    private var editTarget: NSRange?
    private var review: Review?
    private var editTask: Task<Void, Never>?

    private struct Review {
        let target: NSRange
        let original: String
        let replacement: String
        /// The original and new lines, shown together.
        let shown: NSRange
    }

    /// Each file's own undo steps, apart from the rest of the window's, like the message box's.
    private let undoSteps = UndoManager()

    /// Changes to the text that the user didn't make, like showing a suggestion.
    private var isAdjusting = false
    private var editVersion = 0
    /// Counts saves and reverts, so a look at the disk that started before one is dropped.
    private var savedVersion = 0
    /// Whether the draft kept for this file is this editor's to clear. Another window may have
    /// unsaved changes to the same file, which this one knows nothing about.
    private var ownsDraft = false
    private var highlightTask: Task<Void, Never>?

    nonisolated static let maximumBytes = 2_000_000
    /// A line longer than this makes the file read-only, shown cut short.
    nonisolated static let maximumLineLength = 3_000
    static let suggestionDelay: Duration = .milliseconds(450)

    private static let font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    private static let boldFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)
    private static let italicFont = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)

    override init() {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        storage.addLayoutManager(layoutManager)

        let container = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        container.widthTracksTextView = false
        layoutManager.addTextContainer(container)

        textView = CodeTextView(frame: .zero, textContainer: container)
        scrollView = NSScrollView()

        super.init()

        textView.controller = self
        textView.delegate = self
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.textContainerInset = NSSize(width: 6, height: 10)
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.autoresizingMask = [.width, .height]
        textView.insertionPointColor = .labelColor
        textView.typingAttributes = Self.baseAttributes
        textView.setAccessibilityLabel("File contents")

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = textView

        // The gray suggestion is in the text itself, so it has to go before anything else
        // changes the text. Keys and clicks do that on their way in. A menu's Paste or Undo
        // comes from neither.
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(textWillChange), name: NSMenu.didBeginTrackingNotification, object: nil)
        center.addObserver(self, selector: #selector(textWillChange), name: .NSUndoManagerWillUndoChange, object: undoSteps)
        center.addObserver(self, selector: #selector(textWillChange), name: .NSUndoManagerWillRedoChange, object: undoSteps)
    }

    @objc private func textWillChange() {
        dismissSuggestion()
    }

    private static let baseAttributes: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        paragraph.defaultTabInterval = 4 * ("0" as NSString).size(withAttributes: [.font: font]).width
        paragraph.tabStops = []

        return [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
    }()

    private static var ghostAttributes: [NSAttributedString.Key: Any] {
        var attributes = baseAttributes
        attributes[.foregroundColor] = NSColor(Color.mayuTertiary)
        return attributes
    }

    // MARK: - Opening and saving

    /// Shows a file, with any unsaved changes it had.
    func open(path: String, projectPath: String, bookmarkData: Data?) async {
        guard path != self.path else {
            return
        }

        storeDraft()
        resetEditing()
        // The last file's unsaved dot doesn't belong to this one, which hasn't loaded yet.
        isDirty = false

        self.path = path
        self.projectPath = projectPath
        self.bookmarkData = bookmarkData
        language = (path as NSString).pathExtension
        ownsDraft = false
        content = .loading
        await load(path)
    }

    private func load(_ path: String) async {
        let bookmarkData = bookmarkData
        let (loaded, clipped) = await Task.detached(priority: .userInitiated) {
            let loaded = Self.read(path: path, bookmarkData: bookmarkData)
            return (loaded, loaded.flatMap { Self.clippedIfLong($0.text) })
        }.value

        // Another file may have been chosen meanwhile.
        guard self.path == path else {
            return
        }

        guard let loaded else {
            isMissing = Self.isMissing(path, bookmarkData: bookmarkData)

            // Unsaved changes to a file that's gone are still there to save or throw away.
            if isMissing, let draft = EditorDrafts.shared.draft(for: path) {
                savedText = draft.base
                savedVersion += 1
                savedModificationDate = nil
                lineEnding = draft.base.contains("\r\n") ? "\r\n" : "\n"
                indentUnit = CodeAssist.indentUnit(in: draft.base)
                ownsDraft = true
                setText(draft.text)
                textView.isEditable = true
                updateDirty()
                updateCursor()
                content = .editing
                return
            }

            setText("")
            // So `checkDisk` can tell when there's something new to try.
            savedModificationDate = Self.modificationDate(of: path, bookmarkData: bookmarkData)
            content = .unavailable
            updateDirty()
            return
        }

        isMissing = false
        savedText = loaded.text
        savedVersion += 1
        savedModificationDate = loaded.modified
        lineEnding = loaded.text.contains("\r\n") ? "\r\n" : "\n"
        indentUnit = CodeAssist.indentUnit(in: loaded.text)
        isReadOnly = clipped != nil

        if let clipped {
            setText(clipped)
        } else if let draft = EditorDrafts.shared.draft(for: path), draft.text != loaded.text {
            ownsDraft = true
            setText(draft.text)
            // What the changes were made to, not what's there now. Otherwise saving wouldn't
            // notice that the file changed meanwhile, and would replace the agent's edit.
            savedText = draft.base
            changedOnDisk = draft.base != loaded.text
        } else {
            setText(loaded.text)
        }

        textView.isEditable = !isReadOnly
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        updateDirty()
        updateCursor()
        content = .editing
    }

    func close() {
        storeDraft()
        resetEditing()
        path = nil
        setText("")
        content = .none
        isDirty = false
    }

    /// The text as the user sees it, without a suggestion or an edit being reviewed.
    var text: String {
        let shown = textView.string as NSString

        if let suggestion, NSMaxRange(suggestion.range) <= shown.length {
            return shown.replacingCharacters(in: suggestion.range, with: "")
        }

        if let review, NSMaxRange(review.shown) <= shown.length {
            return shown.replacingCharacters(in: review.shown, with: review.original)
        }

        return shown as String
    }

    /// Writes the file. If it changed on disk since it was opened, asks first, unless
    /// `overwriting`.
    func save(overwriting: Bool = false) {
        guard let path, content == .editing, !isReadOnly, review == nil, isDirty else {
            return
        }

        dismissSuggestion()
        saveError = nil

        let disk = Self.read(path: path, bookmarkData: bookmarkData)

        let text = text

        if !overwriting, let disk, disk.text != savedText, disk.text != text {
            isConfirmingOverwrite = true
            return
        }

        if let error = Self.write(text, toPath: path, bookmarkData: bookmarkData) {
            saveError = error
            return
        }

        savedText = text
        savedVersion += 1
        savedModificationDate = Self.modificationDate(of: path, bookmarkData: bookmarkData)
        changedOnDisk = false
        isMissing = false
        updateDirty()
        clearDraft(for: path)
    }

    /// Shows what's on disk instead of the unsaved changes. Undo brings them back.
    func revert() {
        guard let path, let disk = Self.read(path: path, bookmarkData: bookmarkData) else {
            return
        }

        resetEditing()

        if let clipped = Self.clippedIfLong(disk.text) {
            isReadOnly = true
            textView.isEditable = false
            replaceText(with: clipped, keepingPosition: true)
        } else {
            replaceTextUndoably(with: disk.text)
        }

        savedText = disk.text
        savedVersion += 1
        savedModificationDate = disk.modified
        changedOnDisk = false
        clearDraft(for: path)
        updateDirty()
    }

    /// Throws away the unsaved changes to a file that's gone, and closes it.
    func discardAndClose() {
        guard let path else {
            return
        }

        resetEditing()
        // Before `close`, which would keep them.
        content = .none
        clearDraft(for: path)
        close()
    }

    /// Looks for a change on disk, such as the agent editing the file. Without unsaved changes
    /// here, the editor shows the new version. With them, it says so and keeps them.
    func checkDisk() async {
        guard let path, content == .editing || content == .unavailable else {
            return
        }

        let bookmark = bookmarkData

        // One that couldn't be opened may have been put back, or made small enough.
        if content == .unavailable {
            let modified = await Task.detached(priority: .utility) {
                Self.modificationDate(of: path, bookmarkData: bookmark)
            }.value

            if self.path == path, content == .unavailable, modified != savedModificationDate {
                await load(path)
            }

            return
        }

        // Saving while this reads makes what it read older than what's saved.
        let version = savedVersion
        let (modified, isMissing) = await Task.detached(priority: .utility) {
            let modified = Self.modificationDate(of: path, bookmarkData: bookmark)
            return (modified, modified == nil && Self.isMissing(path, bookmarkData: bookmark))
        }.value

        guard self.path == path, savedVersion == version else {
            return
        }

        if self.isMissing != isMissing {
            self.isMissing = isMissing
        }

        guard !isMissing, modified != savedModificationDate else {
            return
        }

        let (disk, clipped) = await Task.detached(priority: .utility) {
            let disk = Self.read(path: path, bookmarkData: bookmark)
            return (disk, disk.flatMap { Self.clippedIfLong($0.text) })
        }.value

        guard self.path == path, savedVersion == version, let disk else {
            return
        }

        savedModificationDate = disk.modified

        guard disk.text != savedText else {
            return
        }

        if isDirty || inlineEdit != .idle {
            changedOnDisk = true
            return
        }

        dismissSuggestion()
        // Its lines may have become too long to edit, or stopped being.
        isReadOnly = clipped != nil
        textView.isEditable = !isReadOnly
        replaceText(with: clipped ?? disk.text, keepingPosition: true)
        savedText = disk.text
        updateDirty()
        updateCursor()
    }

    /// Keeps the unsaved changes so they're there when the file is opened again.
    func storeDraft() {
        guard let path, !isReadOnly, content == .editing else {
            return
        }

        if !isSaved {
            EditorDrafts.shared.set(EditorDrafts.Draft(text: text, base: savedText, bookmarkData: bookmarkData), for: path)
            ownsDraft = true
        } else if ownsDraft {
            clearDraft(for: path)
        }
    }

    private func clearDraft(for path: String) {
        EditorDrafts.shared.set(nil, for: path)
        ownsDraft = false
    }

    private func resetEditing() {
        suggestionTask?.cancel()
        editTask?.cancel()
        dismissSuggestion()

        if review != nil {
            rejectInlineEdit()
        }

        editTarget = nil
        textView.lineTints = []
        inlineEdit = .idle
        inlineEditError = nil
        instruction = ""
        changedOnDisk = false
        isMissing = false
        isConfirmingOverwrite = false
        saveError = nil
        isReadOnly = false
    }

    private func setText(_ text: String) {
        isAdjusting = true
        textView.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: Self.baseAttributes))
        isAdjusting = false
        undoSteps.removeAllActions()
        editVersion += 1
        highlight()
    }

    /// Puts in new text as one step that can be undone. Only the lines that differ are
    /// replaced: undoing selects what it puts back, and with the whole file selected, the next
    /// key typed would replace all of it.
    private func replaceTextUndoably(with text: String) {
        guard let (changed, replacement) = Self.changedLines(from: shownText, to: text as NSString) else {
            return
        }

        // Otherwise, undoing it can take the typing before it along.
        textView.breakUndoCoalescing()

        guard textView.shouldChangeText(in: changed, replacementString: replacement) else {
            return
        }

        let selection = textView.selectedRange()
        let visible = scrollView.contentView.bounds.origin

        // The user didn't type this, so it isn't a moment for a suggestion.
        isAdjusting = true
        textView.textStorage?.replaceCharacters(
            in: changed, with: NSAttributedString(string: replacement, attributes: Self.baseAttributes)
        )
        textView.didChangeText()
        textView.setSelectedRange(NSRange(location: min(selection.location, (text as NSString).length), length: 0))
        isAdjusting = false

        undoSteps.setActionName("Revert")
        editVersion += 1
        highlight()
        updateCursor()
        scrollView.contentView.scroll(to: visible)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    /// The lines to replace in `old`, and what with, to make it `new`. Nil if they're the same.
    static func changedLines(from old: NSString, to new: NSString) -> (range: NSRange, replacement: String)? {
        let shortest = min(old.length, new.length)
        var start = 0

        while start < shortest, old.character(at: start) == new.character(at: start) {
            start += 1
        }

        guard start < max(old.length, new.length) else {
            return nil
        }

        // Whole lines, so a character made of several parts is never cut in two.
        start = old.lineRange(for: NSRange(location: start, length: 0)).location
        var same = 0

        while same < shortest - start, old.character(at: old.length - same - 1) == new.character(at: new.length - same - 1) {
            same += 1
        }

        let end = old.length - same
        let line = old.lineRange(for: NSRange(location: end, length: 0))

        if line.location != end {
            same -= NSMaxRange(line) - end
        }

        return (
            NSRange(location: start, length: old.length - same - start),
            new.substring(with: NSRange(location: start, length: new.length - same - start))
        )
    }

    /// Puts in new text, keeping the cursor on about the same line and the view where it was.
    private func replaceText(with text: String, keepingPosition: Bool) {
        let selection = textView.selectedRange()
        let visible = scrollView.contentView.bounds.origin

        setText(text)

        let length = (text as NSString).length
        textView.setSelectedRange(NSRange(location: min(selection.location, length), length: 0))

        if keepingPosition {
            scrollView.contentView.scroll(to: visible)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    /// The text view's own text, without copying it.
    private var shownText: NSString {
        textView.textStorage?.mutableString ?? (textView.string as NSString)
    }

    /// Whether the text is what was saved. Runs on every keystroke, so with no suggestion or
    /// review showing it compares in place rather than copying the file.
    private var isSaved: Bool {
        guard suggestion == nil, review == nil else {
            return text == savedText
        }

        let shown = shownText
        return shown.length == (savedText as NSString).length && shown.isEqual(to: savedText)
    }

    private func updateDirty() {
        let isDirty = !isReadOnly && content != .unavailable && !isSaved

        if self.isDirty != isDirty {
            self.isDirty = isDirty
        }
    }

    // MARK: - Reading and writing files

    nonisolated static func read(path: String, bookmarkData: Data?) -> (text: String, modified: Date?)? {
        ProjectFileAccess.withSecurityScope(bookmarkData: bookmarkData) {
            guard let data = ProjectFileAccess.boundedData(atPath: path, maxBytes: maximumBytes),
                  let text = String(data: data, encoding: .utf8) else {
                return nil
            }

            let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
            return (text, modified)
        }
    }

    nonisolated static func modificationDate(of path: String, bookmarkData: Data?) -> Date? {
        ProjectFileAccess.withSecurityScope(bookmarkData: bookmarkData) {
            (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        }
    }

    /// Whether the file is gone, rather than one that can't be read. Without access to its
    /// project, everything looks gone, so that doesn't count.
    nonisolated static func isMissing(_ path: String, bookmarkData: Data?) -> Bool {
        ProjectFileAccess.withSecurityScope(bookmarkData: bookmarkData) {
            guard !FileManager.default.fileExists(atPath: path) else {
                return false
            }

            // The nearest folder that's still there, since the file's own may have gone too.
            var folder = (path as NSString).deletingLastPathComponent

            while folder.count > 1, !FileManager.default.fileExists(atPath: folder) {
                folder = (folder as NSString).deletingLastPathComponent
            }

            return FileManager.default.isReadableFile(atPath: folder)
        }
    }

    /// Writes in place, as the agent does, so it stays inside the project's sandbox access.
    /// Returns what went wrong, or nil.
    nonisolated static func write(_ text: String, toPath path: String, bookmarkData: Data?) -> String? {
        ProjectFileAccess.withSecurityScope(bookmarkData: bookmarkData) {
            do {
                try Data(text.utf8).write(to: URL(fileURLWithPath: path), options: [])
                return nil
            } catch {
                return "Couldn’t save: \(error.localizedDescription)"
            }
        }
    }

    nonisolated static func hasLongLines(_ text: String) -> Bool {
        text.utf8.count > maximumLineLength
            && text.split(separator: "\n", omittingEmptySubsequences: false).contains { $0.utf8.count > maximumLineLength }
    }

    /// The text with its long lines cut short, or nil if none are too long to edit.
    nonisolated static func clippedIfLong(_ text: String) -> String? {
        hasLongLines(text) ? clippingLongLines(text) : nil
    }

    nonisolated static func clippingLongLines(_ text: String) -> String {
        text.components(separatedBy: "\n")
            .map { $0.count > maximumLineLength ? String($0.prefix(maximumLineLength)) + "…" : $0 }
            .joined(separator: "\n")
    }

    // MARK: - Typing

    func undoManager(for view: NSTextView) -> UndoManager? {
        undoSteps
    }

    func textDidChange(_ notification: Notification) {
        guard !isAdjusting else {
            return
        }

        editVersion += 1
        updateDirty()
        highlightSoon()

        // Typing in the file while describing an edit abandons the edit: its lines may have moved.
        if inlineEdit == .prompting {
            cancelInlineEdit()
        }

        if let rest = carryOver {
            carryOver = nil

            if !rest.isEmpty {
                showSuggestion(rest, at: textView.selectedRange().location)
            }

            return
        }

        suggestSoon()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !isAdjusting else {
            return
        }

        updateCursor()

        // Moving the cursor away drops a suggestion for where it was.
        if let suggestionLocation, textView.selectedRange() != NSRange(location: suggestionLocation, length: 0) {
            suggestionTask?.cancel()
            self.suggestionLocation = nil
        }

        if let suggestion, textView.selectedRange() != NSRange(location: suggestion.range.location, length: 0) {
            dismissSuggestion()
        }
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
        textView.typingAttributes = Self.baseAttributes
        return !isReadOnly && review == nil && inlineEdit != .generating
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertTab(_:)):
            if suggestion != nil {
                acceptSuggestion()
            } else if selectionSpansLines {
                // As in every code editor: Tab indents the selected lines instead of
                // replacing them.
                indentSelection()
            } else {
                textView.insertText(indentUnit, replacementRange: textView.selectedRange())
            }

            return true

        case #selector(NSResponder.insertBacktab(_:)):
            // Instead of moving focus to the view before the editor.
            outdentSelection()
            return true

        case #selector(NSResponder.insertNewline(_:)):
            insertNewlineKeepingIndentation()
            return true

        case #selector(NSResponder.cancelOperation(_:)):
            // Instead of the system's list of word completions.
            if suggestion != nil {
                dismissSuggestion()
            } else if case .reviewing = inlineEdit {
                rejectInlineEdit()
            } else if inlineEdit != .idle {
                cancelInlineEdit()
            }

            return true

        default:
            return false
        }
    }

    // MARK: - Indenting

    private var selectionSpansLines: Bool {
        let selection = textView.selectedRange()
        return selection.length > 0
            && (textView.string as NSString).substring(with: selection).contains(where: \.isNewline)
    }

    /// Adds one level of indentation to each selected line (⌘] or Tab).
    func indentSelection() {
        changeSelectedLines { line in
            line.allSatisfy(\.isWhitespace) ? line : indentUnit + line
        }
    }

    /// Takes one level of indentation off each selected line (⌘[ or ⇧Tab).
    func outdentSelection() {
        let width = max(indentUnit.count, 1)

        changeSelectedLines { line in
            if line.hasPrefix("\t") {
                return String(line.dropFirst())
            }

            let spaces = line.prefix { $0 == " " }.count
            return String(line.dropFirst(min(spaces, width)))
        }
    }

    /// Rewrites every line the selection touches, as one step to undo, and selects them.
    private func changeSelectedLines(_ change: (String) -> String) {
        guard !isReadOnly, review == nil, inlineEdit == .idle else {
            return
        }

        dismissSuggestion()

        let text = textView.string as NSString
        var selection = textView.selectedRange()

        // A selection that ends at the start of a line doesn't include that line.
        if selection.length > 0, NSMaxRange(selection) <= text.length,
           text.lineRange(for: NSRange(location: NSMaxRange(selection), length: 0)).location == NSMaxRange(selection) {
            selection.length -= 1
        }

        let lines = text.lineRange(for: selection)
        let original = text.substring(with: lines)
        var changed = ""

        var location = lines.location

        while location < NSMaxRange(lines) {
            var contentsEnd = 0
            var lineEnd = 0
            text.getLineStart(nil, end: &lineEnd, contentsEnd: &contentsEnd, for: NSRange(location: location, length: 0))
            changed += change(text.substring(with: NSRange(location: location, length: contentsEnd - location)))
            changed += text.substring(with: NSRange(location: contentsEnd, length: lineEnd - contentsEnd))

            guard lineEnd > location else {
                break
            }

            location = lineEnd
        }

        guard changed != original else {
            return
        }

        textView.insertText(changed, replacementRange: lines)
        textView.setSelectedRange(NSRange(location: lines.location, length: (changed as NSString).length))
    }

    /// A new line starts at the same indentation, one level more after an opening bracket.
    private func insertNewlineKeepingIndentation() {
        let selection = textView.selectedRange()
        let text = textView.string as NSString
        let lineStart = text.lineRange(for: NSRange(location: selection.location, length: 0)).location
        let before = text.substring(with: NSRange(location: lineStart, length: selection.location - lineStart))
        var indentation = String(before.prefix { $0 == " " || $0 == "\t" })

        if let last = before.trimmingCharacters(in: .whitespaces).last, "{[(:".contains(last) {
            indentation += indentUnit
        }

        textView.insertText(lineEnding + indentation, replacementRange: selection)
    }

    private func updateCursor() {
        let text = shownText
        let location = min(textView.selectedRange().location, text.length)
        let cursor = Self.lineAndColumn(at: location, in: text)

        if self.cursor != cursor {
            self.cursor = cursor
        }
    }

    /// Counts line endings as `NSString.lineRange` does. It runs whenever the cursor moves, so
    /// it reads the characters in blocks instead of asking for each line, which took several
    /// milliseconds near the end of a long file.
    static func lineAndColumn(at location: Int, in text: NSString) -> (line: Int, column: Int) {
        var line = 1
        var lineStart = 0
        var position = 0
        var followsReturn = false
        var block = [unichar](repeating: 0, count: 4_096)

        while position < location {
            let count = min(block.count, location - position)

            block.withUnsafeMutableBufferPointer { buffer in
                text.getCharacters(buffer.baseAddress!, range: NSRange(location: position, length: count))

                for index in 0..<count {
                    let character = buffer[index]

                    if character == 0x0A, followsReturn {
                        // The second half of one line ending.
                        lineStart = position + index + 1
                    } else if character == 0x0A || character == 0x0D
                                || character == 0x85 || character == 0x2028 || character == 0x2029 {
                        line += 1
                        lineStart = position + index + 1
                    }

                    followsReturn = character == 0x0D
                }
            }

            position += count
        }

        return (line, location - lineStart + 1)
    }

    // MARK: - Keys

    /// Keys typed in the text, before it handles them. True if handled here.
    func handleKeyDown(_ event: NSEvent) -> Bool {
        carryOver = nil

        guard let suggestion else {
            return false
        }

        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])

        if event.keyCode == 48, modifiers.isEmpty {
            acceptSuggestion()
            return true
        }

        if event.keyCode == 53 {
            dismissSuggestion()
            return true
        }

        // Typing what the suggestion says keeps the rest of it on screen.
        if modifiers.subtracting(.shift).isEmpty,
           !textView.hasMarkedText(),
           let typed = event.characters, typed.count == 1,
           typed.first?.isNewline == false,
           suggestion.text.hasPrefix(typed) {
            carryOver = String(suggestion.text.dropFirst())
        }

        dismissSuggestion()
        return false
    }

    func keyDownFinished() {
        carryOver = nil
    }

    /// Shortcuts pressed while typing in the text. True if handled here.
    func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()

        guard modifiers.contains(.command) || modifiers.contains(.control) else {
            return false
        }

        if modifiers == .command {
            switch key {
            case "s":
                save()
                return true
            case "k":
                beginInlineEdit()
                return true
            case "f":
                showFindBar()
                return true
            default:
                break
            }

            if event.keyCode == 36 || event.keyCode == 76, case .reviewing = inlineEdit {
                acceptInlineEdit()
                return true
            }
        }

        dismissSuggestion()

        // The edit being reviewed isn't in the text yet, so undo and pasting wait for it.
        if review != nil, modifiers.contains(.command), ["z", "x", "v"].contains(key) {
            NSSound.beep()
            return true
        }

        return false
    }

    /// Find and replace in the file.
    func showFindBar() {
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        textView.performFindPanelAction(item)
    }

    // MARK: - Suggestions

    private func suggestSoon() {
        suggestionTask?.cancel()
        suggestionLocation = nil

        guard suggestsCode,
              let assistant, assistant.busyReason == nil,
              let path,
              content == .editing, !isReadOnly,
              inlineEdit == .idle, suggestion == nil,
              textView.window?.firstResponder === textView,
              !textView.hasMarkedText() else {
            return
        }

        let selection = textView.selectedRange()

        guard selection.length == 0 else {
            return
        }

        let request = CodeAssist.completionRequest(
            text: shownText,
            location: selection.location,
            path: ProjectFileAccess.relativePath(path, projectRoot: projectPath)
        )

        guard CodeAssist.shouldSuggest(request) else {
            return
        }

        let version = editVersion
        suggestionLocation = selection.location

        suggestionTask = Task { [weak self] in
            // Only once typing pauses.
            try? await Task.sleep(for: Self.suggestionDelay)

            guard !Task.isCancelled else {
                return
            }

            let suggestion = (try? await assistant.complete(request)) ?? ""

            guard let self, !Task.isCancelled, self.editVersion == version, !suggestion.isEmpty else {
                return
            }

            self.suggestionLocation = nil
            self.showSuggestion(suggestion, at: selection.location)
        }
    }

    func showSuggestion(_ text: String, at location: Int) {
        guard suggestion == nil,
              review == nil,
              textView.selectedRange() == NSRange(location: location, length: 0),
              let storage = textView.textStorage,
              location <= storage.length else {
            return
        }

        let text = lineEnding == "\r\n"
            ? text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
            : text

        isAdjusting = true
        storage.replaceCharacters(
            in: NSRange(location: location, length: 0),
            with: NSAttributedString(string: text, attributes: Self.ghostAttributes)
        )
        textView.setSelectedRange(NSRange(location: location, length: 0))
        isAdjusting = false

        suggestion = (NSRange(location: location, length: (text as NSString).length), text)
    }

    /// Takes the gray text away, leaving the text as the user wrote it.
    func dismissSuggestion() {
        guard let suggestion else {
            return
        }

        self.suggestion = nil

        guard let storage = textView.textStorage, NSMaxRange(suggestion.range) <= storage.length else {
            return
        }

        isAdjusting = true
        storage.deleteCharacters(in: suggestion.range)
        textView.setSelectedRange(NSRange(location: suggestion.range.location, length: 0))
        isAdjusting = false
    }

    /// Types the suggestion, so it can be undone like typing.
    func acceptSuggestion() {
        guard let suggestion else {
            return
        }

        dismissSuggestion()
        textView.insertText(suggestion.text, replacementRange: textView.selectedRange())
    }

    // MARK: - Edits (⌘K)

    /// Marks the selected lines, or the cursor's place, and asks what to do with them.
    func beginInlineEdit() {
        guard content == .editing, !isReadOnly, review == nil, inlineEdit != .generating else {
            return
        }

        suggestionTask?.cancel()
        dismissSuggestion()

        let text = textView.string as NSString
        let selection = textView.selectedRange()
        let target: NSRange
        let isInserting: Bool

        if selection.length > 0 {
            // Whole lines. A selection ending at the start of a line doesn't take that line.
            var lines = selection
            if lines.length > 1, text.character(at: NSMaxRange(lines) - 1) == 10 {
                lines.length -= 1
            }

            target = text.lineRange(for: lines)
            isInserting = false
        } else {
            let line = text.lineRange(for: NSRange(location: selection.location, length: 0))
            let isBlank = text.substring(with: line).allSatisfy(\.isWhitespace)

            // New code goes on a blank line, or after the cursor's line.
            target = isBlank ? line : NSRange(location: NSMaxRange(line), length: 0)
            isInserting = true
        }

        editTarget = target
        isInsertingCode = isInserting
        textView.lineTints = target.length > 0 ? [.init(range: target, kind: .target)] : []
        inlineEditError = nil
        inlineEdit = .prompting
        instructionFocusRequest += 1
    }

    func submitInlineEdit() {
        let instruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)

        guard inlineEdit == .prompting, !instruction.isEmpty, let target = editTarget, let path else {
            return
        }

        guard let assistant else {
            inlineEditError = "Choose a model for this chat first."
            return
        }

        if let reason = assistant.busyReason {
            inlineEditError = reason
            return
        }

        let text = textView.string as NSString
        let request = CodeAssist.EditRequest(
            path: ProjectFileAccess.relativePath(path, projectRoot: projectPath),
            before: text.substring(to: target.location),
            selection: isInsertingCode ? "" : text.substring(with: target),
            after: text.substring(from: NSMaxRange(target)),
            instruction: instruction,
            indentation: indentation(for: target)
        )

        inlineEditError = nil
        inlineEdit = .generating
        let version = editVersion

        editTask = Task { [weak self] in
            do {
                let code = try await assistant.edit(request)

                guard let self, !Task.isCancelled, self.inlineEdit == .generating else {
                    return
                }

                guard self.editVersion == version else {
                    self.inlineEditError = "The file changed while the edit was being written. Try again."
                    self.inlineEdit = .prompting
                    return
                }

                self.showReview(of: code, for: target)
            } catch {
                guard let self, !Task.isCancelled, self.inlineEdit == .generating else {
                    return
                }

                self.inlineEditError = error.localizedDescription
                self.inlineEdit = .prompting
            }
        }
    }

    /// The indentation new lines should have, going by the lines around them.
    private func indentation(for target: NSRange) -> String {
        let text = textView.string as NSString

        if !isInsertingCode {
            return CodeAssist.indentation(of: text.substring(with: target))
        }

        // A blank line's own indentation, if it has some.
        if target.length > 0 {
            let line = text.substring(with: target).trimmingCharacters(in: .newlines)

            if !line.isEmpty {
                return line
            }
        }

        // Otherwise that of the line before, one level more after an opening bracket.
        guard target.location > 0 else {
            return ""
        }

        let previous = text.substring(with: text.lineRange(for: NSRange(location: target.location - 1, length: 0)))
        var indentation = CodeAssist.indentation(of: previous)

        if let last = previous.trimmingCharacters(in: .whitespacesAndNewlines).last, "{[(:".contains(last) {
            indentation += indentUnit
        }

        return indentation
    }

    /// Shows the old and new lines together, tinted, in place of the old ones.
    private func showReview(of code: String, for target: NSRange) {
        guard let storage = textView.textStorage, NSMaxRange(target) <= storage.length else {
            return
        }

        let original = (textView.string as NSString).substring(with: target)
        var replacement = code

        // At the end of a file that doesn't end with a line break, new lines need one first.
        if isInsertingCode, target.length == 0, target.location == storage.length, target.location > 0,
           !CodeAssist.endsWithLineBreak(textView.string) {
            // A line break is one character, "\r\n" included.
            replacement = lineEnding + String(CodeAssist.endsWithLineBreak(replacement) ? replacement.dropLast() : replacement[...])
        }

        guard replacement != original else {
            inlineEditError = "The model didn’t change anything."
            inlineEdit = .prompting
            return
        }

        let lines = LineDiff.lines(from: original, to: replacement, context: 1_000_000)
        var shown = ""
        var tints: [CodeTextView.LineTint] = []
        var counts = (added: 0, removed: 0)

        for line in lines {
            let kind: CodeTextView.LineTint.Kind?

            switch line.kind {
            case .added:
                kind = .added
                counts.added += 1
            case .removed:
                kind = .removed
                counts.removed += 1
            case .context:
                kind = nil
            default:
                continue
            }

            let start = (shown as NSString).length + target.location
            shown += line.content + lineEnding

            if let kind {
                tints.append(.init(range: NSRange(location: start, length: (line.content + lineEnding as NSString).length), kind: kind))
            }
        }

        if !CodeAssist.endsWithLineBreak(original), !CodeAssist.endsWithLineBreak(replacement), shown.hasSuffix(lineEnding) {
            shown = String(shown.dropLast())
        }

        isAdjusting = true
        storage.replaceCharacters(in: target, with: NSAttributedString(string: shown, attributes: Self.baseAttributes))

        // Lines being taken out are dimmed.
        for tint in tints where tint.kind == .removed {
            let range = NSIntersectionRange(tint.range, NSRange(location: 0, length: storage.length))
            storage.addAttribute(.foregroundColor, value: NSColor(Color.mayuTertiary), range: range)
        }

        let shownRange = NSRange(location: target.location, length: (shown as NSString).length)
        textView.setSelectedRange(NSRange(location: target.location, length: 0))
        isAdjusting = false

        review = Review(target: target, original: original, replacement: replacement, shown: shownRange)
        textView.lineTints = tints
        textView.scrollRangeToVisible(shownRange)
        textView.window?.makeFirstResponder(textView)
        inlineEdit = .reviewing(added: counts.added, removed: counts.removed)
    }

    /// Puts the new lines in, as one step that can be undone.
    func acceptInlineEdit() {
        guard let review, let storage = textView.textStorage else {
            return
        }

        restoreOriginal(of: review)

        if textView.shouldChangeText(in: review.target, replacementString: review.replacement) {
            storage.replaceCharacters(
                in: review.target,
                with: NSAttributedString(string: review.replacement, attributes: Self.baseAttributes)
            )
            textView.didChangeText()
            textView.undoManager?.setActionName("Edit with AI")
        }

        textView.setSelectedRange(NSRange(location: review.target.location, length: (review.replacement as NSString).length))
        textView.scrollRangeToVisible(textView.selectedRange())
        finishInlineEdit()
    }

    /// Leaves the lines as they were.
    func rejectInlineEdit() {
        guard let review else {
            return
        }

        restoreOriginal(of: review)
        textView.setSelectedRange(review.target)
        finishInlineEdit()
    }

    /// Stops writing an edit, or stops asking for one.
    func cancelInlineEdit() {
        if case .reviewing = inlineEdit {
            rejectInlineEdit()
            return
        }

        editTask?.cancel()
        editTask = nil
        finishInlineEdit()
    }

    /// Stops the edit being written, so the instruction can be changed.
    func stopGenerating() {
        guard inlineEdit == .generating else {
            return
        }

        editTask?.cancel()
        editTask = nil
        inlineEdit = .prompting
        instructionFocusRequest += 1
    }

    private func restoreOriginal(of review: Review) {
        isAdjusting = true
        textView.textStorage?.replaceCharacters(
            in: review.shown,
            with: NSAttributedString(string: review.original, attributes: Self.baseAttributes)
        )
        isAdjusting = false
        self.review = nil
    }

    private func finishInlineEdit() {
        editTarget = nil
        textView.lineTints = []
        inlineEdit = .idle
        inlineEditError = nil
        instruction = ""
        isInsertingCode = false
        highlight()
        textView.window?.makeFirstResponder(textView)
    }

    // MARK: - Highlighting

    /// Waits for a pause in typing, then works out the styles away from the main thread. In a
    /// long file that takes tens of milliseconds, which used to hold up the next key.
    private func highlightSoon() {
        highlightTask?.cancel()

        highlightTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))

            guard !Task.isCancelled, let self else {
                return
            }

            self.storeDraft()

            // Longer files aren't styled, so there's no reason to copy them.
            guard self.review == nil, self.shownText.length <= SyntaxHighlighter.maximumLength else {
                return
            }

            let text = self.shownText.copy() as? String ?? ""
            let language = self.language
            let spans = await Task.detached(priority: .userInitiated) {
                Self.styledSpans(in: text, language: language)
            }.value

            // Anything typed meanwhile has asked for this again.
            guard !Task.isCancelled, let spans, self.shownText.isEqual(to: text) else {
                return
            }

            self.apply(spans)
        }
    }

    /// Styles the text at once. For when all of it was just replaced.
    private func highlight() {
        highlightTask?.cancel()

        let text = textView.string
        apply(Self.styledSpans(in: text, language: language)
            ?? [StyledSpan(range: NSRange(location: 0, length: (text as NSString).length), kind: .plain)])
    }

    nonisolated struct StyledSpan: Equatable, Sendable {
        let range: NSRange
        let kind: SyntaxHighlighter.Kind
    }

    /// The parts of the text and how each is styled, or nil if it isn't: it's too long, or in a
    /// language the highlighter doesn't know.
    nonisolated static func styledSpans(in text: String, language: String) -> [StyledSpan]? {
        let tokens = SyntaxHighlighter.tokens(in: text, language: language)

        guard tokens.count > 1 || tokens.first?.kind != .plain else {
            return nil
        }

        var location = 0

        return tokens.map { token in
            let length = token.text.utf16.count
            defer { location += length }
            return StyledSpan(range: NSRange(location: location, length: length), kind: token.kind)
        }
    }

    /// Styles keywords, strings and comments, as code in the chat is styled. Only what looks
    /// different now is touched, since the text view lays out again whatever changes.
    private func apply(_ spans: [StyledSpan]) {
        guard review == nil, let storage = textView.textStorage, !textView.hasMarkedText() else {
            return
        }

        let ghost = suggestion.map(\.range)
        var changes: [(NSRange, [NSAttributedString.Key: Any])] = []

        for span in spans {
            guard NSMaxRange(span.range) <= storage.length else {
                break
            }

            let wanted = Self.attributes(for: span.kind)

            storage.enumerateAttributes(in: span.range, options: .longestEffectiveRangeNotRequired) { current, range, _ in
                if !Self.looksTheSame(current, wanted) {
                    changes.append((range, wanted))
                }
            }
        }

        if !changes.isEmpty {
            storage.beginEditing()

            for (range, attributes) in changes {
                storage.setAttributes(attributes, range: range)
            }

            // The suggestion stays gray, whatever it says.
            if let ghost, NSMaxRange(ghost) <= storage.length {
                storage.setAttributes(Self.ghostAttributes, range: ghost)
            }

            storage.endEditing()
        }

        textView.typingAttributes = Self.baseAttributes
    }

    private static func attributes(for kind: SyntaxHighlighter.Kind) -> [NSAttributedString.Key: Any] {
        switch kind {
        case .plain: baseAttributes
        case .keyword: keywordAttributes
        case .string: stringAttributes
        case .comment: commentAttributes
        }
    }

    private static let keywordAttributes = baseAttributes.merging([.font: boldFont]) { $1 }
    private static let stringAttributes = baseAttributes.merging([.foregroundColor: NSColor(Color.mayuSecondary)]) { $1 }
    private static let commentAttributes = baseAttributes.merging(
        [.foregroundColor: NSColor(Color.mayuTertiary), .font: italicFont]
    ) { $1 }

    private static func looksTheSame(
        _ current: [NSAttributedString.Key: Any],
        _ wanted: [NSAttributedString.Key: Any]
    ) -> Bool {
        // The same objects each time, so there's rarely more to compare than their addresses.
        current.count == wanted.count
            && (current[.font] as? NSFont) == (wanted[.font] as? NSFont)
            && (current[.foregroundColor] as? NSColor) == (wanted[.foregroundColor] as? NSColor)
            && (current[.paragraphStyle] as? NSParagraphStyle) == (wanted[.paragraphStyle] as? NSParagraphStyle)
    }
}
