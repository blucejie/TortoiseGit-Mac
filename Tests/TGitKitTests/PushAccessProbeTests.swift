import XCTest
@testable import TGitKit
import TGitCore

/// 写权限探测（`PushAccessProbe`）的测试。
///
/// 起点是一个真实踩过的坑：`git ls-remote` 通过、`git push` 报
/// `remote: Permission to owner/repo.git denied to user.` —— 细粒度 token 只有
/// `Contents: Read`。所以「测试连接」必须把读和写分开验，且这类报错不能被
/// 归到「非快进」去。
final class PushAccessProbeTests: XCTestCase {

    // MARK: - 报错归类（纯函数，用真实报文）

    func testClassifyGitHubPermissionDenied() {
        // GitHub 在写权限不足时的完整报文（本机实测）
        let stderr = """
        remote: Permission to blucejie/TortoiseGit-Mac.git denied to blucejie.
        fatal: unable to access 'https://github.com/blucejie/TortoiseGit-Mac.git/': The requested URL returned error: 403
        """
        let probe = PushAccessProbe.classify(exitCode: 128, stderr: stderr, stdout: "")
        XCTAssertTrue(probe.isDenied, "写权限被拒必须判成 denied")
        XCTAssertTrue(probe.detail.contains("Permission to"),
                      "详情要带上远端原话，实际：\(probe.detail)")
    }

    func testClassifyBareUnauthorized403() {
        let probe = PushAccessProbe.classify(
            exitCode: 128,
            stderr: "fatal: unable to access 'https://github.com/a/b.git/': The requested URL returned error: 403",
            stdout: "")
        XCTAssertTrue(probe.isDenied, "只有 403、没有 Permission 字样时也要判成 denied")
    }

    func testClassifyNonFastForwardIsNotPermissionFailure() {
        let stderr = """
        To https://github.com/a/b.git
         ! [rejected]        main -> main (non-fast-forward)
        error: failed to push some refs to 'https://github.com/a/b.git'
        """
        let probe = PushAccessProbe.classify(exitCode: 1, stderr: stderr, stdout: "")
        XCTAssertEqual(probe.verdict, .allowed,
                       "非快进说明认证已通过，不能被报成权限问题")
    }

    func testClassifyMissingUpstreamIsNotPermissionFailure() {
        let probe = PushAccessProbe.classify(
            exitCode: 128,
            stderr: "fatal: The current branch main has no upstream branch.",
            stdout: "")
        XCTAssertEqual(probe.verdict, .allowed)
    }

    func testClassifySuccess() {
        let probe = PushAccessProbe.classify(exitCode: 0, stderr: "", stdout: "Everything up-to-date\n")
        XCTAssertEqual(probe.verdict, .allowed)
    }

    func testClassifyAuthFailure() {
        let probe = PushAccessProbe.classify(
            exitCode: 128,
            stderr: "fatal: Authentication failed for 'https://github.com/a/b.git/'",
            stdout: "")
        XCTAssertTrue(probe.isDenied)
    }

    func testClassifyUnreachableRemoteIsUndetermined() {
        let probe = PushAccessProbe.classify(
            exitCode: 128,
            stderr: "fatal: '/tmp/nope.git' does not appear to be a git repository",
            stdout: "")
        XCTAssertEqual(probe.verdict, .undetermined,
                       "够不着远程不能当成「写权限通过」")
    }

    // MARK: - 真实 git：探测本身不能留下痕迹

    private struct Fixture {
        let base: URL
        let work: URL
        let remote: URL
        let repository: GitRepository
        let executor: GitExecutor
    }

    private func makeFixture() async throws -> Fixture {
        guard let executor = GitExecutor() else { throw XCTSkip("本机找不到 git，跳过集成测试") }
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("tgit-pushaccess-\(UUID().uuidString)", isDirectory: true)
        let remote = base.appendingPathComponent("remote.git", isDirectory: true)
        let work = base.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        _ = try await executor.run(["init", "-q", "--bare", remote.path])
        _ = try await executor.run(["init", "-q", "-b", "main", work.path])
        _ = try await executor.run(["config", "user.name", "测试用户"], in: work)
        _ = try await executor.run(["config", "user.email", "test@example.com"], in: work)
        _ = try await executor.run(["config", "commit.gpgsign", "false"], in: work)
        try "hello\n".write(to: work.appendingPathComponent("a.txt"),
                            atomically: true, encoding: .utf8)
        _ = try await executor.run(["add", "-A"], in: work)
        _ = try await executor.run(["commit", "-q", "-m", "初始"], in: work)
        _ = try await executor.run(["remote", "add", "origin", remote.path], in: work)

        let repository = GitRepository(root: work, executor: executor)
        return Fixture(base: base, work: work, remote: remote,
                       repository: repository, executor: executor)
    }

    func testProbeOnWritableRemoteDoesNotCreateBranch() async throws {
        let fx = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.base) }

        let probe = await fx.repository.probePushAccess(remote: "origin", branch: "main")
        XCTAssertEqual(probe.verdict, .allowed, "本地远程可写，应判 allowed：\(probe.detail)")

        // dry-run 不该把 main 建到远端
        let refs = try await fx.executor.run(["for-each-ref", "refs/heads", "--format=%(refname)"],
                                             in: fx.remote)
        XCTAssertEqual(refs.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines), "",
                       "探测不能真的推送，远端应当还没有分支，实际：\(refs.stdoutText)")
    }

    func testProbeLeavesExistingRemoteBranchUntouched() async throws {
        let fx = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.base) }

        _ = try await fx.executor.run(["push", "-q", "-u", "origin", "main"], in: fx.work)
        let before = try await fx.executor.run(["rev-parse", "refs/heads/main"], in: fx.remote)

        // 本地再走一个提交，探测时远端不应跟着动
        try "more\n".write(to: fx.work.appendingPathComponent("b.txt"),
                           atomically: true, encoding: .utf8)
        _ = try await fx.executor.run(["add", "-A"], in: fx.work)
        _ = try await fx.executor.run(["commit", "-q", "-m", "第二个"], in: fx.work)

        let probe = await fx.repository.probePushAccess(remote: "origin", branch: "main")
        XCTAssertEqual(probe.verdict, .allowed)

        let after = try await fx.executor.run(["rev-parse", "refs/heads/main"], in: fx.remote)
        XCTAssertEqual(after.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines),
                       before.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines),
                       "dry-run 探测必须不改动远端引用")
    }

    func testProbeWithoutBranchesIsUndetermined() async throws {
        guard let executor = GitExecutor() else { throw XCTSkip("本机找不到 git") }
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("tgit-pushaccess-empty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        _ = try await executor.run(["init", "-q", "-b", "main", base.path])

        let repository = GitRepository(root: base, executor: executor)
        // 空仓库没有提交、没有分支：探不出结论，不能假装通过
        let probe = await repository.probePushAccess(remote: "origin")
        XCTAssertEqual(probe.verdict, .undetermined)
    }
}
