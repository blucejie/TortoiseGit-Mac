import XCTest
@testable import TGitKit
import TGitCore

/// 推送参数拼装的回归测试。
///
/// 背景：同步窗口以前只跑裸 `git push`，遇到没有上游的新分支会直接
/// `fatal: The current branch main has no upstream branch.`（退出码 128）。
/// 这里既钉住参数拼装，也用真实 git 复现一次那个失败并验证修好的路径。
final class PushOptionsTests: XCTestCase {

    // MARK: - 参数拼装

    func testPlainPushCarriesOnlyProgress() {
        XCTAssertEqual(PushOptions().arguments, ["push", "--progress"])
    }

    func testRemoteBranchAndUpstream() {
        let options = PushOptions(remote: "origin", sourceBranch: "main", setUpstream: true)
        XCTAssertEqual(options.arguments,
                       ["push", "--progress", "--set-upstream", "origin", "main"])
    }

    /// 远端分支与本地同名时不写 `main:main`，命令更短。
    func testSameTargetCollapsesToBareRefspec() {
        let options = PushOptions(remote: "origin", sourceBranch: "main", targetBranch: "main")
        XCTAssertEqual(options.refspec, "main")
    }

    func testDifferentTargetProducesRefspec() {
        let options = PushOptions(remote: "origin", sourceBranch: "main", targetBranch: "release")
        XCTAssertEqual(options.refspec, "main:release")
        XCTAssertEqual(options.arguments,
                       ["push", "--progress", "origin", "main:release"])
    }

    func testBlankTargetFallsBackToSource() {
        let options = PushOptions(sourceBranch: "main", targetBranch: "   ")
        XCTAssertEqual(options.refspec, "main")
    }

    func testForceAndTagOptionsOrder() {
        let options = PushOptions(remote: "upstream", sourceBranch: "dev",
                                  setUpstream: true, forceWithLease: true, tags: .all)
        XCTAssertEqual(options.arguments,
                       ["push", "--progress", "--force-with-lease", "--set-upstream",
                        "--tags", "upstream", "dev"])
    }

    func testFollowTagsUsesFollowFlag() {
        let options = PushOptions(sourceBranch: "main", tags: .follow)
        XCTAssertTrue(options.arguments.contains("--follow-tags"))
    }

    func testEmptyRemoteIsNotPassedThrough() {
        let options = PushOptions(remote: "   ", sourceBranch: "main", dryRun: true)
        XCTAssertEqual(options.arguments, ["push", "--progress", "--dry-run", "main"])
    }

    func testDisplayCommandHidesProgress() {
        let options = PushOptions(remote: "origin", sourceBranch: "main", setUpstream: true)
        XCTAssertEqual(options.displayCommand, "git push --set-upstream origin main")
    }

    // MARK: - 真实 git

    private func makeRepoWithRemote() async throws -> (root: URL, remote: URL, repository: GitRepository, executor: GitExecutor) {
        guard let executor = GitExecutor() else { throw XCTSkip("本机找不到 git，跳过集成测试") }
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("tgit-push-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("work", isDirectory: true)
        let remote = base.appendingPathComponent("remote.git", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let bare = try await executor.run(["init", "-q", "--bare", remote.path])
        XCTAssertEqual(bare.exitCode, 0)
        let initWork = try await executor.run(["init", "-q", "-b", "main", root.path])
        XCTAssertEqual(initWork.exitCode, 0)
        _ = try await executor.run(["config", "user.name", "测试用户"], in: root)
        _ = try await executor.run(["config", "user.email", "test@example.com"], in: root)
        _ = try await executor.run(["config", "commit.gpgsign", "false"], in: root)
        try "hello\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        _ = try await executor.run(["add", "-A"], in: root)
        _ = try await executor.run(["commit", "-q", "-m", "初始"], in: root)
        _ = try await executor.run(["remote", "add", "origin", remote.path], in: root)

        let repository = GitRepository(root: root, executor: executor)
        return (root, remote, repository, executor)
    }

    /// 复现用户遇到的报错：没有上游 + 裸 push = 退出码 128。
    func testPlainPushFailsWithoutUpstream() async throws {
        let context = try await makeRepoWithRemote()
        defer { try? FileManager.default.removeItem(at: context.root.deletingLastPathComponent()) }

        let before = await context.repository.trackingRemote(of: "main")
        XCTAssertNil(before)

        let result = try await context.repository.push()
        XCTAssertNotEqual(result.exitCode, 0, "裸 push 在没有上游时应当失败")
        XCTAssertTrue(result.stderr.contains("upstream"),
                      "git 的报错应当提到 upstream，实际：\(result.stderr)")

        let after = await context.repository.trackingRemote(of: "main")
        XCTAssertNil(after, "失败的 push 不应留下上游配置")
    }

    /// 修好的路径：显式远程 + 分支 + --set-upstream，一次推上去并绑好跟踪关系。
    func testPushWithUpstreamBindsTrackingBranch() async throws {
        let context = try await makeRepoWithRemote()
        defer { try? FileManager.default.removeItem(at: context.root.deletingLastPathComponent()) }

        let options = PushOptions(remote: "origin", sourceBranch: "main",
                                  targetBranch: "main", setUpstream: true)
        let result = try await context.repository.push(options: options)
        XCTAssertEqual(result.exitCode, 0, "推送失败：\(result.stderr)")

        let tracked = await context.repository.trackingRemote(of: "main")
        XCTAssertEqual(tracked, "origin")

        // 上游绑好之后，第二次裸 push 应当变成功，且是 up-to-date
        let second = try await context.repository.push()
        XCTAssertEqual(second.exitCode, 0, "绑上游后裸 push 仍失败：\(second.stderr)")
    }

    /// 远端分支换名：本地 main 推到远端的 release。
    func testPushToDifferentRemoteBranchName() async throws {
        let context = try await makeRepoWithRemote()
        defer { try? FileManager.default.removeItem(at: context.root.deletingLastPathComponent()) }

        let options = PushOptions(remote: "origin", sourceBranch: "main",
                                  targetBranch: "release", setUpstream: true)
        let pushed = try await context.repository.push(options: options)
        XCTAssertEqual(pushed.exitCode, 0)

        let branches = try await context.executor.run(["branch", "--list"], in: context.remote)
        XCTAssertTrue(branches.stdoutText.contains("release"),
                      "远端应当有 release 分支，实际：\(branches.stdoutText)")

        let tracked = await context.repository.trackingRemote(of: "main")
        XCTAssertEqual(tracked, "origin")
    }
}
