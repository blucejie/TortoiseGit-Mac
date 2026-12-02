import XCTest
@testable import TGitKit

/// 逐块采用（TortoiseGitMerge 的 Use text block from 'theirs'）的行号换算测试。
///
/// 这里最容易错的是「差异行号 1-based → 缓冲区下标 0-based」以及
/// 纯删除块没有右侧行号时的插入位置，所以每种块形态都单独测一遍。
final class DiffBlockApplierTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tgit-block-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
        try super.tearDownWithError()
    }

    /// 造一个「工作树内容为 newText」的缓冲区，并解析出对应的双栏模型
    private func makeFixture(old: [String], new: [String],
                             diffBody: String) throws -> (FileSideBySide, EditableDocument) {
        let url = dir.appendingPathComponent("f.txt")
        let text = new.isEmpty ? "" : new.joined(separator: "\n") + "\n"
        try text.write(to: url, atomically: true, encoding: .utf8)

        let diff = UnifiedDiffParser.parse("""
        diff --git a/f.txt b/f.txt
        --- a/f.txt
        +++ b/f.txt
        \(diffBody)
        """)
        let file = SideBySideDiff.build(from: diff).files[0]
        let document = try WorktreeFileCodec.read(at: url)
        return (file, EditableDocument(file: document))
    }

    /// 改动块：左栏 a、右栏 b；采用左栏后工作树应变成 a
    func testTakeLeftReplacesChangedBlock() throws {
        var (file, doc) = try makeFixture(old: ["a"], new: ["b"], diffBody: """
        @@ -1 +1 @@
        -a
        +b
        """)
        XCTAssertEqual(doc.lines, ["b"])

        XCTAssertTrue(DiffBlockApplier.apply(group: 0, mode: .left, file: file, to: &doc))
        XCTAssertEqual(doc.lines, ["a"])
    }

    /// 两边都要（旧在前）
    func testBothLeftFirstKeepsOldThenNew() throws {
        var (file, doc) = try makeFixture(old: ["a"], new: ["b"], diffBody: """
        @@ -1 +1 @@
        -a
        +b
        """)
        XCTAssertTrue(DiffBlockApplier.apply(group: 0, mode: .bothLeftFirst, file: file, to: &doc))
        XCTAssertEqual(doc.lines, ["a", "b"])
    }

    /// 两边都要（新在前）
    func testBothRightFirstKeepsNewThenOld() throws {
        var (file, doc) = try makeFixture(old: ["a"], new: ["b"], diffBody: """
        @@ -1 +1 @@
        -a
        +b
        """)
        XCTAssertTrue(DiffBlockApplier.apply(group: 0, mode: .bothRightFirst, file: file, to: &doc))
        XCTAssertEqual(doc.lines, ["b", "a"])
    }

    /// 多行块：2 删 1 增，采用左栏后两行旧内容都回来
    func testTakeLeftOnMultiLineBlock() throws {
        var (file, doc) = try makeFixture(old: ["x", "y"], new: ["z"], diffBody: """
        @@ -1,2 +1 @@
        -x
        -y
        +z
        """)
        XCTAssertEqual(doc.lines, ["z"])
        XCTAssertTrue(DiffBlockApplier.apply(group: 0, mode: .left, file: file, to: &doc))
        XCTAssertEqual(doc.lines, ["x", "y"])
    }

    /// 纯删除块（新文件里没有这几行）：要插回原位置，而不是追加到末尾
    func testTakeLeftOnPureDeletionInsertsAtOriginalPosition() throws {
        var (file, doc) = try makeFixture(old: ["keep", "gone1", "gone2", "tail"],
                                          new: ["keep", "tail"],
                                          diffBody: """
        @@ -1,4 +1,2 @@
         keep
        -gone1
        -gone2
         tail
        """)
        XCTAssertEqual(doc.lines, ["keep", "tail"])

        // 该块是第二个 group（第一个 group 不存在，块号从 0 开始，这里只有这一个块）
        let group = file.rows.compactMap(\.changeGroup).first!
        XCTAssertTrue(DiffBlockApplier.apply(group: group, mode: .left, file: file, to: &doc))
        XCTAssertEqual(doc.lines, ["keep", "gone1", "gone2", "tail"])
    }

    /// 纯新增块：采用左栏（旧版本没有这段）= 删掉这几行
    func testTakeLeftOnPureAdditionRemovesLines() throws {
        var (file, doc) = try makeFixture(old: [],
                                          new: ["new1", "new2"],
                                          diffBody: """
        @@ -0,0 +1,2 @@
        +new1
        +new2
        """)
        XCTAssertEqual(doc.lines, ["new1", "new2"])
        XCTAssertTrue(DiffBlockApplier.apply(group: 0, mode: .left, file: file, to: &doc))
        XCTAssertEqual(doc.lines, [])
    }

    /// 内容已经一致时返回 false，不产生撤销项
    func testNoChangeReturnsFalse() throws {
        var (file, doc) = try makeFixture(old: ["a"], new: ["b"], diffBody: """
        @@ -1 +1 @@
        -a
        +b
        """)
        XCTAssertTrue(DiffBlockApplier.apply(group: 0, mode: .left, file: file, to: &doc))
        XCTAssertFalse(DiffBlockApplier.apply(group: 0, mode: .left, file: file, to: &doc))
    }

    /// 行号越界也不能崩、更不能悄悄往末尾追加（`\ No newline` 等边界会让行号多一行）
    func testOutOfRangeRangeIsRejected() throws {
        var (_, doc) = try makeFixture(old: ["a"], new: ["one", "two"], diffBody: """
        @@ -1 +1,2 @@
        -a
        +one
        +two
        """)
        XCTAssertFalse(doc.replace(lines: 5..<9, with: ["x"]))
        XCTAssertEqual(doc.lines, ["one", "two"])
        XCTAssertFalse(doc.replace(lines: 0..<0, with: []))
    }
}
