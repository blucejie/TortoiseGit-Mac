import XCTest
@testable import TGitKit
import TGitCore

/// 推送前体检（`PushPreflight`）的集成测试。
///
/// 真实场景：GitHub 网页建仓时生成了一条 LICENSE 提交，本地仓库是另外 `git init` 的，
/// 两条历史没有共同祖先。此时上游绑得再对，普通推送也一定会被拒 —— 体检要能提前算出来。
final class PushPreflightTests: XCTestCase {

    private struct Fixture {
        let base: URL
        let work: URL
        let remote: URL
        let seed: URL
        let repository: GitRepository
        let executor: GitExecutor
    }

    private func makeFixture() async throws -> Fixture {
        guard let executor = GitExecutor() else { throw XCTSkip("本机找不到 git，跳过集成测试") }
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("tgit-preflight-\(UUID().uuidString)", isDirectory: true)
        let remote = base.appendingPathComponent("remote.git", isDirectory: true)
        let seed = base.appendingPathComponent("seed", isDirectory: true)
        let work = base.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        _ = try await executor.run(["init", "-q", "--bare", remote.path])
        for dir in [seed, work] {
            _ = try await executor.run(["init", "-q", "-b", "main", dir.path])
            _ = try await executor.run(["config", "user.name", "测试用户"], in: dir)
            _ = try await executor.run(["config", "user.email", "test@example.com"], in: dir)
            _ = try await executor.run(["config", "commit.gpgsign", "false"], in: dir)
        }

        // 远端那一条孤立历史：只有一个 LICENSE（模拟 GitHub 建仓产生的初始提交）
        try "Apache License\n".write(to: seed.appendingPathComponent("LICENSE"),
                                     atomically: true, encoding: .utf8)
        _ = try await executor.run(["add", "-A"], in: seed)
        _ = try await executor.run(["commit", "-q", "-m", "Initial commit"], in: seed)
        _ = try await executor.run(["remote", "add", "origin", remote.path], in: seed)
        _ = try await executor.run(["push", "-q", "-u", "origin", "main"], in: seed)

        // 本地另一条历史
        try "hello\n".write(to: work.appendingPathComponent("a.txt"),
                            atomically: true, encoding: .utf8)
        _ = try await executor.run(["add", "-A"], in: work)
        _ = try await executor.run(["commit", "-q", "-m", "初始"], in: work)
        _ = try await executor.run(["remote", "add", "origin", remote.path], in: work)
        _ = try await executor.run(["fetch", "-q", "origin"], in: work)

        let repository = GitRepository(root: work, executor: executor)
        return Fixture(base: base, work: work, remote: remote, seed: seed,
                       repository: repository, executor: executor)
    }

    func testPreflightFlagsUnrelatedHistories() async throws {
        let fx = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.base) }

        let preflight = await fx.repository.pushPreflight(remote: "origin", branch: "main")
        XCTAssertTrue(preflight.remoteExists)
        XCTAssertFalse(preflight.sharesHistory, "两条独立初始化的历史不应该有共同祖先")
        XCTAssertEqual(preflight.behind, 0, "无共同祖先时 ahead/behind 没有意义，保持 0")
        XCTAssertTrue(preflight.blocksNormalPush)
        XCTAssertEqual(preflight.remoteRef, "origin/main")
    }

    /// 体检说不通，就确实推不上去 —— 用真实 git 把这条因果关系钉住。
    func testNormalPushRejectedWhenHistoriesUnrelated() async throws {
        let fx = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.base) }

        let result = try await fx.repository.push(
            options: PushOptions(remote: "origin", sourceBranch: "main",
                                 targetBranch: "main", setUpstream: true))
        XCTAssertNotEqual(result.exitCode, 0, "无关历史的普通推送应当被拒绝")
        let stderr = result.stderr.lowercased()
        XCTAssertTrue(stderr.contains("non-fast-forward") || stderr.contains("fetch first")
                      || stderr.contains("rejected"),
                      "git 报错应当指向 non-fast-forward，实际：\(result.stderr)")
    }

    /// 面板上的「合并远端历史后推送」：远端 LICENSE 落到工作区，历史连上，普通推送即可成功。
    func testMergeUnrelatedHistoriesThenPushSucceeds() async throws {
        let fx = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.base) }

        let merge = try await fx.repository.mergeUnrelatedHistories("origin/main")
        XCTAssertEqual(merge.exitCode, 0, "合并失败：\(merge.stderr)")

        let license = fx.work.appendingPathComponent("LICENSE")
        XCTAssertTrue(FileManager.default.fileExists(atPath: license.path),
                      "远端那条提交里的 LICENSE 应当被合并到工作区")

        let after = await fx.repository.pushPreflight(remote: "origin", branch: "main")
        XCTAssertTrue(after.sharesHistory)
        XCTAssertEqual(after.behind, 0)
        XCTAssertFalse(after.blocksNormalPush)

        let pushed = try await fx.repository.push(
            options: PushOptions(remote: "origin", sourceBranch: "main",
                                 targetBranch: "main", setUpstream: true))
        XCTAssertEqual(pushed.exitCode, 0, "合并后推送应当成功：\(pushed.stderr)")
        let tracked = await fx.repository.trackingRemote(of: "main")
        XCTAssertEqual(tracked, "origin")
    }

    /// 落后检测：能正常推之后，别人又往远端推了一个提交。
    func testPreflightReportsBehind() async throws {
        let fx = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.base) }

        _ = try await fx.repository.mergeUnrelatedHistories("origin/main")
        let first = try await fx.repository.push(
            options: PushOptions(remote: "origin", sourceBranch: "main", setUpstream: true))
        XCTAssertEqual(first.exitCode, 0, "第一次推送失败：\(first.stderr)")

        // 另一个人（另开一份 clone）往远端加了一个提交
        let other = fx.base.appendingPathComponent("other", isDirectory: true)
        _ = try await fx.executor.run(["clone", "-q", fx.remote.path, other.path])
        _ = try await fx.executor.run(["config", "user.name", "另一个人"], in: other)
        _ = try await fx.executor.run(["config", "user.email", "other@example.com"], in: other)
        _ = try await fx.executor.run(["config", "commit.gpgsign", "false"], in: other)
        try "remote change\n".write(to: other.appendingPathComponent("b.txt"),
                                    atomically: true, encoding: .utf8)
        _ = try await fx.executor.run(["add", "-A"], in: other)
        _ = try await fx.executor.run(["commit", "-q", "-m", "远端新提交"], in: other)
        let otherPush = try await fx.executor.run(["push", "-q", "origin", "HEAD:main"], in: other)
        XCTAssertEqual(otherPush.exitCode, 0, "别人的推送失败：\(otherPush.stderr)")
        _ = try await fx.executor.run(["fetch", "-q", "origin"], in: fx.work)

        let preflight = await fx.repository.pushPreflight(remote: "origin", branch: "main")
        XCTAssertTrue(preflight.sharesHistory)
        XCTAssertEqual(preflight.behind, 1)
        XCTAssertTrue(preflight.blocksNormalPush)
    }

    /// 远端没有这个分支时不算阻塞，推送会新建它。
    func testPreflightTreatsMissingRemoteBranchAsNew() async throws {
        let fx = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.base) }

        let preflight = await fx.repository.pushPreflight(remote: "origin", branch: "feature-x")
        XCTAssertFalse(preflight.remoteExists)
        XCTAssertFalse(preflight.blocksNormalPush)
    }
}
