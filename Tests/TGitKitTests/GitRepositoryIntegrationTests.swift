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

    // MARK: - 差异选项（TortoiseGitMerge 式视图的数据源）

    /// ignoreWhitespace：纯空白改动在 `-w` 下不再产生变更行
    func testDiffIgnoreWhitespaceOption() async throws {
        try write("alpha\nbeta\ngamma\n", to: "w.txt")
        _ = try await repository.stage(paths: ["w.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "初始"))

        try write("alpha\nbeta   \ngamma\n", to: "w.txt")

        let strict = try await repository.diff(mode: .worktreeVsHead)
        XCTAssertEqual(strict.totalDeleted, 1)

        let relaxed = try await repository.diff(mode: .worktreeVsHead,
                                                options: DiffOptions(ignoreWhitespace: true))
        XCTAssertTrue(relaxed.isEmpty, "-w 下纯空白改动不应产生差异")
    }

    /// 输出必须保持 --no-color，不能混进 ANSI 转义序列
    func testDiffOutputHasNoANSIColor() async throws {
        try write("one\n", to: "c.txt")
        _ = try await repository.stage(paths: ["c.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "初始"))
        try write("two\n", to: "c.txt")

        let diff = try await repository.diff(mode: .worktreeVsHead,
                                             options: DiffOptions(ignoreWhitespace: true))
        XCTAssertFalse(diff.rawText.contains("\u{1b}["),
                       "diff 输出不应包含 ANSI 颜色转义：\(diff.rawText.prefix(200))")
    }

    /// diffForUntracked 带选项
    func testDiffForUntrackedWithOptions() async throws {
        try write("hello world\n", to: "untracked.txt")
        let diff = try await repository.diffForUntracked(path: "untracked.txt",
                                                         options: DiffOptions(ignoreWhitespace: true))
        XCTAssertEqual(diff.files.count, 1)
        XCTAssertTrue(diff.files[0].isNew)
    }

    /// stashDiff：结构应与 diff(.commit) 一致，且能透传选项
    func testStashDiffStructureAndOptions() async throws {
        try write("s1\n", to: "st.txt")
        _ = try await repository.stage(paths: ["st.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "初始"))
        try write("s2\n", to: "st.txt")
        _ = try await repository.stage(paths: ["st.txt"])
        _ = try await repository.stashPush(message: "储藏测试")

        let stashDiff = try await repository.stashDiff(index: 0)
        XCTAssertEqual(stashDiff.files.count, 1)
        XCTAssertEqual(stashDiff.files[0].newPath, "st.txt")
        XCTAssertEqual(stashDiff.totalAdded, 1)
        XCTAssertEqual(stashDiff.totalDeleted, 1)

        // 透传 -w：空白改动被忽略
        let relaxed = try await repository.stashDiff(index: 0,
                                                     options: DiffOptions(ignoreWhitespace: true))
        XCTAssertEqual(relaxed.files.count, 1, "真实内容改动不应被 -w 吞掉")
    }

    /// 双栏整文件视图：`fullContextLines` 必须把未改动的行也带出来
    func testDiffFullContextIncludesUnchangedLines() async throws {
        let original = (1...10).map { "line \($0)" }.joined(separator: "\n") + "\n"
        try write(original, to: "full.txt")
        _ = try await repository.stage(paths: ["full.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "初始"))

        try write(original.replacingOccurrences(of: "line 5", with: "line five"), to: "full.txt")

        // 默认 -U3：只有改动附近几行
        let standard = try await repository.diff(mode: .worktreeVsHead)
        XCTAssertEqual(standard.files[0].hunks.count, 1)
        XCTAssertLessThan(standard.files[0].hunks[0].lines.count, 10)

        // 整文件上下文：10 行全在，且合并成单块
        let full = try await repository.diff(mode: .worktreeVsHead,
                                             contextLines: GitRepository.fullContextLines)
        XCTAssertEqual(full.files[0].hunks.count, 1)
        let texts = full.files[0].hunks[0].lines.map(\.text)
        XCTAssertEqual(texts.first, "line 1")
        XCTAssertEqual(texts.last, "line 10")
        XCTAssertTrue(texts.contains("line five"))

        // 双栏模型也应铺满整文件：9 行上下文 + 1 删 1 增
        let rows = SideBySideDiff.build(from: full).files[0].rows
        XCTAssertEqual(rows.filter { $0.kind == .context }.count, 9)
        XCTAssertEqual(rows.filter { $0.kind == .changed }.count, 1)
    }

    // MARK: - 日志窗口操作（对齐 TortoiseGit）
    /// 三种重置模式：hard 丢弃全部、soft 进暂存区、mixed 进工作区
    func testResetModes() async throws {
        try write("v1\n", to: "r.txt")
        _ = try await repository.stage(paths: ["r.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "c1"))
        try write("v2\n", to: "r.txt")
        _ = try await repository.stage(paths: ["r.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "c2"))

        let commits = try await repository.log(limit: 10).commits
        let c1 = commits.last!.hash

        // hard：分支回到 c1，工作区干净，文件回到 v1
        _ = try await repository.reset(reference: c1, mode: .hard)
        var page = try await repository.log(limit: 10)
        XCTAssertEqual(page.commits.count, 1)
        var snapshot = try await repository.status(includeIgnored: false)
        XCTAssertTrue(snapshot.entries.isEmpty)
        var content = try String(contentsOf: tempRoot.appendingPathComponent("r.txt"), encoding: .utf8)
        XCTAssertEqual(content, "v1\n")

        // soft：回到 c1 后重新提交，再 soft 重置 → 改动进暂存区
        try write("v2\n", to: "r.txt")
        _ = try await repository.stage(paths: ["r.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "c2 again"))
        _ = try await repository.reset(reference: c1, mode: .soft)
        page = try await repository.log(limit: 10)
        XCTAssertEqual(page.commits.count, 1)
        snapshot = try await repository.status(includeIgnored: false)
        let softEntry = try XCTUnwrap(snapshot.entries.first)
        XCTAssertTrue(softEntry.hasIndexChange, "soft 重置后改动应在暂存区")
        XCTAssertFalse(softEntry.hasWorktreeChange)
        content = try String(contentsOf: tempRoot.appendingPathComponent("r.txt"), encoding: .utf8)
        XCTAssertEqual(content, "v2\n")

        // mixed：改动只在工作区
        _ = try await repository.reset(reference: c1, mode: .mixed)
        snapshot = try await repository.status(includeIgnored: false)
        let mixedEntry = try XCTUnwrap(snapshot.entries.first)
        XCTAssertTrue(mixedEntry.hasWorktreeChange)
        XCTAssertFalse(mixedEntry.hasIndexChange, "mixed 重置后暂存区应与 HEAD 一致")
    }

    /// revert --no-commit：HEAD 不动，反向改动进暂存区
    func testRevertCommitNoCommit() async throws {
        try write("a\n", to: "v.txt")
        _ = try await repository.stage(paths: ["v.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "c1"))
        try write("a\nb\n", to: "v.txt")
        _ = try await repository.stage(paths: ["v.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "c2"))

        let commits = try await repository.log(limit: 10).commits
        let c2 = commits[0].hash

        let result = try await repository.revertCommitNoCommit(hash: c2)
        XCTAssertEqual(result.exitCode, 0, result.stderr)

        // HEAD 未动
        let page = try await repository.log(limit: 10)
        XCTAssertEqual(page.commits.count, 2)

        // 反向改动已在暂存区：b 行被删除
        let snapshot = try await repository.status(includeIgnored: false)
        let entry = try XCTUnwrap(snapshot.entries.first)
        XCTAssertTrue(entry.hasIndexChange)
        let diff = try await repository.diff(mode: .indexVsHead)
        XCTAssertEqual(diff.totalDeleted, 1)
        XCTAssertTrue(diff.rawText.contains("-b"))
    }

    /// revert 制造冲突：exitCode 非 0 且 unmergedPaths 能列出冲突文件
    func testRevertConflictDetection() async throws {
        try write("1\n", to: "c.txt")
        _ = try await repository.stage(paths: ["c.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "c1"))
        try write("2\n", to: "c.txt")
        _ = try await repository.stage(paths: ["c.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "c2"))
        try write("3\n", to: "c.txt")
        _ = try await repository.stage(paths: ["c.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "c3"))

        let commits = try await repository.log(limit: 10).commits
        let c2 = commits.first(where: { $0.subject == "c2" })!.hash

        // 当前内容是 3，revert c2（2→1）无法套用 → 冲突
        let result = try await repository.revertCommitNoCommit(hash: c2)
        XCTAssertNotEqual(result.exitCode, 0)
        let conflicts = await repository.unmergedPaths()
        XCTAssertEqual(conflicts, ["c.txt"])

        // 清理冲突状态，避免影响临时目录删除
        _ = try await repository.runRawGit(["revert", "--abort"])
    }

    /// restoreFile：文件内容回到旧版本，且改动同时进入暂存区
    func testRestoreFileFromCommit() async throws {
        try write("v1\n", to: "f.txt")
        _ = try await repository.stage(paths: ["f.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "c1"))
        try write("v2\n", to: "f.txt")
        _ = try await repository.stage(paths: ["f.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "c2"))
        try write("v3 未提交\n", to: "f.txt")

        let commits = try await repository.log(limit: 10).commits
        let c1 = commits.last!.hash

        let result = try await repository.restoreFile(path: "f.txt", from: c1)
        XCTAssertEqual(result.exitCode, 0, result.stderr)

        let content = try String(contentsOf: tempRoot.appendingPathComponent("f.txt"), encoding: .utf8)
        XCTAssertEqual(content, "v1\n")
        let snapshot = try await repository.status(includeIgnored: false)
        let entry = try XCTUnwrap(snapshot.entries.first)
        XCTAssertTrue(entry.hasIndexChange, "checkout -- 应同时更新暂存区")
    }

    /// 两提交对比：方向语义 older→newer，反向对比增删互换
    func testRangeDiff() async throws {
        try write("keep\nold\n", to: "g.txt")
        _ = try await repository.stage(paths: ["g.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "c1"))
        try write("keep\nnew\n", to: "g.txt")
        _ = try await repository.stage(paths: ["g.txt"])
        _ = try await repository.commit(GitRepository.CommitOptions(message: "c2"))

        let commits = try await repository.log(limit: 10).commits
        let c1 = commits.last!.hash
        let c2 = commits[0].hash

        let forward = try await repository.diff(mode: .range(c1, c2))
        XCTAssertEqual(forward.files.count, 1)
        XCTAssertEqual(forward.totalAdded, 1)
        XCTAssertEqual(forward.totalDeleted, 1)
        XCTAssertTrue(forward.rawText.contains("+new"))
        XCTAssertTrue(forward.rawText.contains("-old"))

        // 反向对比：+/- 互换
        let backward = try await repository.diff(mode: .range(c2, c1))
        XCTAssertTrue(backward.rawText.contains("+old"))
        XCTAssertTrue(backward.rawText.contains("-new"))
    }
}
