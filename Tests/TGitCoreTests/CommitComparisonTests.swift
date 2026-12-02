import XCTest
@testable import TGitCore

/// 两提交对比的选择决策（LogSession.toggleComparison 的核心状态机）。
///
/// 背景：⌘ 点击提交行的交互曾有两个静默失效场景——
/// 1. 主选为 nil（窗口刚打开自动选中未完成）时点第一个提交什么都不发生；
/// 2. 点主选时被 guard 静默吞掉。
/// plan() 把这两个场景显式化为 .becomePrimary 和 .alreadyPrimary。
final class CommitComparisonTests: XCTestCase {

    // 非对比模式（comparisonHash == nil）

    func testNoSelectionBecomesPrimary() {
        // 窗口刚打开，还没有主选：第一击应建立主选而不是静默返回
        XCTAssertEqual(CommitComparison.plan(comparisonHash: nil,
                                             selectedHash: nil,
                                             target: "abc"),
                       .becomePrimary)
    }

    func testTargetIsPrimaryAlready() {
        // ⌘ 点主选：应给出引导提示而非静默吞掉
        XCTAssertEqual(CommitComparison.plan(comparisonHash: nil,
                                             selectedHash: "abc",
                                             target: "abc"),
                       .alreadyPrimary)
    }

    func testWithPrimaryBecomesSecondary() {
        // 已有主选，点另一个提交：进入/切换对比
        XCTAssertEqual(CommitComparison.plan(comparisonHash: nil,
                                             selectedHash: "abc",
                                             target: "def"),
                       .becomeSecondary)
    }

    // 对比模式中（comparisonHash != nil）

    func testTargetIsComparisonExits() {
        // 重复点副选：退出对比
        XCTAssertEqual(CommitComparison.plan(comparisonHash: "def",
                                             selectedHash: "abc",
                                             target: "def"),
                       .exit)
    }

    func testComparingClickPrimaryStillAlreadyPrimary() {
        // 对比中点主选：仍是引导提示
        XCTAssertEqual(CommitComparison.plan(comparisonHash: "def",
                                             selectedHash: "abc",
                                             target: "abc"),
                       .alreadyPrimary)
    }

    func testComparingClickThirdSwitchesSecondary() {
        // 对比中点第三个提交：更换副选
        XCTAssertEqual(CommitComparison.plan(comparisonHash: "def",
                                             selectedHash: "abc",
                                             target: "ghi"),
                       .becomeSecondary)
    }

    func testComparisonSetButNoPrimaryBecomesPrimary() {
        // 竞态残留：副选已设但主选为 nil（旧行为会静默失效）
        XCTAssertEqual(CommitComparison.plan(comparisonHash: "def",
                                             selectedHash: nil,
                                             target: "abc"),
                       .becomePrimary)
    }
}
