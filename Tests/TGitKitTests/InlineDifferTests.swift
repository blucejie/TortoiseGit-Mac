import XCTest
@testable import TGitKit

/// 词级行内 diff 的回归测试。
final class InlineDifferTests: XCTestCase {

    private func left(_ result: InlineDiffer.InlineDiff) -> [InlineToken] { result.left }
    private func right(_ result: InlineDiffer.InlineDiff) -> [InlineToken] { result.right }

    /// `let a = 1` vs `let a = 2` → same("let a = ") + changed("1"/"2")
    func testSingleCharChange() {
        let result = InlineDiffer.diff("let a = 1", "let a = 2")
        XCTAssertEqual(right(result), [InlineToken(text: "let a = ", kind: .same),
                                       InlineToken(text: "2", kind: .changed)])
        XCTAssertEqual(left(result), [InlineToken(text: "let a = ", kind: .same),
                                      InlineToken(text: "1", kind: .changed)])
    }

    /// 相邻同类 token 会被合并，减少渲染节点
    func testAdjacentTokensMerged() {
        let result = InlineDiffer.diff("foo bar", "foo baz")
        // bar→baz：词根不同，整段变更为一个 token
        XCTAssertEqual(right(result).count, 2)
        XCTAssertEqual(right(result)[0].kind, .same)
        XCTAssertEqual(right(result)[1].kind, .changed)
        XCTAssertEqual(right(result)[1].text, "baz")
    }

    func testIdenticalLinesAllSame() {
        let result = InlineDiffer.diff("same line", "same line")
        XCTAssertEqual(right(result), [InlineToken(text: "same line", kind: .same)])
    }

    func testEmptyInputs() {
        XCTAssertTrue(InlineDiffer.diff("", "").right.isEmpty)
        XCTAssertTrue(InlineDiffer.diff("abc", "").left.first?.kind == .changed)
        XCTAssertTrue(InlineDiffer.diff("", "abc").right.first?.kind == .changed)
    }

    /// 纯删除/纯新增行
    func testPureAddOrRemove() {
        let result = InlineDiffer.diff("old text", "")
        XCTAssertEqual(left(result), [InlineToken(text: "old text", kind: .changed)])
        XCTAssertTrue(right(result).isEmpty)
    }

    /// ignoreCase：仅大小写差异不再标深色
    func testIgnoreCaseSuppressesCaseOnlyDiff() {
        let strict = InlineDiffer.diff("Hello", "hello")
        XCTAssertEqual(strict.right.first?.kind, .changed)

        let relaxed = InlineDiffer.diff("Hello", "hello", options: .init(ignoreCase: true))
        XCTAssertEqual(relaxed.right, [InlineToken(text: "hello", kind: .same)])
    }

    /// ignoreWhitespace：空白 token 视为相同
    func testIgnoreWhitespaceCollapsesSpaceDiffs() {
        let relaxed = InlineDiffer.diff("a  b", "a b", options: .init(ignoreWhitespace: true))
        XCTAssertEqual(relaxed.right, [InlineToken(text: "a b", kind: .same)])
    }

    /// ignoreCRAtEOL：行尾 \r 不参与比较
    func testIgnoreCRAtEOL() {
        // 严格模式：左侧的 \r 是一个 changed token
        let strict = InlineDiffer.diff("abc\r", "abc")
        XCTAssertTrue(strict.left.contains { $0.text == "\r" && $0.kind == .changed })

        let relaxed = InlineDiffer.diff("abc\r", "abc", options: .init(ignoreCRAtEOL: true))
        XCTAssertEqual(relaxed.right, [InlineToken(text: "abc", kind: .same)])
        XCTAssertFalse(relaxed.left.contains { $0.kind == .changed })
    }

    /// 超长行降级为整行 .changed，不卡 O(n·m) 的 LCS
    func testLongLineDegrades() {
        let old = String(repeating: "word ", count: 2000)
        let new = String(repeating: "word ", count: 2000) + "x"
        let result = InlineDiffer.diff(old, new)
        XCTAssertEqual(right(result).count, 1)
        XCTAssertEqual(right(result).first?.kind, .changed)
        XCTAssertEqual(right(result).first?.text, new)
    }

    func testTokenize() {
        XCTAssertEqual(InlineDiffer.tokenize("let a_1 = 2;"), ["let", " ", "a_1", " ", "=", " ", "2", ";"])
    }
}
