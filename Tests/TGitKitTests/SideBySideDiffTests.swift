import XCTest
@testable import TGitKit

/// side-by-side 配对（hunk 内删除/新增行配对成双栏行）的回归测试。
final class SideBySideDiffTests: XCTestCase {

    private func makeDiff(_ body: String) -> UnifiedDiff {
        UnifiedDiffParser.parse("""
        diff --git a/a.txt b/a.txt
        --- a/a.txt
        +++ b/a.txt
        @@ -1,5 +1,5 @@ func foo()
        \(body)
        """)
    }

    /// `-a -b +c` → 两行：row0 左 a / 右 c，row1 左 b / 右空
    func testPairedChangedRows() {
        let diff = makeDiff("""
        -a
        -b
        +c
         ctx
        """)
        let rows = SideBySideDiff.build(from: diff).files[0].rows

        // hunk 头 + 2 变更行 + 1 上下文行
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(rows[0].kind, .hunkHeader)
        XCTAssertEqual(rows[1].kind, .changed)
        XCTAssertEqual(rows[1].left?.line.text, "a")
        XCTAssertEqual(rows[1].right?.line.text, "c")
        XCTAssertEqual(rows[2].left?.line.text, "b")
        XCTAssertNil(rows[2].right)
        XCTAssertEqual(rows[3].kind, .context)
        XCTAssertEqual(rows[3].left?.line.text, "ctx")
        XCTAssertEqual(rows[3].left?.line.oldLine, 3)
        XCTAssertEqual(rows[3].right?.line.newLine, 2)
    }

    /// 上下文行左右两侧文本与行号完全一致（同一 cell 语义）
    func testContextRowSharesSameTextAndNumbers() {
        let diff = makeDiff("""
        ctx1
        -old
        +new
        ctx2
        """)
        let rows = SideBySideDiff.build(from: diff).files[0].rows
        let first = rows[1]
        XCTAssertEqual(first.left?.line.text, "ctx1")
        XCTAssertEqual(first.right?.line.text, "ctx1")
        XCTAssertEqual(first.left?.line.oldLine, 1)
        XCTAssertEqual(first.right?.line.newLine, 1)
    }

    /// 新增多于删除 → 缺失侧为 nil
    func testAdditionsExceedDeletions() {
        let diff = makeDiff("""
        -a
        +x
        +y
        +z
        """)
        let rows = SideBySideDiff.build(from: diff).files[0].rows
        XCTAssertEqual(rows.count, 4) // 头 + 3
        XCTAssertEqual(rows[1].left?.line.text, "a")
        XCTAssertEqual(rows[1].right?.line.text, "x")
        XCTAssertNil(rows[2].left)
        XCTAssertEqual(rows[2].right?.line.text, "y")
        XCTAssertNil(rows[3].left)
        XCTAssertEqual(rows[3].right?.line.text, "z")
    }

    /// 删除多于新增同理
    func testDeletionsExceedAdditions() {
        let diff = makeDiff("""
        -a
        -b
        -c
        +x
        """)
        let rows = SideBySideDiff.build(from: diff).files[0].rows
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(rows[1].left?.line.text, "a")
        XCTAssertEqual(rows[1].right?.line.text, "x")
        XCTAssertEqual(rows[2].left?.line.text, "b")
        XCTAssertNil(rows[2].right)
        XCTAssertEqual(rows[3].left?.line.text, "c")
        XCTAssertNil(rows[3].right)
    }

    /// `\ No newline` 挂到前一行的 noNewline 标志，不产生幽灵行
    func testNoNewlineMarkerAttachesToPreviousCell() {
        let diff = UnifiedDiffParser.parse("""
        diff --git a/a.txt b/a.txt
        --- a/a.txt
        +++ b/a.txt
        @@ -1 +1 @@
        -old
        \\ No newline at end of file
        +new
        """)
        let rows = SideBySideDiff.build(from: diff).files[0].rows
        XCTAssertEqual(rows.count, 2, "marker 不该产生独立行")
        XCTAssertEqual(rows[0].kind, .hunkHeader)
        XCTAssertEqual(rows[1].kind, .changed)
        XCTAssertTrue(rows[1].left?.noNewline ?? false)
        XCTAssertFalse(rows[1].right?.noNewline ?? true)
    }

    /// 新增侧末尾无换行：marker 挂到右栏
    func testNoNewlineMarkerOnAdditionSide() {
        let diff = UnifiedDiffParser.parse("""
        diff --git a/a.txt b/a.txt
        --- a/a.txt
        +++ b/a.txt
        @@ -1 +1 @@
        -old
        +new
        \\ No newline at end of file
        """)
        let rows = SideBySideDiff.build(from: diff).files[0].rows
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows[1].right?.noNewline ?? false)
        XCTAssertFalse(rows[1].left?.noNewline ?? true)
    }

    /// 多 hunk：hunkRanges 与连续变更块编号跨 hunk 递增
    func testMultipleHunksAndChangeGroups() {
        let diff = UnifiedDiffParser.parse("""
        diff --git a/a.txt b/a.txt
        --- a/a.txt
        +++ b/a.txt
        @@ -1 +1 @@
        -old1
        +new1
        @@ -10 +10 @@
        -old2
        +new2
        """)
        let file = SideBySideDiff.build(from: diff).files[0]
        XCTAssertEqual(file.hunkRanges.count, 2)
        XCTAssertEqual(file.hunkRanges[0], 0..<2)
        XCTAssertEqual(file.hunkRanges[1], 2..<4)
        XCTAssertEqual(file.changeGroupCount, 2)
        XCTAssertEqual(file.rows[1].changeGroup, 0)
        XCTAssertEqual(file.rows[3].changeGroup, 1)
        XCTAssertEqual(file.firstChangeGroup, 0)
    }

    /// 二进制文件 rows 为空
    func testBinaryFileHasNoRows() {
        let diff = UnifiedDiffParser.parse("""
        diff --git a/img.png b/img.png
        index 111..222 100644
        Binary files a/img.png and b/img.png differ
        """)
        let file = SideBySideDiff.build(from: diff).files[0]
        XCTAssertTrue(file.rows.isEmpty)
        XCTAssertTrue(file.hunkRanges.isEmpty)
    }

    /// 空输入
    func testEmptyDiff() {
        let built = SideBySideDiff.build(from: UnifiedDiff.empty)
        XCTAssertTrue(built.isEmpty)
    }

    /// 行内高亮：配对行会拿到词级 token
    func testInlineTokensComputedForPairedRows() {
        let diff = makeDiff("""
        -let a = 1
        +let a = 2
        """)
        let rows = SideBySideDiff.build(from: diff).files[0].rows
        let row = rows[1]
        XCTAssertEqual(row.left?.inlineTokens.last?.text, "1")
        XCTAssertEqual(row.left?.inlineTokens.last?.kind, .changed)
        XCTAssertEqual(row.right?.inlineTokens.last?.text, "2")
        XCTAssertEqual(row.right?.inlineTokens.last?.kind, .changed)
        // "let a = " 段是 same
        XCTAssertEqual(row.right?.inlineTokens.first?.kind, .same)
    }

    /// 稳定 row ID：同一输入重建两次，ID 一致（供 options 切换后滚动定位）
    func testRowIDsAreStable() {
        let diff = makeDiff("-a\n+b\n")
        let first = SideBySideDiff.build(from: diff).files[0].rows.map(\.id)
        let second = SideBySideDiff.build(from: diff).files[0].rows.map(\.id)
        XCTAssertEqual(first, second)
    }

    /// 超大文件截断：加提示行，行数不超过上限
    func testTruncationForHugeRows() {
        let lines = (0..<25_000).map { "+line \($0)" }.joined(separator: "\n")
        let diff = UnifiedDiffParser.parse("""
        diff --git a/big.txt b/big.txt
        new file mode 100644
        --- /dev/null
        +++ b/big.txt
        @@ -0,0 +1,25000 @@
        \(lines)
        """)
        let file = SideBySideDiff.build(from: diff).files[0]
        XCTAssertEqual(file.rows.count, SideBySideDiff.maxRows + 1)
        XCTAssertEqual(file.rows.last?.kind, .marker)
        XCTAssertEqual(file.rows.last?.header, "内容过长，仅显示前 \(SideBySideDiff.maxRows) 行")
    }

    // MARK: - 仅空白变化

    /// 缩进从 Tab 换成空格：内容去掉空白后相同 → 标为 whitespaceOnly
    func testTabToSpacesIsWhitespaceOnly() {
        let diff = makeDiff("""
        -\tif x {
        +    if x {
        """)
        let rows = SideBySideDiff.build(from: diff).files[0].rows
        XCTAssertTrue(rows[1].whitespaceOnly)
    }

    /// 行尾多加空格：同样只有空白差异
    func testTrailingSpacesAreWhitespaceOnly() {
        let diff = makeDiff("""
        -plain
        +plain   
        """)
        let rows = SideBySideDiff.build(from: diff).files[0].rows
        XCTAssertTrue(rows[1].whitespaceOnly)
    }

    /// 真的改了字：不能标成空白变化
    func testRealChangeIsNotWhitespaceOnly() {
        let diff = makeDiff("""
        -    if x {
        +    if y {
        """)
        let rows = SideBySideDiff.build(from: diff).files[0].rows
        XCTAssertFalse(rows[1].whitespaceOnly)
    }

    /// 纯增/纯删行（另一侧为空）不算空白变化，否则每个新增行都会挂个白圈
    func testSingleSidedRowIsNotWhitespaceOnly() {
        let diff = makeDiff("""
        +brand new
        """)
        let rows = SideBySideDiff.build(from: diff).files[0].rows
        XCTAssertFalse(rows[1].whitespaceOnly)
    }

    /// 完全相同的两行（理论上不会出现在变更块里）也不算
    func testIdenticalLinesAreNotWhitespaceOnly() {
        XCTAssertFalse(FileSideBySide.isWhitespaceOnlyChange(
            DiffLine(kind: .deletion, text: "same", oldLine: 1, newLine: nil),
            DiffLine(kind: .addition, text: "same", oldLine: nil, newLine: 1)))
    }
}
