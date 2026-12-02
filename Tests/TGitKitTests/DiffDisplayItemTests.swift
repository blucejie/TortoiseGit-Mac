import XCTest
@testable import TGitKit

/// 折叠未改动段的显示层测试（对应 TortoiseGitMerge 的 Ctrl+L）。
final class DiffDisplayItemTests: XCTestCase {

    /// 生成 n 行上下文
    private func context(_ count: Int, from start: Int = 1) -> String {
        (start..<(start + count)).map { "ctx \($0)" }.joined(separator: "\n")
    }

    private func file(contextBefore: Int, contextAfter: Int) -> FileSideBySide {
        let diff = UnifiedDiffParser.parse("""
        diff --git a/a.txt b/a.txt
        --- a/a.txt
        +++ b/a.txt
        @@ -1,\(contextBefore + contextAfter + 1) +1,\(contextBefore + contextAfter + 1) @@
        \(context(contextBefore))
        -old
        +new
        \(context(contextAfter, from: contextBefore + 1))
        """)
        return SideBySideDiff.build(from: diff).files[0]
    }

    /// 关闭折叠时行数不变，全部是普通行
    func testCollapseOffKeepsEveryRow() {
        let file = file(contextBefore: 20, contextAfter: 20)
        let items = DiffDisplayItem.makeDisplayRows(file: file, collapsed: false, expanded: [])
        XCTAssertEqual(items.count, file.rows.count)
        XCTAssertFalse(items.contains { if case .collapsed = $0 { return true } else { return false } })
    }

    /// 长段未改动会被折叠，且只折中间部分（两头各留 3 行上下文）
    func testLongContextRunIsCollapsed() {
        let file = file(contextBefore: 30, contextAfter: 0)
        let items = DiffDisplayItem.makeDisplayRows(file: file, collapsed: true, expanded: [])

        let collapsed = items.compactMap { item -> DiffDisplayItem.CollapsedRun? in
            if case .collapsed(let run) = item { return run } else { return nil }
        }
        XCTAssertEqual(collapsed.count, 1)
        // 这段紧贴文件开头：头部不留上下文，尾部留 3 行 → 折 27 行
        XCTAssertEqual(collapsed.first?.count, 27)
    }

    /// 展开后该段的行要全部回到列表里，总行数与未折叠时一致
    func testExpandedRunRestoresAllRows() {
        let file = file(contextBefore: 30, contextAfter: 0)
        let collapsedItems = DiffDisplayItem.makeDisplayRows(file: file, collapsed: true, expanded: [])
        guard case .collapsed(let run) = collapsedItems.first(where: {
            if case .collapsed = $0 { return true } else { return false }
        }) else {
            return XCTFail("应当有折叠段")
        }

        let expandedItems = DiffDisplayItem.makeDisplayRows(file: file,
                                                            collapsed: true,
                                                            expanded: [run.id])
        XCTAssertEqual(expandedItems.count, file.rows.count)
    }

    /// 短段（少于阈值）不折叠：折完只剩一行提示反而更难读
    func testShortContextRunStaysVisible() {
        let file = file(contextBefore: 4, contextAfter: 2)
        let items = DiffDisplayItem.makeDisplayRows(file: file, collapsed: true, expanded: [])
        XCTAssertEqual(items.count, file.rows.count)
    }

    /// 紧贴文件开头的长段：头部不需要保留上下文，只留尾部的 3 行
    func testRunAtFileStartKeepsNoLeadingContext() {
        let diff = UnifiedDiffParser.parse("""
        diff --git a/a.txt b/a.txt
        --- a/a.txt
        +++ b/a.txt
        @@ -1,21 +1,21 @@
        \(context(20))
        -old
        +new
        """)
        let file = SideBySideDiff.build(from: diff).files[0]
        let items = DiffDisplayItem.makeDisplayRows(file: file, collapsed: true, expanded: [])

        let run = items.compactMap { item -> DiffDisplayItem.CollapsedRun? in
            if case .collapsed(let run) = item { return run } else { return nil }
        }.first
        XCTAssertEqual(run?.count, 17)   // 20 - 3
    }

    /// 折叠提示行的 id 必须稳定（同一份 diff 重建后仍然一致，展开状态才不会丢）
    func testCollapsedRunIDIsStable() {
        let file = file(contextBefore: 20, contextAfter: 0)
        let first = DiffDisplayItem.makeDisplayRows(file: file, collapsed: true, expanded: [])
        let second = DiffDisplayItem.makeDisplayRows(file: file, collapsed: true, expanded: [])
        XCTAssertEqual(first.map(\.id), second.map(\.id))
    }
}
