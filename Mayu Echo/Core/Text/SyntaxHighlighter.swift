import Foundation

/// Finds the parts of code worth styling. It only needs to be good enough to make code easier
/// to scan, so it recognizes comments, strings, and keywords without fully parsing anything.
nonisolated enum SyntaxHighlighter {
    enum Kind: Equatable, Sendable {
        case plain
        case keyword
        case string
        case comment
    }

    struct Token: Equatable, Sendable {
        let kind: Kind
        var text: String
    }

    /// Styling more than this is too slow to do while scrolling.
    static let maximumLength = 40_000

    /// Splits code into tokens. Joining their text always gives back exactly the same code.
    static func tokens(in code: String, language: String) -> [Token] {
        guard let grammar = Grammar.forLanguage(language), code.utf8.count <= maximumLength else {
            return [Token(kind: .plain, text: code)]
        }

        let characters = Array(code)
        var tokens: [Token] = []
        var index = 0

        // Converted once here: `matches` runs for nearly every character, so it mustn't
        // allocate.
        let blockComment = grammar.blockComment.map { (open: Array($0.open), close: Array($0.close)) }
        let lineComments = grammar.lineComments.map { Array($0) }

        func matches(_ marker: [Character], at position: Int) -> Bool {
            guard position + marker.count <= characters.count else {
                return false
            }

            return marker.indices.allSatisfy { characters[position + $0] == marker[$0] }
        }

        func add(_ kind: Kind, upTo end: Int) {
            let text = String(characters[index..<end])
            index = end

            // Join neighbours of the same kind, so there are fewer pieces to style.
            if tokens.last?.kind == kind {
                tokens[tokens.count - 1].text += text
            } else {
                tokens.append(Token(kind: kind, text: text))
            }
        }

        while index < characters.count {
            let character = characters[index]

            if let block = blockComment, matches(block.open, at: index) {
                var end = index + block.open.count
                while end < characters.count, !matches(block.close, at: end) {
                    end += 1
                }
                add(.comment, upTo: min(end + block.close.count, characters.count))

            } else if lineComments.contains(where: { matches($0, at: index) }),
                      startsComment(at: index, in: characters, grammar: grammar) {
                var end = index
                while end < characters.count, !characters[end].isNewline {
                    end += 1
                }
                add(.comment, upTo: end)

            } else if grammar.quotes.contains(character) {
                add(.string, upTo: endOfString(startingAt: index, in: characters))

            } else if character.isLetter || character == "_" || character == "@" {
                var end = index + 1
                while end < characters.count,
                      characters[end].isLetter || characters[end].isNumber || characters[end] == "_" {
                    end += 1
                }

                let word = String(characters[index..<end])
                let key = grammar.ignoresCase ? word.lowercased() : word
                add(grammar.keywords.contains(key) ? .keyword : .plain, upTo: end)

            } else {
                add(.plain, upTo: index + 1)
            }
        }

        return tokens
    }

    /// In shell scripts, "#" only starts a comment at the start of a word, so "$#" doesn't.
    private static func startsComment(at index: Int, in characters: [Character], grammar: Grammar) -> Bool {
        !grammar.commentsStartWords || index == 0 || characters[index - 1].isWhitespace
    }

    private static func endOfString(startingAt start: Int, in characters: [Character]) -> Int {
        let quote = characters[start]
        let isTriple = quote != "`" && start + 2 < characters.count
            && characters[start + 1] == quote && characters[start + 2] == quote
        var index = start + (isTriple ? 3 : 1)

        while index < characters.count {
            if characters[index] == "\\" {
                index += 2
                continue
            }

            if isTriple {
                if index + 2 < characters.count, characters[index] == quote,
                   characters[index + 1] == quote, characters[index + 2] == quote {
                    return index + 3
                }
            } else if characters[index] == quote {
                return index + 1
            } else if characters[index].isNewline, quote != "`" {
                // Most strings can't span lines. Stopping here keeps one stray apostrophe
                // from styling the rest of the code.
                return index
            }

            index += 1
        }

        return characters.count
    }

    private struct Grammar: Sendable {
        let keywords: Set<String>
        var lineComments = ["//"]
        var blockComment: (open: String, close: String)? = ("/*", "*/")
        var quotes: Set<Character> = ["\"", "'"]
        var ignoresCase = false
        var commentsStartWords = false

        static func forLanguage(_ name: String) -> Grammar? {
            switch name.lowercased() {
            case "swift": return swift
            case "js", "jsx", "javascript", "ts", "tsx", "typescript", "mjs", "cjs": return javaScript
            case "py", "python", "python3": return python
            case "rb", "ruby": return ruby
            case "sh", "bash", "zsh", "shell", "console": return shell
            case "c", "h", "cpp", "c++", "cc", "hpp", "objc", "objective-c", "m", "mm", "metal",
                 "java", "kt", "kotlin", "cs", "csharp", "c#", "dart", "php", "scala":
                return cFamily
            case "go", "golang": return go
            case "rs", "rust": return rust
            case "sql": return sql
            case "json", "jsonc", "json5": return json
            case "yaml", "yml", "toml", "ini", "dockerfile", "makefile", "make": return config
            case "css", "scss", "less": return css
            default: return nil
            }
        }

        private static func words(_ list: String) -> Set<String> {
            Set(list.split(separator: " ").map(String.init))
        }

        private static let swift = Grammar(
            keywords: words("actor any as associatedtype async await borrowing break case catch class consuming continue default defer deinit do else enum extension fallthrough false fileprivate final for func get guard if import in indirect init inout internal is lazy let mutating nil nonisolated open operator override private protocol public repeat required rethrows return self Self set some static struct subscript super switch throw throws true try typealias unowned var weak where while @MainActor @Published @State @Binding @Environment @Observable @main"),
            quotes: ["\""]
        )
        private static let javaScript = Grammar(
            keywords: words("abstract as async await break case catch class const continue debugger declare default delete do else enum export extends false finally for from function get if implements import in instanceof interface keyof let namespace new null of private protected public readonly return satisfies set static super switch this throw true try type typeof undefined var void while yield"),
            quotes: ["\"", "'", "`"]
        )
        private static let python = Grammar(
            keywords: words("False None True and as assert async await break case class continue def del elif else except finally for from global if import in is lambda match nonlocal not or pass raise return self try while with yield"),
            lineComments: ["#"],
            blockComment: nil
        )
        private static let ruby = Grammar(
            keywords: words("alias and begin break case class def do else elsif end ensure false for if in module next nil not or raise rescue return self super then true unless until when while yield"),
            lineComments: ["#"],
            blockComment: nil
        )
        private static let shell = Grammar(
            keywords: words("case do done elif else esac exit export fi for function if in local return set then unset until while"),
            lineComments: ["#"],
            blockComment: nil,
            commentsStartWords: true
        )
        private static let cFamily = Grammar(
            keywords: words("abstract auto bool boolean break byte case catch char class const constexpr continue default delete do double else enum explicit extends extern false final finally float for fun function goto if implements import inline int interface internal is kernel long namespace new null nullptr object operator override package private protected public record return sealed short signed sizeof static struct super switch template this throw throws true try typedef typename union unsigned using val var virtual void volatile when while")
        )
        private static let go = Grammar(
            keywords: words("break case chan const continue default defer else fallthrough false for func go goto if import interface map nil package range return select struct switch true type var"),
            quotes: ["\"", "`"]
        )
        private static let rust = Grammar(
            keywords: words("as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait true type unsafe use where while"),
            // A single quote usually starts a lifetime ('a), not a string.
            quotes: ["\""]
        )
        private static let sql = Grammar(
            keywords: words("add all alter and as asc begin between by case column commit constraint create cross default delete desc distinct drop else end exists false foreign from full group having in index inner insert into is join key left like limit not null offset on or order outer primary references right rollback select set table then true union unique update values view when where with"),
            lineComments: ["--"],
            ignoresCase: true
        )
        private static let json = Grammar(keywords: words("true false null"), quotes: ["\""])
        private static let config = Grammar(
            keywords: words("true false null yes no on off"),
            lineComments: ["#"],
            blockComment: nil,
            commentsStartWords: true
        )
        private static let css = Grammar(
            keywords: words("@media @import @keyframes @supports @font @layer @container important"),
            lineComments: []
        )
    }
}
