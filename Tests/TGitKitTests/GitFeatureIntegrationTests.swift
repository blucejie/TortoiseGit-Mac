import XCTest
@testable import TGitKit
import TGitCore

/// 新增功能的真实 git 集成测试。
///
/// 覆盖 Blame、树浏览、引用日志、分支/标签、储藏、合并冲突、忽略、补丁、清理。
/// 这些动作的正确性完全取决于 git 本身的行为，mock 没有意义。
final class GitFeatureIntegrationTests: XCTestCase {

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
            .appendingPathComponent("tgit-feature-\(UUID().uuidString)", isDirectory: true)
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

    // MARK: - 二进制差异

    private func writeBytes(_ bytes: [UInt8], to name: String) throws {
        try Data(bytes).write(to: root.appendingPathComponent(name))
    }

    func testBinaryDiffReadsBothSidesFromGit() async throws {
        // 含 NUL：git 据此把文件判为二进制，不做逐行差异
        let original = Array(repeating: UInt8(0), count: 64) + [UInt8(0x41), 0x42, 0]
        try writeBytes(original, to: "logo.bin")
        try writeBytes([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0], to: "pixel.png")
        try await commitAll("加入二进制文件")

        // 工作区改掉一个字节；暂存区先放另一份内容，用来区分「工作区」与「暂存区」两侧
        var modified = original
        modified[10] = 0x99
        try writeBytes(modified, to: "logo.bin")
        try writeBytes([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 1], to: "pixel.png")
        _ = try await executor.run(["add", "--", "pixel.png"], in: root)

        // 工作区 vs HEAD
        let worktreeDiff = try await repository.diff(mode: .worktreeVsHead, path: "logo.bin")
        XCTAssertEqual(worktreeDiff.files.count, 1)
        XCTAssertTrue(worktreeDiff.files[0].isBinary, "含 NUL 的文件应被 git 判为二进制")
        let model = try await repository.loadBinaryDiff(for: worktreeDiff.files[0],
                                                        context: .diffMode(.worktreeVsHead))
        XCTAssertEqual(model.leftBytes, original)
        XCTAssertEqual(model.rightBytes, modified)
        XCTAssertEqual(model.blocks.count, 1)
        XCTAssertEqual(model.blocks[0].left, 10..<11)
        XCTAssertEqual(model.blocks[0].right, 10..<11)

        // 暂存区 vs HEAD：右侧必须是暂存区里的内容，而不是工作区里还没 add 的版本
        let stagedDiff = try await repository.diff(mode: .indexVsHead, path: "logo.bin")
        XCTAssertTrue(stagedDiff.files.isEmpty, "logo.bin 没有暂存改动")
        let staged = try await repository.loadBinaryDiff(for: stagedDiff.files.first ?? worktreeDiff.files[0],
                                                         context: .diffMode(.indexVsHead))
        XCTAssertEqual(staged.leftBytes, original)
        XCTAssertEqual(staged.rightBytes, original, "暂存区里的 logo.bin 与 HEAD 相同")

        // 提交里的文件 vs 其父提交
        try writeBytes(modified, to: "logo.bin")
        try writeBytes([0x50, 0x4B, 0x03, 0x04, 0, 0], to: "bundle.zip")
        try await commitAll("修改二进制文件")
        let head = try await executor.run(["rev-parse", "HEAD"], in: root).stdoutText
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let commitDiff = try await repository.diff(mode: .commit(head), path: "pixel.png")
        XCTAssertEqual(commitDiff.files.count, 1)
        let committed = try await repository.loadBinaryDiff(for: commitDiff.files[0],
                                                            context: .diffMode(.commit(head)))
        XCTAssertEqual(committed.leftBytes?.count, 10)
        XCTAssertEqual(committed.rightBytes?.last, 1)
        XCTAssertEqual(committed.leftInfo?.label, "图像（PNG）")

        // 新增的二进制文件：旧版本不存在
        let addedDiff = try await repository.diff(mode: .commit(head), path: "bundle.zip")
        let added = try await repository.loadBinaryDiff(for: addedDiff.files[0],
                                                        context: .diffMode(.commit(head)))
        XCTAssertNil(added.leftBytes)
        XCTAssertEqual(added.rightBytes?.count, 6)
        XCTAssertEqual(added.addedByteCount, 6)
    }

    func testBinarySourcesFollowTheComparisonMode() {
        let modified = FileDiff(oldPath: "a.bin", newPath: "a.bin", isBinary: true, isNew: false, isDeleted: false,
                                hunks: [], headerLines: [])
        let (left, right) = GitRepository.binarySources(for: modified, context: .diffMode(.worktreeVsHead))
        XCTAssertEqual(left, .revision("HEAD", path: "a.bin"))
        XCTAssertEqual(right, .worktree("a.bin"))

        let (indexLeft, indexRight) = GitRepository.binarySources(for: modified, context: .diffMode(.indexVsHead))
        XCTAssertEqual(indexLeft, .revision("HEAD", path: "a.bin"))
        XCTAssertEqual(indexRight, .index("a.bin"))

        // 重命名：旧侧按旧路径取，新侧按新路径取
        let renamed = FileDiff(oldPath: "old.bin", newPath: "new.bin", isBinary: true, isNew: false, isDeleted: false,
                               hunks: [], headerLines: [])
        let (renameLeft, renameRight) = GitRepository.binarySources(for: renamed, context: .diffMode(.range("v1", "v2")))
        XCTAssertEqual(renameLeft, .revision("v1", path: "old.bin"))
        XCTAssertEqual(renameRight, .revision("v2", path: "new.bin"))

        // 新增 / 删除：缺内容的那一侧不去读
        let added = FileDiff(oldPath: "", newPath: "new.bin", isBinary: true, isNew: true, isDeleted: false,
                             hunks: [], headerLines: [])
        XCTAssertEqual(GitRepository.binarySources(for: added, context: .diffMode(.commit("abc"))).left, .none)
        let deleted = FileDiff(oldPath: "gone.bin", newPath: "", isBinary: true, isNew: false, isDeleted: true,
                               hunks: [], headerLines: [])
        XCTAssertEqual(GitRepository.binarySources(for: deleted, context: .diffMode(.commit("abc"))).right, .none)
    }

    // MARK: - Blame

    func testBlameReportsAuthorsPerLine() async throws {
        try write("one\ntwo\n", to: "a.txt")
        try await commitAll("初始")
        try write("one\ntwo\nthree\n", to: "a.txt")
        try await commitAll("第三行")

        let lines = try await repository.blame(path: "a.txt")
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines.map(\.content), ["one", "two", "three"])
        XCTAssertEqual(lines[0].author, "测试用户")
        // 前两行来自第一次提交，第三行来自第二次
        XCTAssertNotEqual(lines[0].sha, lines[2].sha)
    }

    func testBlameOfUntrackedFileReturnsEmpty() async throws {
        try write("x\n", to: "untracked.txt")
        let lines = try await repository.blame(path: "untracked.txt")
        XCTAssertTrue(lines.isEmpty)
    }

    // MARK: - 树 / 引用日志

    func testTreeListsDirectoriesAndFiles() async throws {
        try write("a\n", to: "src/a.txt")
        try write("b\n", to: "README.md")
        try await commitAll("初始")

        let top = try await repository.tree(at: "HEAD")
        XCTAssertEqual(top.count, 2)
        XCTAssertTrue(top[0].isDirectory)
        XCTAssertEqual(top[0].name, "src")

        let inside = try await repository.tree(at: "HEAD", path: "src")
        XCTAssertEqual(inside.count, 1)
        XCTAssertEqual(inside[0].path, "src/a.txt")
        XCTAssertFalse(inside[0].isDirectory)

        let data = try await repository.file(at: "HEAD", path: "README.md")
        XCTAssertEqual(String(decoding: data ?? Data(), as: UTF8.self), "b\n")
    }

    func testReflogRecordsCommits() async throws {
        try write("a\n", to: "a.txt")
        try await commitAll("第一次")
        try write("a\nb\n", to: "a.txt")
        try await commitAll("第二次")

        let entries = try await repository.reflogWithDates(limit: 20)
        XCTAssertGreaterThanOrEqual(entries.count, 2)
        XCTAssertTrue(entries.contains { $0.action.contains("第二次") })
    }

    // MARK: - 分支 / 标签

    func testBranchLifecycle() async throws {
        try write("a\n", to: "a.txt")
        try await commitAll("初始")

        let created = try await repository.createBranch("feature", at: "HEAD")
        XCTAssertEqual(created.exitCode, 0, created.stderr)

        var branches = try await repository.branchesDetailed()
        XCTAssertTrue(branches.contains { $0.name == "feature" && !$0.isCurrent })
        let current = await repository.currentBranch()
        XCTAssertEqual(current, "main")

        let renamed = try await repository.renameBranch(from: "feature", to: "feature2")
        XCTAssertEqual(renamed.exitCode, 0, renamed.stderr)
        branches = try await repository.branchesDetailed()
        XCTAssertTrue(branches.contains { $0.name == "feature2" })

        let deleted = try await repository.deleteBranch("feature2")
        XCTAssertEqual(deleted.exitCode, 0, deleted.stderr)
        branches = try await repository.branchesDetailed()
        XCTAssertFalse(branches.contains { $0.name == "feature2" })
    }

    func testTagLifecycleAnnotatedAndLightweight() async throws {
        try write("a\n", to: "a.txt")
        try await commitAll("初始")

        let lightweight = try await repository.createTag("light", message: nil, at: "HEAD")
        XCTAssertEqual(lightweight.exitCode, 0, lightweight.stderr)
        let annotated = try await repository.createTag("v1.0", message: "第一个版本", at: "HEAD")
        XCTAssertEqual(annotated.exitCode, 0, annotated.stderr)

        let tags = try await repository.tagsDetailed()
        XCTAssertEqual(tags.count, 2)
        XCTAssertTrue(tags.first { $0.name == "v1.0" }?.isAnnotated == true)
        XCTAssertFalse(tags.first { $0.name == "light" }?.isAnnotated == true)

        _ = try await repository.deleteTag("light")
        let after = try await repository.tagsDetailed()
        XCTAssertEqual(after.count, 1)
    }

    // MARK: - 储藏

    func testStashPushApplyAndDrop() async throws {
        try write("base\n", to: "a.txt")
        try await commitAll("初始")
        try write("base\nworking\n", to: "a.txt")

        let pushed = try await repository.stashPush(message: "临时改动", includeUntracked: false)
        XCTAssertEqual(pushed.exitCode, 0, pushed.stderr)

        var stashes = try await repository.stashes()
        XCTAssertEqual(stashes.count, 1)
        XCTAssertTrue(stashes[0].message.contains("临时改动") || stashes[0].message.contains("WIP"))

        // 储藏后工作区应该干净
        let clean = try await repository.status(includeIgnored: false)
        XCTAssertTrue(clean.entries.filter { $0.kind == .tracked }.isEmpty)

        let applied = try await repository.stashApply(index: 0, pop: true)
        XCTAssertEqual(applied.exitCode, 0, applied.stderr)
        let restored = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertTrue(restored.contains("a.txt"))
        let text = try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8)
        XCTAssertTrue(text.contains("working"))

        stashes = try await repository.stashes()
        XCTAssertTrue(stashes.isEmpty)
    }

    func testStashDiffShowsChanges() async throws {
        try write("base\n", to: "a.txt")
        try await commitAll("初始")
        try write("base\nchanged\n", to: "a.txt")
        _ = try await repository.stashPush(message: "改动", includeUntracked: false)

        let diff = try await repository.stashDiff(index: 0)
        XCTAssertFalse(diff.files.isEmpty)
        XCTAssertGreaterThan(diff.totalAdded, 0)
    }

    // MARK: - 合并冲突与解决

    func testMergeConflictSidesAndResolve() async throws {
        try write("value = 1\n", to: "conflict.txt")
        try await commitAll("初始")

        _ = try await repository.createBranch("other", at: "HEAD", checkout: false)
        _ = try await repository.checkout(reference: "other", detachIfCommit: false)
        try write("value = 2\n", to: "conflict.txt")
        try await commitAll("分支改动")

        _ = try await repository.checkout(reference: "main", detachIfCommit: false)
        try write("value = 3\n", to: "conflict.txt")
        try await commitAll("主分支改动")

        let merged = try await repository.merge("other")
        XCTAssertNotEqual(merged.exitCode, 0, "应当产生冲突")
        let operation = await repository.operationInProgress()
        XCTAssertNotNil(operation)

        let snapshot = try await repository.status(includeIgnored: false)
        XCTAssertEqual(snapshot.conflicted.count, 1)

        let sides = try await repository.conflictSides(path: "conflict.txt")
        XCTAssertEqual(sides.ours, "value = 3\n")
        XCTAssertEqual(sides.theirs, "value = 2\n")
        XCTAssertEqual(sides.base, "value = 1\n")
        XCTAssertTrue(sides.working.contains("<<<<<<<"))

        let resolved = try await repository.resolveConflict(path: "conflict.txt",
                                                            contents: "value = 0\n")
        XCTAssertEqual(resolved.exitCode, 0, resolved.stderr)

        let after = try await repository.status(includeIgnored: false)
        XCTAssertTrue(after.conflicted.isEmpty)
        let text = try String(contentsOf: root.appendingPathComponent("conflict.txt"), encoding: .utf8)
        XCTAssertEqual(text, "value = 0\n")
    }

    // MARK: - 属性 / 忽略 / 补丁 / 清理

    func testPropertiesIncludeSizeAndIndex() async throws {
        try write("hello\nworld\n", to: "a.txt")
        try await commitAll("初始")

        let items = await repository.properties(of: "a.txt")
        let keys = items.map(\.key)
        XCTAssertTrue(keys.contains("大小"))
        XCTAssertTrue(keys.contains("行数"))
        XCTAssertTrue(keys.contains("对象哈希"))
        XCTAssertEqual(items.first { $0.key == "行数" }?.value, "3")
    }

    func testIgnoreWritesRuleAndUntracks() async throws {
        try write("log\n", to: "debug.txt")
        try await commitAll("跟踪它")
        // 只有改动过的已跟踪文件才会出现在 status 里，这里制造一处改动
        try write("log\nmore\n", to: "debug.txt")
        try write("untracked\n", to: "other.txt")

        let snapshot = try await repository.status(includeIgnored: false)
        let entries = snapshot.entries.filter { $0.path == "debug.txt" || $0.path == "other.txt" }
        XCTAssertEqual(entries.count, 2)

        let messages = try await repository.ignore(entries: entries)
        XCTAssertTrue(messages.isEmpty, messages.joined())

        let gitignore = try String(contentsOf: root.appendingPathComponent(".gitignore"), encoding: .utf8)
        XCTAssertTrue(gitignore.contains("/debug.txt"))
        XCTAssertTrue(gitignore.contains("/other.txt"))

        // 已跟踪文件被移除索引后，状态变成"已暂存删除"（x == D）；
        // 工作区里那个文件随后会被 .gitignore 当成忽略项。
        let after = try await repository.status(includeIgnored: true)
        let debug = after.entries.first { $0.path == "debug.txt" }
        XCTAssertTrue(debug == nil || debug?.x == "D" || debug?.kind == .ignored,
                      "debug.txt 应当已不在索引里：\(String(describing: debug))")
    }

    func testCreatePatchIsNotEmptyAndApplies() async throws {
        try write("base\n", to: "a.txt")
        try await commitAll("初始")
        try write("base\nmore\n", to: "a.txt")

        let data = try await repository.createPatch()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("+base") || text.contains("+more"))
        XCTAssertTrue(text.hasPrefix("diff --git"))

        let patchURL = root.appendingPathComponent("changes.patch")
        try data.write(to: patchURL)
        // 还原工作区后用补丁恢复
        _ = try await repository.runRawGit(["checkout", "--", "a.txt"])
        let workspace = GitWorkspace(executor: executor)
        let applied = try await workspace.applyPatch(patchURL, in: root)
        XCTAssertEqual(applied.exitCode, 0, applied.stderr)
        let restored = try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8)
        XCTAssertTrue(restored.contains("more"))
    }

    func testCleanUntrackedDryRunListsFiles() async throws {
        try write("a\n", to: "tracked.txt")
        try await commitAll("初始")
        try write("junk\n", to: "junk.txt")

        let dry = try await repository.cleanUntracked(dryRun: true)
        XCTAssertTrue(dry.removed.contains("junk.txt"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("junk.txt").path))

        let real = try await repository.cleanUntracked()
        XCTAssertEqual(real.result.exitCode, 0, real.result.stderr)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("junk.txt").path))
    }

    func testInteractiveRebaseSquashesCommits() async throws {
        try write("a\n", to: "a.txt")
        try await commitAll("第一个")
        try write("a\nb\n", to: "a.txt")
        try await commitAll("第二个")
        try write("a\nb\nc\n", to: "a.txt")
        try await commitAll("第三个")

        let steps = try await repository.rebaseCandidates(base: "HEAD~2")
        XCTAssertEqual(steps.count, 2)
        var plan = steps
        plan[1].action = .squash

        let result = try await repository.interactiveRebase(base: "HEAD~2", steps: plan)
        XCTAssertEqual(result.exitCode, 0, result.stderr + result.stdoutText)

        let log = try await repository.log(limit: 10)
        XCTAssertEqual(log.commits.count, 2, "压缩后应只剩两个提交")
    }
}

extension GitFeatureIntegrationTests {
    /// 干净（无改动）的已跟踪文件也必须走 `git rm`，不能被当成未跟踪直接扔废纸篓。
    func testDeleteTrackedFileUsesGitRm() async throws {
        try write("content\n", to: "victim.txt")
        try await commitAll("加入文件")

        let messages = try await repository.deletePaths(["victim.txt"])
        XCTAssertTrue(messages.isEmpty, messages.joined())

        let snapshot = try await repository.status(includeIgnored: false)
        let entry = snapshot.entries.first { $0.path == "victim.txt" }
        XCTAssertEqual(entry?.x, "D", "应当记为已暂存删除")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("victim.txt").path))
    }
}

extension GitFeatureIntegrationTests {
    /// 拣选：把分支上的一个提交应用到 main，改动与提交信息都要跟过来。
    func testCherryPickAppliesCommitToCurrentBranch() async throws {
        try write("base\n", to: "a.txt")
        try await commitAll("初始")

        // feature 分支上加一行
        _ = try await repository.createBranch("feature", checkout: true)
        try write("base\nfrom feature\n", to: "a.txt")
        try await commitAll("feature：加一行")
        let featureHead = try await executor.run(["rev-parse", "HEAD"], in: root)
            .stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)

        // 回到 main 再拣选
        _ = try await repository.checkout(branch: "main")
        let before = try await repository.log(limit: 10).commits.count

        let result = try await repository.cherryPick(featureHead)
        XCTAssertEqual(result.exitCode, 0, "拣选应成功：\(result.stderr)")

        let content = try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8)
        XCTAssertEqual(content, "base\nfrom feature\n", "文件内容应带上被拣选提交的改动")

        let after = try await repository.log(limit: 10).commits
        XCTAssertEqual(after.count, before + 1, "拣选应产生一个新提交")
        XCTAssertEqual(after.first?.subject, "feature：加一行", "新提交沿用原提交信息")
        // 不比较 hash：feature 是从 main 的 tip 分出去的，父提交、树、作者、提交者全都相同，
        // git 会算出与原提交完全一样的对象——这正是"同一改动同一位置"的正确结果。
    }

    /// 拣选冲突必须留下可识别的中断状态，UI 才能提示用户怎么收尾。
    func testCherryPickConflictLeavesOperationInProgress() async throws {
        try write("line\n", to: "a.txt")
        try await commitAll("初始")

        _ = try await repository.createBranch("feature", checkout: true)
        try write("feature 版\n", to: "a.txt")
        try await commitAll("feature：改同一行")
        let featureHead = try await executor.run(["rev-parse", "HEAD"], in: root)
            .stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)

        _ = try await repository.checkout(branch: "main")
        try write("main 版\n", to: "a.txt")
        try await commitAll("main：也改同一行")

        let result = try await repository.cherryPick(featureHead)
        XCTAssertNotEqual(result.exitCode, 0, "同一行各自修改应当冲突")

        let state = await repository.operationInProgress()
        XCTAssertEqual(state, .cherryPick, "应停留在拣选中断状态")

        let conflicts = await repository.unmergedPaths()
        XCTAssertEqual(conflicts, ["a.txt"])
    }
}

extension GitFeatureIntegrationTests {
    /// 拣选冲突后「中止」：回到操作前，CHERRY_PICK_HEAD 消失
    func testCherryPickAbortRestoresPreviousState() async throws {
        try write("line\n", to: "a.txt")
        try await commitAll("初始")
        let base = try await executor.run(["rev-parse", "HEAD"], in: root)
            .stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)

        _ = try await repository.createBranch("feature", checkout: true)
        try write("feature 版\n", to: "a.txt")
        try await commitAll("feature：改同一行")
        let featureHead = try await executor.run(["rev-parse", "HEAD"], in: root)
            .stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)

        _ = try await repository.checkout(branch: "main")
        try write("main 版\n", to: "a.txt")
        try await commitAll("main：也改同一行")

        _ = try await repository.cherryPick(featureHead)
        let interrupted = await repository.operationInProgress()
        XCTAssertEqual(interrupted, .cherryPick)

        let abort = try await repository.cherryPickAbort()
        XCTAssertEqual(abort.exitCode, 0, "中止应成功：\(abort.stderr)")
        let state = await repository.operationInProgress()
        XCTAssertNil(state, "中止后不应再有中断状态")

        let content = try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8)
        XCTAssertEqual(content, "main 版\n", "文件应回到中止前的提交内容")
        let head = try await executor.run(["rev-parse", "HEAD"], in: root)
            .stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertNotEqual(head, base, "中止不应回退提交")
    }

    /// 拣选冲突后解决并「继续」：产生新提交，中断状态消失
    func testCherryPickContinueAfterResolvingConflict() async throws {
        try write("line\n", to: "a.txt")
        try await commitAll("初始")

        _ = try await repository.createBranch("feature", checkout: true)
        try write("feature 版\n", to: "a.txt")
        try await commitAll("feature：改同一行")
        let featureHead = try await executor.run(["rev-parse", "HEAD"], in: root)
            .stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)

        _ = try await repository.checkout(branch: "main")
        try write("main 版\n", to: "a.txt")
        try await commitAll("main：也改同一行")

        _ = try await repository.cherryPick(featureHead)
        let before = try await repository.log(limit: 10).commits.count

        // 解决冲突：写定稿内容并标记为已解决
        let resolve = try await repository.resolveConflict(path: "a.txt", contents: "合并后的内容\n")
        XCTAssertEqual(resolve.exitCode, 0, "标记已解决失败：\(resolve.stderr)")

        let cont = try await repository.cherryPickContinue()
        XCTAssertEqual(cont.exitCode, 0, "继续应成功：\(cont.stderr)")

        let state = await repository.operationInProgress()
        XCTAssertNil(state, "继续完成后不应再有中断状态")

        let after = try await repository.log(limit: 10).commits
        XCTAssertEqual(after.count, before + 1, "继续应产生一个新提交")
        XCTAssertEqual(after.first?.subject, "feature：改同一行", "提交信息沿用被拣选的提交")
    }
}

extension GitFeatureIntegrationTests {
    /// 改写最新提交的信息：走 amend，其它提交不受影响
    func testRewordHeadUsesAmend() async throws {
        try write("a\n", to: "a.txt")
        try await commitAll("原来的信息")
        try write("b\n", to: "b.txt")
        try await commitAll("第二条")
        let before = try await repository.log(limit: 10).commits
        let beforeHash = before[0].hash

        let result = try await repository.rewordCommit(hash: beforeHash, message: "改后的信息\n\n正文也保留")
        XCTAssertEqual(result.exitCode, 0, "改写应成功：\(result.stderr)")

        let after = try await repository.log(limit: 10).commits
        XCTAssertEqual(after.count, before.count, "amend 不应增减提交")
        XCTAssertEqual(after[0].subject, "改后的信息")
        XCTAssertEqual(after[0].body, "正文也保留")
        XCTAssertNotEqual(after[0].hash, beforeHash, "amend 会产生新的提交号")
        // 之前的提交不动
        XCTAssertEqual(after[1].hash, before[1].hash)
    }

    /// 改写历史提交：走交互式 rebase，之后的提交全部重写
    func testRewordHistoricalCommitRebasesFollowingOnes() async throws {
        try write("1\n", to: "a.txt")
        try await commitAll("第一版")
        try write("2\n", to: "a.txt")
        try await commitAll("第二版")
        try write("3\n", to: "a.txt")
        try await commitAll("第三版")
        let before = try await repository.log(limit: 10).commits
        XCTAssertEqual(before.count, 3)
        let target = before[1] // 中间那条

        let result = try await repository.rewordCommit(hash: target.hash, message: "第二版（改写）")
        XCTAssertEqual(result.exitCode, 0, "rebase 应成功：\(result.stderr)")

        let after = try await repository.log(limit: 10).commits
        XCTAssertEqual(after.count, before.count, "改写信息不应增减提交")
        XCTAssertEqual(after[1].subject, "第二版（改写）")
        XCTAssertEqual(after[2].subject, "第一版", "更早的提交不动")
        // 目标之后（含目标）的提交号全部变化
        XCTAssertNotEqual(after[1].hash, before[1].hash)
        XCTAssertNotEqual(after[0].hash, before[0].hash)
        XCTAssertEqual(after[2].hash, before[2].hash, "目标之前的提交号不变")

        // 内容必须原样保留
        let content = try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8)
        XCTAssertEqual(content, "3\n")
    }

    /// 目标之后有合并提交时必须拒绝，否则交互式 rebase 会把合并压平
    func testRewordRefusesWhenMergeCommitFollows() async throws {
        try write("base\n", to: "a.txt")
        try await commitAll("初始")
        _ = try await repository.createBranch("side", checkout: true)
        try write("side\n", to: "b.txt")
        try await commitAll("侧分支")
        _ = try await repository.checkout(branch: "main")
        try write("main\n", to: "c.txt")
        try await commitAll("主分支")
        _ = try await repository.merge("side") // 产生合并提交
        let before = try await repository.log(limit: 10).commits
        let oldCommit = before.last! // 合并之前的提交

        do {
            _ = try await repository.rewordCommit(hash: oldCommit.hash, message: "不该成功")
            XCTFail("改写合并之后的提交必须拒绝")
        } catch let error as GitError {
            XCTAssertTrue(String(describing: error).contains("合并"), "错误信息要说明原因：\(error)")
        }

        let after = try await repository.log(limit: 10).commits
        XCTAssertEqual(after.map(\.hash), before.map(\.hash), "拒绝后历史不能有任何变化")
    }
}

extension GitFeatureIntegrationTests {
    // MARK: - 远程管理

    func testRemoteCRUDRoundtrip() async throws {
        // 初始为空
        let initial = try await repository.remotes()
        XCTAssertEqual(initial.count, 0)

        try await repository.addRemote(name: "origin", url: "/tmp/fake-origin.git")
        try await repository.addRemote(name: "mirror", url: "/tmp/fake-mirror.git")

        var list = try await repository.remotes()
        XCTAssertEqual(list.map(\.name), ["mirror", "origin"])
        XCTAssertEqual(list[0].fetchURL, "/tmp/fake-mirror.git")
        XCTAssertEqual(list[0].pushURL, "/tmp/fake-mirror.git")

        // 改 URL：fetch 与 push 都要变
        try await repository.setRemoteURL(name: "origin", url: "/tmp/new-origin.git")
        list = try await repository.remotes()
        XCTAssertEqual(list[0].name, "mirror")
        XCTAssertEqual(list[0].fetchURL, "/tmp/fake-mirror.git")
        XCTAssertEqual(list[1].name, "origin")
        XCTAssertEqual(list[1].fetchURL, "/tmp/new-origin.git")
        XCTAssertEqual(list[1].pushURL, "/tmp/new-origin.git", "改 URL 要同时改 fetch 与 push")

        // 重命名
        try await repository.renameRemote(from: "mirror", to: "upstream")
        list = try await repository.remotes()
        XCTAssertEqual(list.map(\.name), ["origin", "upstream"])

        // 删除
        try await repository.removeRemote(name: "upstream")
        list = try await repository.remotes()
        XCTAssertEqual(list.map(\.name), ["origin"])
    }

    func testRemoteAddRejectsInvalidName() async throws {
        do {
            _ = try await repository.addRemote(name: "", url: "/tmp/x.git")
            XCTFail("空名字必须拒绝")
        } catch { /* 预期 */ }
        do {
            _ = try await repository.addRemote(name: "a b", url: "/tmp/x.git")
            XCTFail("带空格的名字必须拒绝")
        } catch { /* 预期 */ }
    }

    // MARK: - 搁置

    func testShelveRestoresWorktreeAndCanUnshelve() async throws {
        try write("原始内容\n", to: "a.txt")
        try write("第二行\n", to: "b.txt")
        try await commitAll("初始")

        try write("改过的内容\n", to: "a.txt")

        _ = try await repository.shelve(name: "实验1")

        // 搁置后文件回到 HEAD 状态
        let content = try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8)
        XCTAssertEqual(content, "原始内容\n", "搁置后工作区应恢复")

        let shelves = await repository.shelves()
        XCTAssertEqual(shelves.count, 1)
        XCTAssertEqual(shelves[0].name, "实验1")
        XCTAssertEqual(shelves[0].paths, ["a.txt"])

        // 应用回来
        let result = try await repository.unshelve(name: "实验1")
        XCTAssertEqual(result.exitCode, 0, "应用应成功：\(result.stderr)")
        let restored = try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8)
        XCTAssertEqual(restored, "改过的内容\n", "应用货架应恢复改动")

        // 货架保留，可删除
        let after = await repository.shelves()
        XCTAssertEqual(after.count, 1, "应用不删除货架")
        _ = try await repository.deleteShelve(name: "实验1")
        let final = await repository.shelves()
        XCTAssertEqual(final.count, 0)
    }

    func testShelveRejectsEmptyWorktreeAndDuplicateName() async throws {
        try write("内容\n", to: "a.txt")
        try await commitAll("初始")

        // 没有改动
        do {
            _ = try await repository.shelve(name: "空的")
            XCTFail("没有改动必须拒绝")
        } catch { /* 预期 */ }

        try write("改动\n", to: "a.txt")
        _ = try await repository.shelve(name: "同名")
        do {
            _ = try await repository.shelve(name: "同名")
            XCTFail("重名必须拒绝")
        } catch { /* 预期 */ }
    }

    // MARK: - 二分查找

    func testBisectFindsFirstBadCommit() async throws {
        for index in 1...5 {
            try write("版本 \(index)\n", to: "n.txt")
            try await commitAll("第 \(index) 版")
        }
        // 日志从新到旧，反转成从旧到新：[v1, v2, v3, v4, v5]
        let commits = Array(try await repository.log(limit: 10).commits.reversed())
        XCTAssertEqual(commits.count, 5)
        // 第 3 版开始是坏的：good = v2，bad = v5
        let goodHash = commits[1].hash
        let badHash = commits[4].hash

        let start = try await repository.bisectStart(bad: badHash, good: goodHash)
        XCTAssertEqual(start.exitCode, 0, "开始二分应成功：\(start.stderr)")

        let badSet = Set([commits[2].hash, commits[3].hash, commits[4].hash])
        var state = await repository.bisectState()
        XCTAssertTrue(state.inProgress)

        // 模拟人工判定：git 每次切到一个提交，按它的真实好坏回答
        var rounds = 0
        while state.inProgress && rounds < 5 {
            let current = state.currentHash
            let isBad = badSet.contains(current)
            let answer = isBad ? try await repository.bisectBad() : try await repository.bisectGood()
            XCTAssertEqual(answer.exitCode, 0, "回答应成功：\(answer.stderr)")
            state = await repository.bisectState()
            rounds += 1
        }

        XCTAssertNotNil(state.conclusion, "回答足够多后应得出结论：\(state.logText)")
        XCTAssertTrue(state.conclusion?.hasPrefix("# first bad commit") == true)
        // 结论里的提交号应是 v3
        if let conclusion = state.conclusion {
            XCTAssertTrue(conclusion.contains(commits[2].hash.prefix(8)),
                          "结论应指向 v3：\(conclusion)")
        }

        let reset = try await repository.bisectReset()
        XCTAssertEqual(reset.exitCode, 0)
        let final = await repository.bisectState()
        XCTAssertFalse(final.inProgress, "reset 后不应再处于二分状态")
    }
}
