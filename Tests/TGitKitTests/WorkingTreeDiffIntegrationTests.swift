import XCTest
@testable import TGitKit
import TGitCore

/// 「上一版本比较」与「提交 ↔ 工作区」的真实 git 集成测试。
///
/// 这两个功能的语义全靠 git 自己保证（父提交解析、空树、暂存区参与与否），
/// 用 mock 测不出问题，所以一律在临时仓库里跑真命令。
final class WorkingTreeDiffIntegrationTests: XCTestCase {

    private var root: URL!
    private var repository: GitRepository!
    private var executor: GitExecutor!

    override func setUp() async throws {
        try await super.setUp()
        guard let executor = GitExecutor() else {
            throw XCTSkip("本机找不到 git，跳过集成测试")
        }
        self.executor = executor
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tgit-worktree-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try await executor.run(["init", "-q", "-b", "main", root.path])
        _ = try await executor.run(["config", "user.name", "测试用户"], in: root)
        _ = try await executor.run(["config", "user.email", "test@example.com"], in: root)
        _ = try await executor.run(["config", "commit.gpgsign", "false"], in: root)
        repository = GitRepository(root: root, executor: executor)
    }

    override func tearDown() async throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        try await super.tearDown()
    }

    @discardableResult
    private func write(_ content: String, to name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func commitAll(_ message: String) async throws {
        _ = try await executor.run(["add", "-A"], in: root)
        let result = try await executor.runWithStdin(["commit", "-F", "-"], input: message, in: root)
        XCTAssertEqual(result.exitCode, 0, "提交失败：\(result.stderr)")
    }

    private func latestCommit() async throws -> String {
        let page = try await repository.log(limit: 1)
        return try XCTUnwrap(page.commits.first?.hash)
    }

    // MARK: - 上一版本

    func testPreviousVersionOfRootCommitUsesEmptyTree() async throws {
        try write("v1\n", to: "a.txt")
        try await commitAll("初始提交")

        let revision = try await repository.previousVersion(of: "a.txt")
        let head = try await latestCommit()
        XCTAssertEqual(revision.commit, head)
        XCTAssertNil(revision.parent)
        XCTAssertEqual(revision.baseTreeish, GitRepository.emptyTreeHash)
        XCTAssertFalse(revision.existsInBase, "根提交没有父版本，左侧应为空")
    }

    func testPreviousVersionOfFileAddedInLastCommit() async throws {
        try write("other\n", to: "other.txt")
        try await commitAll("第一个提交")
        let first = try await latestCommit()

        try write("v1\n", to: "a.txt")
        try await commitAll("新增 a.txt")
        let second = try await latestCommit()

        let revision = try await repository.previousVersion(of: "a.txt")
        XCTAssertEqual(revision.commit, second)
        XCTAssertEqual(revision.parent, first)
        XCTAssertEqual(revision.baseTreeish, first)
        XCTAssertFalse(revision.existsInBase, "文件是上一个提交才加的，父版本里没有")
    }

    func testPreviousVersionOfModifiedFile() async throws {
        try write("v1\n", to: "a.txt")
        try await commitAll("v1")
        let first = try await latestCommit()

        try write("v2\n", to: "a.txt")
        try await commitAll("v2")

        try write("v3 工作区\n", to: "a.txt")

        let revision = try await repository.previousVersion(of: "a.txt")
        XCTAssertEqual(revision.parent, first)
        XCTAssertTrue(revision.existsInBase)

        let diff = try await repository.diff(mode: .commitVsWorktree(revision.baseTreeish),
                                             path: "a.txt",
                                             contextLines: GitRepository.fullContextLines)
        XCTAssertTrue(diff.rawText.contains("-v1"))
        XCTAssertTrue(diff.rawText.contains("+v3 工作区"))
        XCTAssertFalse(diff.rawText.contains("-\n"), "左侧应是 v1，不是 v2")
    }

    func testPreviousVersionOfUntrackedThrows() async throws {
        try write("x\n", to: "a.txt")
        try await commitAll("初始")
        try write("新文件\n", to: "untracked.txt")

        do {
            _ = try await repository.previousVersion(of: "untracked.txt")
            XCTFail("未跟踪文件不该有上一版本")
        } catch let error as FileRevisionError {
            guard case .notTracked = error else {
                return XCTFail("期望 notTracked，实际 \(error)")
            }
        }
    }

    // MARK: - 提交 ↔ 工作区

    func testCommitVsWorktreeIncludesStagedAndUnstaged() async throws {
        try write("v1\n", to: "a.txt")
        try await commitAll("v1")
        let base = try await latestCommit()

        try write("v2 已暂存\n", to: "a.txt")
        _ = try await executor.run(["add", "a.txt"], in: root)
        try write("v3 工作区\n", to: "a.txt")

        let comparison = try await repository.compareCommitVsWorktree(
            commit: base, path: "a.txt", contextLines: GitRepository.fullContextLines)
        XCTAssertTrue(comparison.pathInCommit)
        XCTAssertTrue(comparison.pathInWorktree)
        XCTAssertTrue(comparison.diff.rawText.contains("-v1"))
        XCTAssertTrue(comparison.diff.rawText.contains("+v3 工作区"),
                      "和提交比应该看到工作区最终内容，而不是暂存区")
    }

    func testCommitVsWorktreeDeletedInWorktree() async throws {
        try write("a\nb\n", to: "a.txt")
        try await commitAll("v1")
        let base = try await latestCommit()

        try FileManager.default.removeItem(at: root.appendingPathComponent("a.txt"))

        let comparison = try await repository.compareCommitVsWorktree(
            commit: base, path: "a.txt", contextLines: GitRepository.fullContextLines)
        XCTAssertTrue(comparison.pathInCommit)
        XCTAssertFalse(comparison.pathInWorktree)
        XCTAssertTrue(comparison.diff.rawText.contains("-a"))
    }

    func testCommitVsWorktreeUntrackedIsTreatedAsAdded() async throws {
        try write("other\n", to: "other.txt")
        try await commitAll("初始")
        let base = try await latestCommit()

        try write("未跟踪内容\n", to: "new.txt")

        let comparison = try await repository.compareCommitVsWorktree(
            commit: base, path: "new.txt", contextLines: GitRepository.fullContextLines)
        XCTAssertFalse(comparison.pathInCommit)
        XCTAssertTrue(comparison.pathInWorktree)
        XCTAssertFalse(comparison.trackedInIndex)
        XCTAssertTrue(comparison.isUntrackedOnly)
        XCTAssertTrue(comparison.diff.rawText.contains("+未跟踪内容"))
    }

    func testCommitVsWorktreeBothMissing() async throws {
        try write("a\n", to: "a.txt")
        try await commitAll("初始")
        let base = try await latestCommit()

        let comparison = try await repository.compareCommitVsWorktree(
            commit: base, path: "ghost.txt", contextLines: GitRepository.fullContextLines)
        XCTAssertTrue(comparison.bothMissing)
        XCTAssertTrue(comparison.diff.files.isEmpty)
    }

    func testCommitVsWorktreeNoDifference() async throws {
        try write("same\n", to: "a.txt")
        try await commitAll("初始")
        let base = try await latestCommit()

        let comparison = try await repository.compareCommitVsWorktree(
            commit: base, path: "a.txt", contextLines: GitRepository.fullContextLines)
        XCTAssertTrue(comparison.pathInCommit)
        XCTAssertTrue(comparison.pathInWorktree)
        XCTAssertTrue(comparison.diff.files.isEmpty, "内容相同应判为无差异，而不是「文件不存在」")
    }

    /// 「与工作区比较」在提交行上使用时是整棵树：不传路径也要能列出所有改动的文件
    func testCommitVsWorktreeWholeTreeWithoutPath() async throws {
        try write("a\n", to: "a.txt")
        try write("b\n", to: "sub/b.txt")
        try await commitAll("初始")
        let base = try await latestCommit()

        try write("a changed\n", to: "a.txt")
        try write("b changed\n", to: "sub/b.txt")

        let diff = try await repository.diff(mode: .commitVsWorktree(base),
                                             path: nil,
                                             contextLines: GitRepository.fullContextLines)
        XCTAssertEqual(diff.files.count, 2, "整棵树的比较应同时包含两个文件")
        XCTAssertEqual(Set(diff.files.map(\.displayPath)), ["a.txt", "sub/b.txt"])

        // 传目录时只比该目录下的文件（Finder 里右键文件夹的「差异」）
        let subOnly = try await repository.diff(mode: .commitVsWorktree(base),
                                                path: "sub",
                                                contextLines: GitRepository.fullContextLines)
        XCTAssertEqual(subOnly.files.map(\.displayPath), ["sub/b.txt"])
    }

    // MARK: - 工作树读写

    func testReadWriteWorktreeFileKeepsFormat() async throws {
        let target = root.appendingPathComponent("note.txt")
        try Data("第一行\r\n第二行\r\n".utf8).write(to: target)

        var file = try await repository.readWorktreeFile(path: "note.txt")
        XCTAssertEqual(file.lineEnding, .crlf)
        XCTAssertEqual(file.lines, ["第一行", "第二行"])

        file = try await repository.writeWorktreeFile(file, lines: ["第一行", "改过的第二行"])
        XCTAssertEqual(file.lines, ["第一行", "改过的第二行"])
        XCTAssertEqual(try Data(contentsOf: target), Data("第一行\r\n改过的第二行\r\n".utf8))
    }

    func testReadWorktreeFileRejectsPathEscape() async throws {
        do {
            _ = try await repository.readWorktreeFile(path: "../外面.txt")
            XCTFail("越界路径必须拒绝")
        } catch let error as WorktreeFileError {
            guard case .unsupported = error else {
                return XCTFail("期望 unsupported，实际 \(error)")
            }
        }
    }

    // MARK: - 两个文件互相比

    func testDiffBetweenFilesYieldsOneFileEntry() async throws {
        let first = try write("line1\nline2\nline3\n", to: "a.txt")
        let second = try write("line1\nline2 改了\nline3\nline4\n", to: "b.txt")

        let diff = try await repository.diffBetweenFiles(first, second)
        XCTAssertEqual(diff.files.count, 1, "两个文件互比只能产生一个文件差异，多出来的是解析问题")
        let file = try XCTUnwrap(diff.files.first)
        XCTAssertEqual(file.addedCount, 2)
        XCTAssertEqual(file.deletedCount, 1)
        XCTAssertEqual(file.newPath, "b.txt", "路径应该相对仓库，而不是带 a// 前缀的绝对路径")
    }
}
