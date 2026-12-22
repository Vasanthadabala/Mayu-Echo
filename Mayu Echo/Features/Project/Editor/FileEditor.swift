import AppKit
import SwiftUI

/// A file open in Files: edit it, save with ⌘S, accept suggestions with Tab, and change lines
/// with ⌘K.
struct FileEditor: View {
    @ObservedObject var editor: CodeEditorController
    let path: String
    let projectPath: String
    let bookmarkData: Data?
    /// Nil when the chat has no model to write code with.
    let assistant: CodeAssistant?
    /// Whether it takes the whole panel, hiding the list of files.
    @Binding var isExpanded: Bool
    let close: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @EnvironmentObject private var appSettings: AppSettings

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline()

            if editor.isMissing, editor.content == .editing {
                notice(
                    editor.isDirty
                        ? "This file was deleted or moved. Saving puts it back here."
                        : "This file was deleted or moved.",
                    action: editor.isDirty ? "Discard and Close" : "Close File"
                ) {
                    editor.discardAndClose()
                    close()
                }
            } else if editor.changedOnDisk {
                notice(
                    "This file changed on disk. Your unsaved changes are kept.",
                    action: "Use Disk Version",
                    perform: editor.revert
                )
                .help("Undo (⌘Z) brings your changes back")
            }

            if let error = editor.saveError {
                notice(error, action: "Try Again", isError: true) { editor.save() }
            }

            ZStack(alignment: .bottom) {
                // Always there, so the text view keeps its place while a file loads.
                CodeEditorView(controller: editor)
                    .opacity(editor.content == .editing ? 1 : 0)

                switch editor.content {
                case .none, .loading:
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .unavailable:
                    ContentUnavailableView(
                        "Can’t open this file",
                        systemImage: "eye.slash",
                        description: Text(editor.isMissing ? "It was deleted or moved." : "It’s too large or isn’t text.")
                    )
                case .editing:
                    if editor.inlineEdit != .idle {
                        InlineEditBar(editor: editor)
                            .padding(10)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.mayuSmooth, value: editor.inlineEdit == .idle)

            if editor.content == .editing {
                Hairline()
                statusBar
            }
        }
        .background { Color.mayuCode }
        .task(id: path) {
            await editor.open(path: path, projectPath: projectPath, bookmarkData: bookmarkData)
        }
        .task(id: isEnabled) {
            // Picks up the agent's edits, and anyone else's, while the file is on screen.
            // Not while another app is in front: coming back, it catches up within a moment.
            while isEnabled, !Task.isCancelled {
                if NSApp.isActive {
                    await editor.checkDisk()
                }

                try? await Task.sleep(for: .seconds(1.5))
            }
        }
        .onChange(of: AssistantState(assistant), initial: true) { editor.assistant = assistant }
        .onChange(of: appSettings.suggestCode, initial: true) { editor.suggestsCode = appSettings.suggestCode }
        .onDisappear { editor.storeDraft() }
        .confirmationDialog(
            "“\((path as NSString).lastPathComponent)” changed on disk since you opened it.",
            isPresented: $editor.isConfirmingOverwrite
        ) {
            Button("Save Anyway") { editor.save(overwriting: true) }
            Button("Use Disk Version", role: .destructive) { editor.revert() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saving replaces those changes with yours. Using the disk version replaces yours, and Undo (⌘Z) brings them back.")
        }
    }

    private var header: some View {
        HStack(spacing: 2) {
            Text(ProjectFileAccess.relativePath(path, projectRoot: projectPath))
                .font(.mayuCodeSmall)
                .foregroundStyle(Color.mayuSecondary)
                .lineLimit(1)
                .truncationMode(.head)
                .help(path)

            if editor.isDirty {
                Circle()
                    .fill(Color.mayuSecondary)
                    .frame(width: 6, height: 6)
                    .padding(.leading, 6)
                    .help("Unsaved changes")
                    .accessibilityLabel("Unsaved changes")
            }

            if editor.isReadOnly {
                Text("Read only")
                    .font(.mayuCaption)
                    .foregroundStyle(Color.mayuTertiary)
                    .padding(.leading, 6)
                    .help("Lines this long are cut short to show, so the file can’t be edited here.")
            }

            Spacer(minLength: 8)

            if editor.isDirty {
                if !editor.isMissing {
                    Button("Revert") { editor.revert() }
                        .buttonStyle(.mayuQuiet)
                        .help("Go back to the saved file. Undo (⌘Z) brings your changes back.")
                }

                Button("Save") { editor.save() }
                    .buttonStyle(.mayuSecondary)
                    .help("Save (⌘S)")
                    .padding(.trailing, 4)
            }

            CopyButton(title: "Copy contents", size: 24) { editor.text }
                .disabled(editor.content != .editing)

            IconButton(
                isExpanded ? "Show the files" : "Hide the files",
                systemImage: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                size: 24
            ) {
                withAnimation(.mayuSmooth) { isExpanded.toggle() }
            }

            IconButton("Open in its default app", systemImage: "arrow.up.forward.app", size: 24) {
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
            }

            IconButton("Close file", systemImage: "xmark", size: 24, action: close)
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 36)
    }

    private var statusBar: some View {
        HStack(spacing: 10) {
            if editor.isReadOnly {
                EmptyView()
            } else if let reason = assistant?.busyReason {
                Text(reason)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else if assistant != nil {
                Text("⌘K to edit with AI")
            }

            Spacer(minLength: 8)

            Text("Ln \(editor.cursor.line), Col \(editor.cursor.column)")
                .monospacedDigit()
        }
        .font(.mayuCaption)
        .foregroundStyle(Color.mayuTertiary)
        .padding(.horizontal, 14)
        .frame(height: 24)
    }

    private func notice(
        _ text: String,
        action: String,
        isError: Bool = false,
        perform: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Text(text)
                .font(.mayuCaption)
                .foregroundStyle(isError ? Color.mayuRemoved : Color.mayuSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            Button(action, action: perform)
                .buttonStyle(.mayuQuiet)
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 4)
        .background { Color.mayuFill }
    }
}

/// What changes about the chat's model that the editor needs to know.
private struct AssistantState: Equatable {
    let owner: ObjectIdentifier?
    let busyReason: String?

    init(_ assistant: CodeAssistant?) {
        owner = assistant?.owner
        busyReason = assistant?.busyReason
    }
}

/// Asks what to do with the marked lines, then offers the result to keep or throw away.
private struct InlineEditBar: View {
    @ObservedObject var editor: CodeEditorController
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch editor.inlineEdit {
            case .idle:
                EmptyView()
            case .prompting:
                prompt
            case .generating:
                generating
            case .reviewing(let added, let removed):
                review(added: added, removed: removed)
            }

            if let error = editor.inlineEditError {
                Text(error)
                    .font(.mayuCaption)
                    .foregroundStyle(Color.mayuRemoved)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: 560)
        .mayuFloatingPanel(radius: 14)
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .onChange(of: editor.instructionFocusRequest, initial: true) {
            if editor.inlineEdit == .prompting {
                isFocused = true
            }
        }
    }

    private var prompt: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 12))
                .foregroundStyle(Color.mayuSecondary)

            TextField(
                editor.isInsertingCode ? "Describe the code to write here" : "Describe the change to these lines",
                text: $editor.instruction
            )
            .textFieldStyle(.plain)
            .font(.mayuLabel)
            .focused($isFocused)
            .onSubmit(editor.submitInlineEdit)
            .onKeyPress(.escape) {
                editor.cancelInlineEdit()
                return .handled
            }

            Button("Write") { editor.submitInlineEdit() }
                .buttonStyle(.mayuPrimary)
                .disabled(editor.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            IconButton("Cancel (⎋)", systemImage: "xmark", size: 22, action: editor.cancelInlineEdit)
        }
    }

    private var generating: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)

            Text(editor.instruction)
                .font(.mayuLabel)
                .foregroundStyle(Color.mayuSecondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 8)

            Button("Stop") { editor.stopGenerating() }
                .buttonStyle(.mayuSecondary)
        }
    }

    private func review(added: Int, removed: Int) -> some View {
        HStack(spacing: 8) {
            Text("+\(added)")
                .foregroundStyle(Color.mayuAdded)
            Text("−\(removed)")
                .foregroundStyle(Color.mayuRemoved)

            Text(editor.instruction)
                .foregroundStyle(Color.mayuSecondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 8)

            Button("Reject") { editor.rejectInlineEdit() }
                .buttonStyle(.mayuSecondary)
                .help("Reject (⎋)")
            Button("Accept") { editor.acceptInlineEdit() }
                .buttonStyle(.mayuPrimary)
                .help("Accept (⌘↩)")
        }
        .font(.mayuLabel.monospacedDigit())
    }
}
