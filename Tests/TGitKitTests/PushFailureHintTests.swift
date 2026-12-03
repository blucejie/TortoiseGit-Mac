import XCTest
@testable import TGitKit
import TGitCore

/// 推送失败提示的测试。
///
/// 这些文案被真实踩坑纠正过两次，所以拿报错原文盯住：
/// 1. `Permission to … denied to …` 不含 `permission denied`，判漏就会一声不响；
/// 2. 无共同祖先时 git 报「tip of your current branch is behind」，照字面建议 pull 是错的。
final class PushFailureHintTests: XCTestCase {

    /// 本机实测的报文：本地 43 个提交、远端只有一条孤立 Initial commit。
    private let behindStyleStderr = """
    To https://github.com/blucejie/TortoiseGit-Mac.git
     ! [rejected]        main -> main (non-fast-forward)
    error: failed to push some refs to 'https://github.com/blucejie/TortoiseGit-Mac.git'
    hint: Updates were rejected because the tip of your current branch is behind
    hint: its remote counterpart. Integrate the remote changes (e.g.
    hint: 'git pull ...') before pushing again.
    hint: See the 'Note about fast-forwards' in 'git push --help' for details.
    """

    private func unrelated() -> PushPreflight {
        PushPreflight(remote: "origin", branch: "main", remoteExists: true,
                      sharesHistory: false, ahead: 43, behind: 1)
    }

    private func merelyBehind() -> PushPreflight {
        PushPreflight(remote: "origin", branch: "main", remoteExists: true,
                      sharesHistory: true, ahead: 2, behind: 1)
    }

    func testUnrelatedHistoryGetsMergeAdviceNotPull() throws {
        let hint = try XCTUnwrap(PushFailureHint.hint(for: behindStyleStderr, preflight: unrelated()))
        XCTAssertTrue(hint.contains("没有共同祖先"), "实际：\(hint)")
        XCTAssertTrue(hint.contains("合并远端历史后推送"))
        XCTAssertFalse(hint.contains("先「拉取并合并」"),
                       "没有共同祖先时不能建议 pull —— --ff-only 必然失败")
    }

    func testMerelyBehindStillGetsPullAdvice() throws {
        let hint = try XCTUnwrap(PushFailureHint.hint(for: behindStyleStderr, preflight: merelyBehind()))
        XCTAssertTrue(hint.contains("拉取并合并"), "实际：\(hint)")
        XCTAssertFalse(hint.contains("没有共同祖先"))
    }

    func testWithoutPreflightFallsBackToPullAdvice() throws {
        let hint = try XCTUnwrap(PushFailureHint.hint(for: behindStyleStderr))
        XCTAssertTrue(hint.contains("拉取并合并"))
    }

    func testPermissionDeniedStderrMapsToTokenScope() throws {
        let stderr = """
        remote: Permission to blucejie/TortoiseGit-Mac.git denied to blucejie.
        fatal: unable to access 'https://github.com/blucejie/TortoiseGit-Mac.git/': The requested URL returned error: 403
        """
        let hint = try XCTUnwrap(PushFailureHint.hint(for: stderr))
        XCTAssertTrue(hint.contains("Contents"), "要指向 token 权限，实际：\(hint)")
        XCTAssertTrue(hint.contains("403"))
    }

    func testNoUpstreamHint() throws {
        let hint = try XCTUnwrap(PushFailureHint.hint(
            for: "fatal: The current branch main has no upstream branch."))
        XCTAssertTrue(hint.contains("设置上游"))
    }

    func testUnexpectedErrorHasNoHint() {
        XCTAssertNil(PushFailureHint.hint(for: "some unrelated noise"))
    }

    /// 无共同祖先但用户已经勾了强推：不该再劝去合并（那是他明确不选的路径）。
    func testUnrelatedHintKeepsForceAsFallback() throws {
        let hint = try XCTUnwrap(PushFailureHint.hint(for: behindStyleStderr, preflight: unrelated()))
        XCTAssertTrue(hint.contains("强制推送"), "要保留强推作为备选，实际：\(hint)")
    }
}
