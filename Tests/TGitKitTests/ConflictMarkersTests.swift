import XCTest
@testable import TGitKit

/// 冲突标记解析：决定"逐个冲突块选一次"能不能可靠地拼回文件。
final class ConflictMarkersTests: XCTestCase {

    private let sample = """
    line one
    <<<<<<< HEAD
    ours a
    ours b
    =======
    theirs a
    >>>>>>> feature
    
    line after
    """

    func testSplitsIntoTextAndBlocks() {
        let parsed = ConflictMarkers.parse(sample)
        XCTAssertTrue(parsed.hasConflicts)
        XCTAssertEqual(parsed.blocks.count, 1)
        XCTAssertEqual(parsed.blocks[0].ours, "ours a\nours b")
        XCTAssertEqual(parsed.blocks[0].theirs, "theirs a")
        XCTAssertEqual(parsed.blocks[0].oursLabel, "HEAD")
        XCTAssertEqual(parsed.blocks[0].theirsLabel, "feature")
    }

    func testRenderKeepsMarkersWhenUnresolved() {
        let parsed = ConflictMarkers.parse(sample)
        let rendered = ConflictMarkers.render(parsed, blocks: parsed.blocks)
        XCTAssertTrue(rendered.contains("<<<<<<< HEAD"))
        XCTAssertTrue(rendered.contains("======="))
        XCTAssertTrue(rendered.contains(">>>>>>> feature"))
    }

    func testRenderOursChoice() {
        var parsed = ConflictMarkers.parse(sample)
        parsed.blocks[0].choice = .ours
        let rendered = ConflictMarkers.render(parsed, blocks: parsed.blocks)
        XCTAssertFalse(rendered.contains("<<<<<<<"))
        XCTAssertTrue(rendered.contains("ours a"))
        XCTAssertFalse(rendered.contains("theirs a"))
        XCTAssertTrue(rendered.contains("line one"))
        XCTAssertTrue(rendered.contains("line after"))
    }

    func testRenderBothChoice() {
        var parsed = ConflictMarkers.parse(sample)
        parsed.blocks[0].choice = .both
        let rendered = ConflictMarkers.render(parsed, blocks: parsed.blocks)
        XCTAssertTrue(rendered.contains("ours a"))
        XCTAssertTrue(rendered.contains("theirs a"))
        XCTAssertFalse(rendered.contains("======="))
    }

    /// diff3 风格的 `|||||||` 基线标记也要能吃掉，不能当成正文。
    func testParsesDiff3BaseSection() {
        let text = """
        before
        <<<<<<< ours
        A
        ||||||| base
        B
        =======
        C
        >>>>>>> theirs
        after
        """
        let parsed = ConflictMarkers.parse(text)
        XCTAssertEqual(parsed.blocks.count, 1)
        XCTAssertEqual(parsed.blocks[0].base, "B")
        XCTAssertEqual(parsed.blocks[0].ours, "A")
        XCTAssertEqual(parsed.blocks[0].theirs, "C")
    }

    func testNoMarkersYieldsSingleTextSegment() {
        let parsed = ConflictMarkers.parse("just\nplain\ntext")
        XCTAssertFalse(parsed.hasConflicts)
        XCTAssertEqual(parsed.segments.count, 1)
        if case .text(let content) = parsed.segments[0].kind {
            XCTAssertEqual(content, "just\nplain\ntext")
        } else {
            XCTFail("应当是文本片段")
        }
    }

    func testMultipleBlocks() {
        let text = """
        <<<<<<< a
        1
        =======
        2
        >>>>>>> b
        middle
        <<<<<<< a
        3
        =======
        4
        >>>>>>> b
        """
        let parsed = ConflictMarkers.parse(text)
        XCTAssertEqual(parsed.blocks.count, 2)
    }

    // MARK: - 选择搬运

    private func conflictedText(ours: String, theirs: String) -> String {
        """
        head
        <<<<<<< a
        \(ours)
        =======
        \(theirs)
        >>>>>>> b
        tail
        """
    }

    func testCarryChoicesKeepsSelectionForSameContent() {
        var first = ConflictMarkers.parse(conflictedText(ours: "1", theirs: "2"))
        first.blocks[0].choice = .theirs

        var second = ConflictMarkers.parse(conflictedText(ours: "1", theirs: "2"))
        ConflictMarkers.carryChoices(from: first, into: &second)
        XCTAssertEqual(second.blocks[0].choice, .theirs, "内容没变，选择要保留")
    }

    func testCarryChoicesDropsSelectionWhenContentChanged() {
        var first = ConflictMarkers.parse(conflictedText(ours: "1", theirs: "2"))
        first.blocks[0].choice = .ours

        var second = ConflictMarkers.parse(conflictedText(ours: "1 改了", theirs: "2"))
        ConflictMarkers.carryChoices(from: first, into: &second)
        XCTAssertEqual(second.blocks[0].choice, .unresolved, "内容变了就不能沿用旧选择")
    }

    func testCarryChoicesMatchesSecondBlockByContent() {
        let text = """
        <<<<<<< a
        1
        =======
        2
        >>>>>>> b
        <<<<<<< a
        3
        =======
        4
        >>>>>>> b
        """
        var first = ConflictMarkers.parse(text)
        first.blocks[1].choice = .both

        var second = ConflictMarkers.parse(text)
        ConflictMarkers.carryChoices(from: first, into: &second)
        XCTAssertEqual(second.blocks[0].choice, .unresolved)
        XCTAssertEqual(second.blocks[1].choice, .both)
    }
}

final class LineHighlighterTests: XCTestCase {
    func testFlagsLinesMissingFromBase() {
        let flags = LineHighlighter.addedFlags(base: "a\nb", side: "a\nb\nc")
        XCTAssertEqual(flags, [false, false, true])
    }

    func testWithoutBaseEverythingIsNew() {
        let flags = LineHighlighter.addedFlags(base: nil, side: "x\ny")
        XCTAssertEqual(flags, [true, true])
    }
}
