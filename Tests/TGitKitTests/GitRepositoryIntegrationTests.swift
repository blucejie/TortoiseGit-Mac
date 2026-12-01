import XCTest
@testable import TGitKit
import TGitCore

/// 打真实 git 的集成测试。
///
/// 这些用例会在临时目录里 `git init` 一个仓库，跑完整流程（状态 → 暂存 → 提交 → 日志 → 差异 → 还原）。
/// 之所以不 mock：这套代码的价值就在于"和用户机器上的 git 行为一致"，
/// mock 掉的正是最需要验证的部分。
final class GitRepositoryIntegrationTests: XCTestCase {

    private var tempRoot: URL!
    private var repository: GitRepository!
    private var executor: GitExecutor!

    override func setUp() async throws {
        try await super.setUp()
        guard let executor = GitExecutor() else {
            throw XCTSkip("本机找不到 git，跳过集成测试")
        }
        self.executor = executor

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tgit-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        tempRoot = root

        // 用一个隔离的 HOME，避免读到开发机的全局 git 配置
        _ = try await executor.run(["init", "-q", "-b", "main", root.path])
        _ = try await executor.run(["config", "user.name", "测试用户"], in: root)
        _ = try await executor.run(["config", "user.email", "test@example.com"], in: root)
        repository = GitRepository(root: root, executor: executor)
    }

    override func tearDown() async throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try await super.tearDown()
    }

    private func write(_ content: String, to name: String) throws {
        let url = tempRoot.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - 全流程

    func testCommitFlowWithChineseMultiLineMessage() async throws {
        try write("第一行\n", to: "文件.txt")

        var snapshot = try await repository.status(includeIgnored: false)
        XCTAssertEqual(snapshot.entries.count, 1)
        XCTAssertEqual(snapshot.entries[0].kind, .untracked)
        XCTAssertEqual(snapshot.entries[0].path, "文件.txt")

        _ = try await repository.stage(paths: ["文件.txt"])

        snapshot = try await repository.status(includeIgnored: false)
        XCTAssertEqual(snapshot.entries[0].x, "A", "暂存后 X 列应为 A")
        XCTAssertTrue(snapshot.entries[0].hasIndexChange)

        // 多行中文信息走 stdin，这是最容易坏的一条链路
        let message = "添加中文文件\n\n这是正文，包含标点：、；「引号」。\n第二行正文。"
        var options = GitRepository.CommitOptions(message: message)
        options.signOff = true
        let result = try await repository.commit(options)
        XCTAssertEqual(result.exitCode, 0, "提交失败：\(result.stderr)")

        let page = try await repository.log(limit: 10)
        XCTAssertEqual(page.commits.count, 1)
        let commit = page.commits[0]
        XCTAssertEqual(commit.subject, "添加中文文件")
        XCTAssertTrue(commit.body.contains("这是正文"), "正文应完整保留，实际为：\(commit.body)")
        XCTAssertTrue(commit.body.contains("第二行正文"), "多行正文不能丢行")
        XCTAssertEqual(commit.authorName, "测试用户")

        // 提交后工作区应干净
        snapshot = try await repository.status(includeIgnored: false)
        XCTAssertTrue(snapshot.entries.isEmpty)
        XCTAssertEqual(snapshot.branch, "main")
    }

    func testStagedAndUnstagedAreDistinguished() async throws {
        try write("v1\n", to: "a.txt")
        _ = try await repository.stage(paths: ["a.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "初始"))

        try write("v2\n", to: "a.txt")
        _ = try await repository.stage(paths: ["a.txt"])
        try write("v3\n", to: "a.txt")

        let snapshot = try await repository.status(includeIgnored: false)
        let entry = try XCTUnwrap(snapshot.entries.first)
        XCTAssertEqual(entry.x, "M")
        XCTAssertEqual(entry.y, "M")
        XCTAssertTrue(entry.hasIndexChange)
        XCTAssertTrue(entry.hasWorktreeChange)
    }

    func testDiffParsingOnRealFile() async throws {
        try write("alpha\nbeta\ngamma\n", to: "d.txt")
        _ = try await repository.stage(paths: ["d.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "初始"))

        try write("alpha\nBETA\ngamma\n", to: "d.txt")

        let diff = try await repository.diff(mode: .worktreeVsHead)
        XCTAssertEqual(diff.files.count, 1)
        XCTAssertEqual(diff.totalAdded, 1)
        XCTAssertEqual(diff.totalDeleted, 1)
        let lines = diff.files[0].hunks[0].lines
        XCTAssertTrue(lines.contains { $0.kind == .deletion && $0.text == "beta" })
        XCTAssertTrue(lines.contains { $0.kind == .addition && $0.text == "BETA" })
    }

    func testDiscardRestoresModifiedFile() async throws {
        try write("原始\n", to: "e.txt")
        _ = try await repository.stage(paths: ["e.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "初始"))

        try write("被改坏了\n", to: "e.txt")
        var snapshot = try await repository.status(includeIgnored: false)
        XCTAssertEqual(snapshot.entries.count, 1)

        let messages = try await repository.discard(entries: snapshot.entries)
        XCTAssertTrue(messages.isEmpty, "还原报错：\(messages)")

        snapshot = try await repository.status(includeIgnored: false)
        XCTAssertTrue(snapshot.entries.isEmpty)

        let content = try String(contentsOf: tempRoot.appendingPathComponent("e.txt"), encoding: .utf8)
        XCTAssertEqual(content, "原始\n")
    }

    func testDiscardRemovesUntrackedFile() async throws {
        try write("临时\n", to: "temp.txt")
        var snapshot = try await repository.status(includeIgnored: false)
        XCTAssertEqual(snapshot.entries[0].kind, .untracked)

        _ = try await repository.discard(entries: snapshot.entries)
        snapshot = try await repository.status(includeIgnored: false)
        XCTAssertTrue(snapshot.entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempRoot.appendingPathComponent("temp.txt").path))
    }

    func testCommitFileListOfPreviousCommit() async throws {
        try write("one\n", to: "f1.txt")
        try write("two\n", to: "f2.txt")
        _ = try await repository.stage(paths: ["f1.txt", "f2.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "两个文件"))

        let page = try await repository.log(limit: 5)
        let files = try await repository.files(inCommit: page.commits[0].hash)
        XCTAssertEqual(files.count, 2)
        XCTAssertEqual(Set(files.map(\.path)), ["f1.txt", "f2.txt"])
        XCTAssertTrue(files.allSatisfy { $0.change == .added })
    }

    func testAheadBehindIsZeroOnFreshRepo() async throws {
        try write("x\n", to: "g.txt")
        _ = try await repository.stage(paths: ["g.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "初始"))

        let snapshot = try await repository.status(includeIgnored: false)
        XCTAssertEqual(snapshot.ahead, 0)
        XCTAssertEqual(snapshot.behind, 0)
        XCTAssertNil(snapshot.upstream, "没有远端时不应该有 upstream")
    }
}
