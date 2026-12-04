import Foundation

/// A file or folder inside the user's selected project.
nonisolated struct ProjectFileNode: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let path: String
    let isDirectory: Bool
}

/// Shared, sandbox-correct reads of the user's project folder, used by the file explorer
/// and the composer's @-mention picker.
///
/// Every call is wrapped in a security-scoped session: this app is sandboxed, and reads of
/// a user-selected folder under Desktop/Documents/Downloads silently return nothing without
/// one — that's what previously made the sidebar show "Empty folder" for a populated project.
nonisolated enum ProjectFileAccess {
    static let ignoredNames: Set<String> = [
        ".git", ".build", ".swiftpm", ".vscode", "build", "DerivedData",
        "node_modules", "Pods", ".index-build", "vendor", ".next", "dist", "out",
        ".DS_Store"
    ]

    static func children(of directoryPath: String, bookmarkData: Data?) -> [ProjectFileNode] {
        withSecurityScope(bookmarkData: bookmarkData) {
            let fileManager = FileManager.default

            guard let entries = try? fileManager.contentsOfDirectory(atPath: directoryPath) else {
                return []
            }

            let nodes: [ProjectFileNode] = entries.compactMap { name in
                guard !name.hasPrefix("."), !ignoredNames.contains(name) else {
                    return nil
                }

                let fullPath = (directoryPath as NSString).appendingPathComponent(name)
                var isDirectory: ObjCBool = false

                guard fileManager.fileExists(atPath: fullPath, isDirectory: &isDirectory) else {
                    return nil
                }

                return ProjectFileNode(
                    id: fullPath,
                    name: name,
                    path: fullPath,
                    isDirectory: isDirectory.boolValue
                )
            }

            return nodes.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory && !rhs.isDirectory
                }

                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }
    }

    /// Flat list of every file under the project, for fuzzy @-mention matching.
    static func allFiles(under rootPath: String, bookmarkData: Data?, limit: Int = 3_000) -> [ProjectFileNode] {
        withSecurityScope(bookmarkData: bookmarkData) {
            let fileManager = FileManager.default
            var results: [ProjectFileNode] = []
            var stack = [rootPath]

            while let current = stack.popLast(), results.count < limit {
                guard let entries = try? fileManager.contentsOfDirectory(atPath: current) else {
                    continue
                }

                for entry in entries where !entry.hasPrefix(".") && !ignoredNames.contains(entry) {
                    // Checked here too: one folder can hold far more files than the limit.
                    guard results.count < limit else {
                        break
                    }

                    let fullPath = (current as NSString).appendingPathComponent(entry)
                    var isDirectory: ObjCBool = false

                    guard fileManager.fileExists(atPath: fullPath, isDirectory: &isDirectory) else {
                        continue
                    }

                    if isDirectory.boolValue {
                        if !isSymbolicLink(atPath: fullPath) {
                            stack.append(fullPath)
                        }
                    } else {
                        results.append(
                            ProjectFileNode(id: fullPath, name: entry, path: fullPath, isDirectory: false)
                        )
                    }
                }
            }

            return results
        }
    }

    static func readTextContent(atPath path: String, bookmarkData: Data?, maxBytes: Int = 2_000_000) -> String? {
        withSecurityScope(bookmarkData: bookmarkData) {
            boundedData(atPath: path, maxBytes: maxBytes).flatMap { String(data: $0, encoding: .utf8) }
        }
    }

    /// A regular file's bytes, or nil if it's larger than `maxBytes`, missing, or not a regular
    /// file. It never reads more than `maxBytes + 1` bytes, so a multi-gigabyte model file in the
    /// project costs nothing. Checking the size first isn't enough: `attributesOfItem` gives a
    /// symlink's own size, not its target's. Caller must already hold the security scope.
    static func boundedData(atPath path: String, maxBytes: Int) -> Data? {
        // Non-blocking, so opening a named pipe can't hang. It changes nothing for regular files.
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)

        guard descriptor >= 0 else {
            return nil
        }

        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }

        var info = stat()

        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= Int64(maxBytes) else {
            return nil
        }

        do {
            // The file can grow after the check above, so the read is bounded as well.
            let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
            return data.count <= maxBytes ? data : nil
        } catch {
            return nil
        }
    }

    /// Whether the path is itself a symlink. `fileExists(atPath:isDirectory:)` follows links, so a
    /// walk that relies on it alone can leave the project, or go round in a loop.
    static func isSymbolicLink(atPath path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType == .typeSymbolicLink
    }

    enum PathKind: Sendable {
        case missing
        case file
        case directory
    }

    static func kind(atPath path: String, bookmarkData: Data?) -> PathKind {
        withSecurityScope(bookmarkData: bookmarkData) {
            var isDirectory: ObjCBool = false

            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
                return .missing
            }

            return isDirectory.boolValue ? .directory : .file
        }
    }

    /// Path relative to the project root, for display and for @-mentions.
    static func relativePath(_ fullPath: String, projectRoot: String) -> String {
        let root = projectRoot.hasSuffix("/") ? projectRoot : projectRoot + "/"

        if fullPath.hasPrefix(root) {
            return String(fullPath.dropFirst(root.count))
        }

        return (fullPath as NSString).lastPathComponent
    }

    static func withSecurityScope<T>(bookmarkData: Data?, _ body: () -> T) -> T {
        guard let bookmarkData else {
            return body()
        }

        var isStale = false
        guard let scopedURL = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return body()
        }

        let isAccessing = scopedURL.startAccessingSecurityScopedResource()

        defer {
            if isAccessing {
                scopedURL.stopAccessingSecurityScopedResource()
            }
        }

        return body()
    }
}
