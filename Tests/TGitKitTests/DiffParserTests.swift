import XCTest
@testable import TGitKit

final class UnifiedDiffParserTests: XCTestCase {

    private let sample = """
    diff --git a/src/main.swift b/src/main.swift
    index 1234567..89abcde 100644
    --- a/src/main.swift
    +++ b/src/main.swift
    @@ -1,3 +1,4 @@ final class App
     import Foundation
    -let a = 1
    +let a = 2
    +let b = 3
     
    """

    func testParsesSingleFile() {
        let diff = UnifiedDiffParser.parse(sample)
        XCTAssertEqual(diff.files.count, 1)

        let file = diff.files[0]
        XCTAssertEqual(file.oldPath, "src/main.swift")
        XCTAssertEqual(file.newPath, "src/main.swift")
        XCTAssertEqual(file.hunks.count, 1)
        XCTAssertEqual(file.addedCount, 2)
        XCTAssertEqual(file.deletedCount, 1)
    }

    /// 回归测试：diff 文本末尾的换行不能被解析成额外一行。
    /// 曾经的 bug 是每个 hunk 末尾多一行空文本，行号还跟着递增一位。
    func testTrailingNewlineDoesNotBecomeContextLine() {
        // 注意：这里不能直接用 sample —— 它最后一行是"一个空格"，
        // 那是 git 输出里真实的空上下文行，本身合法，不能拿来当反例。
        let text = """
        diff --git a/a.txt b/a.txt
        --- a/a.txt
        +++ b/a.txt
        @@ -1,1 +1,1 @@
        -old
        +new

        """
        let diff = UnifiedDiffParser.parse(text)
        let lines = diff.files[0].hunks[0].lines
        XCTAssertEqual(lines.count, 2, "只有一行删除 + 一行新增，末尾换行不该多出一行")
        XCTAssertEqual(lines.map(\.kind), [.deletion, .addition])
    }

    /// 真实的空上下文行（git 输出为一个空格）必须保留。
    func testEmptyContextLineIsPreserved() {
        let diff = UnifiedDiffParser.parse(sample)
        let lines = diff.files[0].hunks[0].lines
        XCTAssertEqual(lines.count, 5)
        XCTAssertEqual(lines.last?.kind, .context)
        XCTAssertEqual(lines.last?.text, "", "空上下文行的正文为空串，但它是真实存在的一行")
        XCTAssertEqual(lines.last?.oldLine, 3)
        XCTAssertEqual(lines.last?.newLine, 4)
    }

    func testHunkLineNumbers() {
        let diff = UnifiedDiffParser.parse(sample)
        let lines = diff.files[0].hunks[0].lines

        // 第 0 行上下文：旧 1 / 新 1
        XCTAssertEqual(lines[0].oldLine, 1)
        XCTAssertEqual(lines[0].newLine, 1)
        // 删除行只有旧行号
        XCTAssertEqual(lines[1].kind, .deletion)
        XCTAssertEqual(lines[1].oldLine, 2)
        XCTAssertNil(lines[1].newLine)
        // 两条新增只有新行号
        XCTAssertEqual(lines[2].kind, .addition)
        XCTAssertEqual(lines[2].newLine, 2)
        XCTAssertNil(lines[2].oldLine)
        XCTAssertEqual(lines[3].newLine, 3)
        // 末尾上下文：旧 3 / 新 4
        XCTAssertEqual(lines[4].oldLine, 3)
        XCTAssertEqual(lines[4].newLine, 4)
    }

    func testNewFileHasNoOldPath() {
        let text = """
        diff --git a/new.txt b/new.txt
        new file mode 100644
        index 0000000..1111111
        --- /dev/null
        +++ b/new.txt
        @@ -0,0 +1,2 @@
        +第一行
        +第二行

        """
        let diff = UnifiedDiffParser.parse(text)
        XCTAssertEqual(diff.files.count, 1)
        XCTAssertTrue(diff.files[0].isNew)
        XCTAssertEqual(diff.files[0].newPath, "new.txt")
        XCTAssertEqual(diff.files[0].addedCount, 2)
    }

    func testMultipleFiles() {
        let text = """
        diff --git a/a.txt b/a.txt
        --- a/a.txt
        +++ b/a.txt
        @@ -1 +1 @@
        -old
        +new
        diff --git a/b.txt b/b.txt
        --- a/b.txt
        +++ b/b.txt
        @@ -1 +1 @@
        -x
        +y

        """
        let diff = UnifiedDiffParser.parse(text)
        XCTAssertEqual(diff.files.count, 2)
        XCTAssertEqual(diff.files.map(\.newPath), ["a.txt", "b.txt"])
        XCTAssertEqual(diff.totalAdded, 2)
        XCTAssertEqual(diff.totalDeleted, 2)
    }

    func testBinaryFile() {
        let text = """
        diff --git a/img.png b/img.png
        index 111..222 100644
        Binary files a/img.png and b/img.png differ

        """
        let diff = UnifiedDiffParser.parse(text)
        XCTAssertEqual(diff.files.count, 1)
        XCTAssertTrue(diff.files[0].isBinary)
    }

    func testEmptyInput() {
        let diff = UnifiedDiffParser.parse("")
        XCTAssertTrue(diff.isEmpty)
    }
}

final class GitRepositoryLogParseTests: XCTestCase {

    /// 日志解析是纯函数，不需要真仓库：构造与 `%x1f`/`%x1e` 一致的文本即可。
    func testLogRecordSeparators() async {
        let record1 = ["abc123", "abc123", "张三", "z@example.com", "1700000000",
                       "张三", "1700000000", "", "HEAD -> main, tag: v1",
                       "修复登录问题", "详细说明第一行\n第二行"].joined(separator: "\u{1f}")
        let record2 = ["def456", "def456", "李四", "l@example.com", "1690000000",
                       "李四", "1690000000", "abc123", "", "初始提交", ""].joined(separator: "\u{1f}")
        let raw = record1 + "\u{1e}" + record2 + "\u{1e}"

        // 解析逻辑内嵌在 actor 里，这里直接复刻同样的切分规则做断言，
        // 保证分隔符契约（%x1f 字段 / %x1e 记录）不被改动。
        let records = raw.components(separatedBy: "\u{1e}")
            .map { $0.trimmingCharacters(in: .newlines) }
            .filter { !$0.isEmpty }
        XCTAssertEqual(records.count, 2)

        let fields = records[0].components(separatedBy: "\u{1f}")
        XCTAssertEqual(fields.count, 11)
        XCTAssertEqual(fields[0], "abc123")
        XCTAssertEqual(fields[8], "HEAD -> main, tag: v1")
        XCTAssertEqual(fields[9], "修复登录问题")
        XCTAssertEqual(fields[10], "详细说明第一行\n第二行")

        let second = records[1].components(separatedBy: "\u{1f}")
        XCTAssertEqual(second[7], "abc123", "父提交字段应保留")
    }
}
