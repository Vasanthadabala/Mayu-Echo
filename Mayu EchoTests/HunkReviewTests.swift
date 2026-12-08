import Foundation
import Testing
@testable import Mayu_Echo

/// Keeping or leaving out each part of an edit, as Cursor does.
struct HunkReviewTests {
    private let original = "alpha\nbeta\ngamma\ndelta\nepsilon\nzeta\neta\ntheta\niota\nkappa\n"
    /// Three separate changes: one line changed, two lines taken out, one line added.
    private let proposed = "alpha\nBETA\ngamma\ndelta\neta\ntheta\niota\niota two\nkappa\n"

    @Test func findsEachPartOfTheChange() throws {
        let hunks = LineDiff.hunks(from: original, to: proposed)
        try #require(hunks.count == 3)

        #expect(hunks[0].removed == ["beta\n"] && hunks[0].added == ["BETA\n"])
        #expect(hunks[0].title == "Line 2")
        #expect(hunks[1].removed == ["epsilon\n", "zeta\n"] && hunks[1].added.isEmpty)
        #expect(hunks[1].title == "Lines 5–6")
        #expect(hunks[2].removed.isEmpty && hunks[2].added == ["iota two\n"])
    }

    @Test func keepingEverythingOrNothingGivesEitherVersion() {
        let hunks = LineDiff.hunks(from: original, to: proposed)

        #expect(LineDiff.applying(Set(hunks.map(\.id)), of: hunks, to: original) == proposed)
        #expect(LineDiff.applying([], of: hunks, to: original) == original)
    }

    @Test func keepsOnlyThePartsChosen() {
        let hunks = LineDiff.hunks(from: original, to: proposed)

        // The first and last changes, but not taking the two lines out.
        #expect(LineDiff.applying([0, 2], of: hunks, to: original)
            == "alpha\nBETA\ngamma\ndelta\nepsilon\nzeta\neta\ntheta\niota\niota two\nkappa\n")
    }

    @Test(arguments: [
        ("a\nb\nc", "a\nB\nc\n"),
        ("a\r\nb\r\n", "a\r\nb\r\nc\r\n"),
        ("", "new\nfile\n"),
        ("gone\n", ""),
        ("same\n", "same\n"),
        ("x\ny\nz\n", "z\ny\nx\n")
    ])
    func rebuildsExactlyWhateverTheLineEndings(pair: (String, String)) {
        let hunks = LineDiff.hunks(from: pair.0, to: pair.1)

        #expect(LineDiff.applying(Set(hunks.map(\.id)), of: hunks, to: pair.0) == pair.1)
        #expect(LineDiff.applying([], of: hunks, to: pair.0) == pair.0)
    }

    @Test func partsShowTheirLinesWithoutEndings() {
        let hunks = LineDiff.hunks(from: "a\r\nb\r\nc\r\n", to: "a\r\nB\r\nc\r\n")
        let lines = hunks[0].diffLines

        #expect(lines.map(\.content) == ["a", "b", "B", "c"])
        #expect(lines.map(\.kind) == [.context, .removed, .added, .context])
        #expect(lines[1].oldLine == 2 && lines[2].newLine == 2)
    }
}
