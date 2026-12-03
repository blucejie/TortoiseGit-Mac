import XCTest
@testable import TGitKit
import TGitCore

/// 增量扫描：`git status -- <paths>` 之后把结果并进上一次的全量结果。
///
/// 合并逻辑比扫描本身更容易错：文件改回干净、未跟踪文件被删掉，git 的局部输出里
/// 都不会出现任何记录，"消失"只能靠先删后填表现出来。
final class IncrementalScanTests: XCTestCase {

    // MARK: - 合并

    func testMergeDropsStaleEntryAndKeepsOthers() {
        let base: [String: OverlayState] = [
            "/repo/a.txt": .modified,
            "/repo/dir/b.txt": .modified,
            "/repo/dir/c.txt": .unversioned,
        ]
        let merged = StatusEngine.merge(fileStates: base,
                                        partial: [:],
                                        replacingPaths: ["/repo/a.txt"])
        XCTAssertNil(merged["/repo/a.txt"], "改回干净的文件必须从结果里消失")
        XCTAssertEqual(merged["/repo/dir/b.txt"], .modified)
        XCTAssertEqual(merged["/repo/dir/c.txt"], .unversioned)
    }

    func testMergeReplacesWholeSubtree() {
        let base: [String: OverlayState] = [
            "/repo/dir/b.txt": .modified,
            "/repo/dir/deep/c.txt": .unversioned,
            "/repo/other.txt": .added,
        ]
        let merged = StatusEngine.merge(fileStates: base,
                                        partial: ["/repo/dir/deep/c.txt": .modified],
                                        replacingPaths: ["/repo/dir"])
        XCTAssertNil(merged["/repo/dir/b.txt"], "目录被覆盖时，目录下的旧条目要一起清掉")
        XCTAssertEqual(merged["/repo/dir/deep/c.txt"], .modified, "同一路径以新结果为准")
        XCTAssertEqual(merged["/repo/other.txt"], .added, "覆盖范围外的条目不能动")
    }

    /// 前缀相同但不是同一层目录（`/repo/dir2` 不该被 `/repo/dir` 波及）。
    func testMergeDoesNotMatchSiblingWithSamePrefix() {
        let base: [String: OverlayState] = ["/repo/dir2/x.txt": .modified]
        let merged = StatusEngine.merge(fileStates: base,
                                        partial: [:],
                                        replacingPaths: ["/repo/dir"])
        XCTAssertEqual(merged["/repo/dir2/x.txt"], .modified)
    }

    func testRelativePathRejectsRootAndOutsiders() {
        XCTAssertNil(StatusEngine.relativePath("/repo", rootPath: "/repo"))
        XCTAssertNil(StatusEngine.relativePath("/other/a.txt", rootPath: "/repo"))
        XCTAssertEqual(StatusEngine.relativePath("/repo/a.txt", rootPath: "/repo"), "a.txt")
        XCTAssertEqual(StatusEngine.relativePath("/repo/dir/b.txt", rootPath: "/repo"), "dir/b.txt")
    }
}

/// 真实 git 的增量扫描。逻辑对不对最终得看 git 自己的输出。
final class IncrementalScanIntegrationTests: XCTestCase {

    private var root: URL!
    private var executor: GitExecutor!
    private var engine: StatusEngine!

    override func setUp() async throws {
        try await super.setUp()
        guard let executor = GitExecutor() else {
            throw XCTSkip("本机找不到 git，跳过集成测试")
        }
        self.executor = executor
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tgit-incr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try await executor.run(["init", "-q", "-b", "main", root.path])
        _ = try await executor.run(["config", "user.name", "测试用户"], in: root)
        _ = try await executor.run(["config", "user.email", "test@example.com"], in: root)
        _ = try await executor.run(["config", "commit.gpgsign", "false"], in: root)
        engine = StatusEngine(executor: executor)
    }

    override func tearDown() async throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        try await super.tearDown()
    }

    private func write(_ content: String, to relative: String) throws -> String {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private func commitAll(_ message: String) async throws {
        _ = try await executor.run(["add", "-A"], in: root)
        let result = try await executor.runWithStdin(["commit", "-F", "-"], input: message, in: root)
        XCTAssertEqual(result.exitCode, 0, "提交失败：\(result.stderr)")
    }

    func testIncrementalScanReportsOnlyChangedPath() async throws {
        try write("a\n", to: "a.txt")
        try write("b\n", to: "dir/b.txt")
        try await commitAll("初始")

        let clean = try await engine.scan(root: root)
        XCTAssertTrue(clean.fileStates.isEmpty, "刚提交完应该是干净的")
        XCTAssertFalse(clean.isIncremental)

        let aPath = try write("a changed\n", to: "a.txt")
        let status = try await engine.scan(root: root, paths: [aPath], base: clean)

        XCTAssertTrue(status.isIncremental)
        XCTAssertEqual(status.fileStates[aPath], .modified)
        XCTAssertEqual(status.directoryStates.count, 0, "只有一个顶层文件改动，不该产生目录角标")
        XCTAssertEqual(status.branch, clean.branch, "增量扫描不能把分支信息丢掉")
    }

    func testIncrementalScanRemovesStaleEntryAfterRevert() async throws {
        try write("a\n", to: "a.txt")
        try write("b\n", to: "dir/b.txt")
        try await commitAll("初始")

        let clean = try await engine.scan(root: root)
        let bPath = try write("b changed\n", to: "dir/b.txt")
        let dirty = try await engine.scan(root: root, paths: [bPath], base: clean)
        XCTAssertEqual(dirty.fileStates[bPath], .modified)
        XCTAssertEqual(dirty.directoryStates[root.appendingPathComponent("dir").resolvingSymlinksInPath().path],
                       .modified, "父目录要跟着冒泡")

        _ = try await executor.run(["checkout", "--", "dir/b.txt"], in: root)
        let reverted = try await engine.scan(root: root, paths: [bPath], base: dirty)
        XCTAssertTrue(reverted.fileStates.isEmpty, "改回去之后旧条目必须消失")
        XCTAssertTrue(reverted.directoryStates.isEmpty, "目录角标也要跟着消失，否则 Finder 里一直挂着绿勾")
    }

    func testIncrementalScanSeesNewUntrackedFile() async throws {
        try write("a\n", to: "a.txt")
        try await commitAll("初始")
        let clean = try await engine.scan(root: root)

        let newPath = try write("x\n", to: "new/file.txt")
        let status = try await engine.scan(root: root, paths: [newPath], base: clean)

        XCTAssertEqual(status.fileStates[newPath], .unversioned)
        let dir = root.appendingPathComponent("new").resolvingSymlinksInPath().path
        XCTAssertEqual(status.directoryStates[dir], .unversioned)
    }

    /// 忽略目录里的改动不进 pathspec（协调器会过滤掉），即便如此也不能把忽略条目的角标删掉。
    func testIncrementalScanKeepsIgnoredDirectoryEntry() async throws {
        try write("build/\n", to: ".gitignore")
        try write("a\n", to: "a.txt")
        try await commitAll("初始")
        let ignoredFile = try write("x\n", to: "build/out.js")

        let clean = try await engine.scan(root: root)
        let buildDir = root.appendingPathComponent("build").resolvingSymlinksInPath().path
        XCTAssertEqual(clean.fileStates[buildDir], .ignored)

        let status = try await engine.scan(root: root, paths: [ignoredFile], base: clean)
        XCTAssertEqual(status.fileStates[buildDir], .ignored, "忽略目录的角标不能因为内部改动而消失")
    }
}

/// 扫描范围判定：全是边界条件，单测比实机撞运气靠谱。
final class StatusScanScopeTests: XCTestCase {

    private func base(_ states: [String: OverlayState] = [:]) -> RepoStatus {
        RepoStatus(root: URL(fileURLWithPath: "/repo", isDirectory: true),
                   fileStates: states,
                   directoryStates: [:],
                   generatedAt: Date(),
                   duration: 0,
                   exitCode: 0,
                   branch: "main")
    }

    func testSingleFileBecomesPartial() {
        let decision = StatusScanScope.decide(changedPaths: ["/repo/a.txt"], root: "/repo", base: base())
        XCTAssertEqual(decision, .partial(["/repo/a.txt"]))
    }

    func testGitDirectoryForcesFull() {
        XCTAssertEqual(StatusScanScope.decide(changedPaths: ["/repo/.git/index"], root: "/repo", base: base()), .full)
        XCTAssertEqual(StatusScanScope.decide(changedPaths: ["/repo/.git"], root: "/repo", base: base()), .full)
    }

    func testIgnoreRuleChangeForcesFull() {
        XCTAssertEqual(StatusScanScope.decide(changedPaths: ["/repo/.gitignore"], root: "/repo", base: base()), .full)
        XCTAssertEqual(StatusScanScope.decide(changedPaths: ["/repo/sub/.gitignore"], root: "/repo", base: base()), .full)
        XCTAssertEqual(StatusScanScope.decide(changedPaths: ["/repo/.gitattributes"], root: "/repo", base: base()), .full)
    }

    func testOutsideRepoForcesFull() {
        XCTAssertEqual(StatusScanScope.decide(changedPaths: ["/elsewhere/a.txt"], root: "/repo", base: base()), .full)
        XCTAssertEqual(StatusScanScope.decide(changedPaths: ["/repo"], root: "/repo", base: base()), .full)
    }

    func testChangeInsideIgnoredDirectoryIsSkipped() {
        let states = ["/repo/node_modules": OverlayState.ignored]
        let decision = StatusScanScope.decide(changedPaths: ["/repo/node_modules/pkg/a.js"],
                                              root: "/repo", base: base(states))
        XCTAssertEqual(decision, .nothing, "IDE 自动写 node_modules 不该触发任何扫描")
    }

    func testIgnoredDirectoryItselfStillScanned() {
        let states = ["/repo/node_modules": OverlayState.ignored]
        let decision = StatusScanScope.decide(changedPaths: ["/repo/node_modules"],
                                              root: "/repo", base: base(states))
        XCTAssertEqual(decision, .partial(["/repo/node_modules"]))
    }

    func testTooManyPathsFallBackToFull() {
        let many = (0..<(StatusScanScope.pathLimit + 1)).map { "/repo/dir/f\($0).txt" }
        XCTAssertEqual(StatusScanScope.decide(changedPaths: many, root: "/repo", base: base()), .full)
    }

    func testNoBaseMeansFull() {
        XCTAssertEqual(StatusScanScope.decide(changedPaths: ["/repo/a.txt"], root: "/repo", base: nil), .full)
    }
}
