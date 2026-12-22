import Foundation

/// Reading files that don't page well by lines: minified JSON, bundled scripts, and other
/// files with very long lines, like a 12 MB food catalog on one line.
nonisolated enum LargeFileReading {
    /// A line longer than this means the file is minified, so lines are no use for paging.
    static let longLineLength = 2_000
    /// How much text one character window shows by default.
    static let defaultCharacterCount = 20_000
    /// Characters shown on each side of a match in a long line.
    static let snippetRadius = 100

    /// Whether any line is too long to page through by lines.
    static func hasLongLines(_ text: String) -> Bool {
        var length = 0

        for character in text.utf8 {
            if character == UInt8(ascii: "\n") {
                length = 0
            } else {
                length += 1

                if length > longLineLength {
                    return true
                }
            }
        }

        return false
    }

    // MARK: - Character windows

    /// Part of the text, by character position, with how to read on.
    static func characterWindow(of text: String, path: String, offset: Int, count: Int) -> String {
        let total = text.count

        guard offset < total else {
            return "Error: '\(path)' has only \(total.formatted()) characters, but char_offset \(offset.formatted()) was requested."
        }

        let start = text.index(text.startIndex, offsetBy: max(offset, 0))
        let end = text.index(start, offsetBy: min(max(count, 1), total - offset))
        var result = "Characters \(offset.formatted())–\((offset + text.distance(from: start, to: end)).formatted()) of \(total.formatted()) in '\(path)':\n"
        result += String(text[start..<end])

        let next = offset + text.distance(from: start, to: end)

        if next < total {
            result += "\n\n… \((total - next).formatted()) more characters. Read them with char_offset: \(next)."
        }

        return result
    }

    // MARK: - JSON outlines

    /// What a big JSON file holds: its shape, which keys its entries have and how many have
    /// each, duplicates, and the first few entries. Nil if it isn't JSON.
    static func jsonOutline(_ data: Data, path: String, characterLimit: Int) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }

        let size = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
        var lines = ["'\(path)' is \(size) of JSON with very long lines, so here's an outline of it instead of the raw text."]

        switch object {
        case let array as [Any]:
            lines.append("Top level: an array of \(array.count.formatted()) items.")
            lines += outline(ofItems: array)

        case let dictionary as [String: Any]:
            lines.append("Top level: an object with \(dictionary.count.formatted()) keys.")

            for key in dictionary.keys.sorted().prefix(40) {
                let value = dictionary[key]!
                lines.append("- \(key): \(describe(value))")

                // A catalog is often an object holding one big array.
                if let items = value as? [Any], items.count > 1 {
                    lines += outline(ofItems: items).map { "  " + $0 }
                }
            }

            if dictionary.count > 40 {
                lines.append("- … and \((dictionary.count - 40).formatted()) more keys")
            }

        default:
            lines.append("Top level: \(describe(object)).")
        }

        lines.append("")
        lines.append("To read the raw text, call read_file again with char_offset (and char_count, up to \(defaultCharacterCount.formatted())). To find particular entries, use search_files: matches in long lines show the text around them.")

        let text = lines.joined(separator: "\n")
        return text.count > characterLimit ? String(text.prefix(characterLimit)) + "\n… [outline cut short]" : text
    }

    private static func outline(ofItems items: [Any]) -> [String] {
        let objects = items.compactMap { $0 as? [String: Any] }

        guard !objects.isEmpty else {
            return items.first.map { ["Items look like: \(describe($0))"] } ?? []
        }

        var lines: [String] = []

        if objects.count < items.count {
            lines.append("\((items.count - objects.count).formatted()) items aren't objects.")
        }

        // Which keys entries have, and how many have each. Missing fields stand out.
        var counts: [String: Int] = [:]
        var examples: [String: Any] = [:]

        for object in objects {
            for (key, value) in object {
                counts[key, default: 0] += 1

                if examples[key] == nil, !(value is NSNull) {
                    examples[key] = value
                }
            }
        }

        lines.append("Keys of the \(objects.count.formatted()) objects (how many have each):")

        for key in counts.keys.sorted(by: { counts[$0]! != counts[$1]! ? counts[$0]! > counts[$1]! : $0 < $1 }).prefix(60) {
            let missing = objects.count - counts[key]!
            let note = missing > 0 ? ", missing in \(missing.formatted())" : ""
            lines.append("- \(key): \(counts[key]!.formatted())\(note), e.g. \(describe(examples[key] ?? NSNull()))")
        }

        // Repeated identifiers or names usually mean duplicate entries.
        for key in ["id", "name", "title", "slug", "code"] where counts[key] != nil {
            let values = objects.compactMap { object -> String? in
                guard let value = object[key], !(value is NSNull) else {
                    return nil
                }

                return (value as? String)?.lowercased() ?? "\(value)"
            }
            let duplicates = values.count - Set(values).count

            if duplicates > 0 {
                lines.append("Duplicate \(key) values: \(duplicates.formatted()).")
            }
        }

        lines.append("First entries:")

        for object in objects.prefix(2) {
            lines.append(pretty(object, limit: 2_500))
        }

        return lines
    }

    private static func describe(_ value: Any) -> String {
        switch value {
        case is NSNull:
            return "null"
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID():
            return number.boolValue ? "true" : "false"
        case let number as NSNumber:
            return "number (\(number))"
        case let string as String:
            let clipped = string.count > 40 ? String(string.prefix(40)) + "…" : string
            return "text (\"\(clipped)\")"
        case let array as [Any]:
            return "array of \(array.count.formatted())"
        case let dictionary as [String: Any]:
            let keys = dictionary.keys.sorted()
            return "object with " + keys.prefix(8).joined(separator: ", ") + (keys.count > 8 ? ", …" : "")
        default:
            return "\(type(of: value))"
        }
    }

    private static func pretty(_ object: Any, limit: Int) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else {
            return "\(object)"
        }

        let text = String(decoding: data, as: UTF8.self)
        return text.count > limit ? String(text.prefix(limit)) + "\n…" : text
    }

    // MARK: - Search snippets

    /// Each match in a long line, with the text around it, since printing the line itself
    /// could mean printing the whole file.
    static func matchSnippets(
        in line: String,
        matcher: LineMatcher,
        limit: Int
    ) -> [(column: Int, snippet: String)] {
        let ranges = matcher.ranges(in: line, limit: limit)

        // Counted on from the last match, so a huge line is walked once, not once per match.
        var counted = line.startIndex
        var column = 0

        return ranges.map { range in
            column += line.distance(from: counted, to: range.lowerBound)
            counted = range.lowerBound

            let start = line.index(range.lowerBound, offsetBy: -snippetRadius, limitedBy: line.startIndex) ?? line.startIndex
            let end = line.index(range.upperBound, offsetBy: snippetRadius, limitedBy: line.endIndex) ?? line.endIndex
            let prefix = start > line.startIndex ? "…" : ""
            let suffix = end < line.endIndex ? "…" : ""
            return (column, prefix + line[start..<end] + suffix)
        }
    }
}

/// Looks for what `search_files` was given, as text or as a pattern, within a time limit.
nonisolated final class LineMatcher {
    /// For one file.
    private static let fileTimeLimit: TimeInterval = 3

    private let query: String
    private let regex: NSRegularExpression?
    private let deadline: Date
    private var fileDeadline: Date
    /// The last search was given up partway, so finding nothing doesn't mean there's nothing.
    private(set) var ranOutOfTime = false

    init(query: String, regex: NSRegularExpression?, deadline: Date) {
        self.query = query
        self.regex = regex
        self.deadline = deadline
        fileDeadline = deadline
    }

    var isPastDeadline: Bool {
        Date() >= deadline
    }

    func startFile() {
        fileDeadline = min(deadline, Date() + Self.fileTimeLimit)
        ranOutOfTime = false
    }

    func matches(_ text: String) -> Bool {
        !nsRanges(in: text as NSString, limit: 1).isEmpty
    }

    func ranges(in text: String, limit: Int) -> [Range<String.Index>] {
        nsRanges(in: text as NSString, limit: limit).compactMap { Range($0, in: text) }
    }

    /// As an `NSString`, which finds text in a long file many times faster than a Swift string.
    private func nsRanges(in text: NSString, limit: Int) -> [NSRange] {
        var ranges: [NSRange] = []
        let whole = NSRange(location: 0, length: text.length)

        guard limit > 0 else {
            return []
        }

        guard let regex else {
            var rest = whole

            while ranges.count < limit {
                let found = text.range(of: query, options: .caseInsensitive, range: rest)

                guard found.location != NSNotFound, found.length > 0 else {
                    break
                }

                ranges.append(found)
                rest = NSRange(location: NSMaxRange(found), length: text.length - NSMaxRange(found))
            }

            return ranges
        }

        // It calls back while it works too, which is the chance to stop it.
        regex.enumerateMatches(in: text as String, options: .reportProgress, range: whole) { match, _, stop in
            if let match {
                ranges.append(match.range)
            }

            if ranges.count >= limit {
                stop.pointee = true
            } else if Task.isCancelled || Date() >= fileDeadline {
                ranOutOfTime = true
                stop.pointee = true
            }
        }

        return ranges
    }
}
