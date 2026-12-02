import XCTest
@testable import TGitKit

/// 编辑缓冲区：行级修改、脏标记、撤销动作、保存后的基线刷新。
final class EditableDocumentTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tgit-doc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
        try super.tearDownWithError()
    }

    private func makeDocument(_ text: String, name: String = "a.txt") throws -> EditableDocument {
        let target = dir.appendingPathComponent(name)
        try text.write(to: target, atomically: true, encoding: .utf8)
        return EditableDocument(file: try WorktreeFileCodec.read(at: target))
    }

    func testReplaceLineMarksDirty() throws {
        var doc = try makeDocument("one\ntwo\n")
        XCTAssertFalse(doc.isDirty)

        let edit = doc.replaceLine(at: 1, with: "TWO")
        XCTAssertEqual(edit, .replace(index: 1, old: "two", new: "TWO"))
        XCTAssertEqual(doc.lines[1], "TWO")
        XCTAssertTrue(doc.isDirty)
    }

    func testReplaceSameTextNotDirty() throws {
        var doc = try makeDocument("one\n")
        XCTAssertNil(doc.replaceLine(at: 0, with: "one"))
        XCTAssertFalse(doc.isDirty)
    }

    func testInsertAndDeleteLine() throws {
        var doc = try makeDocument("one\nthree\n")
        doc.insertLine("two", at: 1)
        XCTAssertEqual(doc.lines, ["one", "two", "three"])
        XCTAssertEqual(doc.text, "one\ntwo\nthree\n")

        doc.deleteLine(at: 2)
        XCTAssertEqual(doc.lines, ["one", "two"])
        XCTAssertEqual(doc.text, "one\ntwo\n")
    }

    func testLineEditInverse() {
        let replace = LineEdit.replace(index: 3, old: "a", new: "b")
        XCTAssertEqual(replace.inverse, .replace(index: 3, old: "b", new: "a"))

        let insert = LineEdit.insert(index: 1, text: "x")
        XCTAssertEqual(insert.inverse, .delete(index: 1, old: "x"))

        let delete = LineEdit.delete(index: 2, old: "y")
        XCTAssertEqual(delete.inverse, .insert(index: 2, text: "y"))
    }

    func testApplyAndRevert() throws {
        var doc = try makeDocument("one\ntwo\nthree\n")
        let edit = doc.replaceLine(at: 1, with: "TWO")!
        doc.revert(edit)
        XCTAssertEqual(doc.lines, ["one", "two", "three"])
        XCTAssertFalse(doc.isDirty)

        doc.apply(edit)
        XCTAssertEqual(doc.lines[1], "TWO")
        XCTAssertTrue(doc.isDirty)
    }

    func testRevertToBaseline() throws {
        var doc = try makeDocument("a\nb\n")
        doc.replaceLine(at: 0, with: "A")
        doc.insertLine("c", at: 2)
        XCTAssertTrue(doc.isDirty)

        doc.revertToBaseline()
        XCTAssertEqual(doc.lines, ["a", "b"])
        XCTAssertFalse(doc.isDirty)
    }

    func testSetTextFromWholeFile() throws {
        var doc = try makeDocument("a\nb\n")
        doc.setText("x\ny\nz")
        XCTAssertEqual(doc.lines, ["x", "y", "z"])
        XCTAssertFalse(doc.hasTrailingNewline)
        XCTAssertTrue(doc.isDirty)
    }

    func testMarkSavedResetsBaseline() throws {
        var doc = try makeDocument("a\nb\n")
        doc.replaceLine(at: 0, with: "A")
        let saved = try WorktreeFileCodec.write(doc.file, lines: doc.lines)
        doc.markSaved(saved)

        XCTAssertFalse(doc.isDirty)
        XCTAssertEqual(doc.lines, ["A", "b"])
        // 保存后再改同一行，撤销基线应该是 "A"
        doc.replaceLine(at: 0, with: "AA")
        doc.revertToBaseline()
        XCTAssertEqual(doc.lines[0], "A")
    }

    func testCRLFInputNormalizedToLF() throws {
        let target = dir.appendingPathComponent("crlf.txt")
        try Data("a\r\nb\r\n".utf8).write(to: target)
        var doc = EditableDocument(file: try WorktreeFileCodec.read(at: target))

        XCTAssertEqual(doc.lines, ["a", "b"])
        XCTAssertEqual(doc.text, "a\nb\n")
        doc.replaceLine(at: 0, with: "A")
        XCTAssertEqual(doc.text, "A\nb\n", "缓冲区内部只用 LF")
    }

    func testDeleteOnlyLineLeavesEmptyFile() throws {
        var doc = try makeDocument("only\n")
        doc.deleteLine(at: 0)
        XCTAssertTrue(doc.lines.isEmpty)
        XCTAssertEqual(doc.text, "")
    }
}
