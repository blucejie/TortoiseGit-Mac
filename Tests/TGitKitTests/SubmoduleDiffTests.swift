import XCTest
@testable import TGitKit
import TGitCore

/// 子模块差异的判定逻辑与真实 git 行为。
///
/// 判定部分是纯函数，覆盖所有分支；"取提交说明牌"与"祖先关系"只能问真 git，
/// 所以在临时仓库里真建一个子模块跑一遍。
final class SubmoduleDiffTests: XCTestCase {

    // MARK: - 判定（纯函数）

    func testBothSidesMissingIsUnknown() {
        XCTAssertEqual(SubmoduleChangeKind.classify(from: nil, to: nil), .unknown)
    }

    func testAddedSubmodule() {
        XCTAssertEqual(SubmoduleChangeKind.classify(from: nil, to: "aaaa"), .newSubmodule)
    }

    func testDeletedSubmodule() {
        XCTAssertEqual(SubmoduleChangeKind.classify(from: "aaaa", to: nil), .deletedSubmodule)
    }

    func testSameCommit() {
        XCTAssertEqual(SubmoduleChangeKind.classify(from: "aaaa", to: "aaaa"), .sameCommit)
    }

    func testFastForwardWhenFromIsAncestor() {
        let kind = SubmoduleChangeKind.classify(from: "old", to: "new") { a, b in
            a == "old" && b == "new"
        }
        XCTAssertEqual(kind, .fastForward)
    }

    func testRewindWhenToIsAncestor() {
        let kind = SubmoduleChangeKind.classify(from: "new", to: "old") { a, b in
            a == "old" && b == "new"
        }
        XCTAssertEqual(kind, .rewind)
    }

    func testFallsBackToDateWhenNoAncestorRelation() {
        let older = Date(timeIntervalSince1970: 1000)
        let newer = Date(timeIntervalSince1970: 2000)
        let forward = SubmoduleChangeKind.classify(from: "a", to: "b",
                                                   isAncestor: { _, _ in false },
                                                   fromDate: older, toDate: newer)
        XCTAssertEqual(forward, .newerCommit)
        let backward = SubmoduleChangeKind.classify(from: "b", to: "a",
                                                    isAncestor: { _, _ in false },
                                                    fromDate: newer, toDate: older)
        XCTAssertEqual(backward, .olderCommit)
    }

    func testDivergedWhenBothObjectsReadableButUnrelated() {
        // 两侧对象都在、互不为祖先、时间相同 ⇒ 只能是"分叉到了另一条线"
        let same = Date(timeIntervalSince1970: 1000)
        let kind = SubmoduleChangeKind.classify(from: "a", to: "b",
                                                isAncestor: { _, _ in false },
                                                fromDate: same, toDate: same)
        XCTAssertEqual(kind, .diverged)
    }

    func testUnknownWhenObjectsUnavailable() {
        // 子模块没初始化：拿不到祖先关系也拿不到时间
        let kind = SubmoduleChangeKind.classify(from: "a", to: "b")
        XCTAssertEqual(kind, .unknown)
    }

    func testSummaryMentionsCommitCount() {
        let diff = SubmoduleDiff(path: "lib",
                                 fromLabel: "索引",
                                 toLabel: "当前检出",
                                 from: nil, to: nil,
                                 kind: .fastForward,
                                 isDirty: false,
                                 commitCount: 3)
        XCTAssertEqual(diff.summary, "快进（当前落后 3 个提交）")
    }

    func testPlaceholderKeepsFullHashButIsUnavailable() {
        let hash = String(repeating: "a", count: 40)
        let commit = SubmoduleCommit.placeholder(hash: hash)
        XCTAssertEqual(commit.hash, hash)
        XCTAssertEqual(commit.shortHash, "aaaaaaa")
        XCTAssertFalse(commit.isAvailable)
        XCTAssertEqual(commit.displayTitle, "（子模块里没有这个提交，先更新子模块）")
    }

    func testDescribeLabelStripsNamespaceAndDropsBareHash() {
        func commit(_ describe: String, available: Bool = true) -> SubmoduleCommit {
            SubmoduleCommit(hash: "abcdef1234", shortHash: "abcdef1", subject: "改动",
                            author: "作者", date: nil, describe: describe, isAvailable: available)
        }
        XCTAssertEqual(commit("tags/v2.0").describeLabel, "v2.0")
        XCTAssertEqual(commit("heads/main").describeLabel, "main")
        XCTAssertEqual(commit("remotes/origin/main").describeLabel, "origin/main")
        XCTAssertEqual(commit("v2.0-3-gabcdef1").describeLabel, "v2.0-3-gabcdef1")
        XCTAssertEqual(commit("abcdef1").describeLabel, "", "只有短 hash 时不必重复显示")
        XCTAssertEqual(commit("abcdef1234").describeLabel, "")
        XCTAssertEqual(commit("tags/v2.0", available: false).describeLabel, "")
        XCTAssertEqual(commit("").describeLabel, "")
    }

    // MARK: - 真实 git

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
            .appendingPathComponent("tgit-submodule-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try await executor.run(["init", "-q", "-b", "main", root.path])
        _ = try await executor.run(["config", "user.name", "测试用户"], in: root)
        _ = try await executor.run(["config", "user.email", "test@example.com"], in: root)
        _ = try await executor.run(["config", "commit.gpgsign", "false"], in: root)
        _ = try await executor.run(["config", "protocol.file.allow", "always"], in: root)
        repository = GitRepository(root: root, executor: executor)
    }

    override func tearDown() async throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        try await super.tearDown()
    }

    /// 建一个有两个提交的子仓库，返回 (路径, 第一个提交, 第二个提交)
    private func makeSubRepository() async throws -> (url: URL, first: String, second: String) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tgit-sub-src-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        _ = try await executor.run(["init", "-q", "-b", "main", url.path])
        _ = try await executor.run(["config", "user.name", "子模块作者"], in: url)
        _ = try await executor.run(["config", "user.email", "sub@example.com"], in: url)
        _ = try await executor.run(["config", "commit.gpgsign", "false"], in: url)

        try "第一版\n".write(to: url.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        _ = try await executor.run(["add", "-A"], in: url)
        _ = try await executor.run(["commit", "-q", "-m", "子模块第一个提交"], in: url)
        let first = try await revParse(["rev-parse", "HEAD"], in: url)

        try "第二版\n".write(to: url.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        _ = try await executor.run(["add", "-A"], in: url)
        _ = try await executor.run(["commit", "-q", "-m", "子模块第二个提交"], in: url)
        let second = try await revParse(["rev-parse", "HEAD"], in: url)
        return (url, first, second)
    }

    private func revParse(_ arguments: [String], in directory: URL) async throws -> String {
        let result = try await executor.run(arguments, in: directory, timeout: 30)
        XCTAssertEqual(result.exitCode, 0, "\(arguments) 失败：\(result.stderr)")
        return result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testDetectsRewindInRealSubmodule() async throws {
        let source = try await makeSubRepository()
        defer { try? FileManager.default.removeItem(at: source.url) }

        let added = try await executor.run(["-c", "protocol.file.allow=always", "submodule", "add", source.url.path, "lib"],
                                           in: root, timeout: 300)
        XCTAssertEqual(added.exitCode, 0, "添加子模块失败：\(added.stderr)")
        _ = try await executor.run(["commit", "-q", "-m", "加入子模块"], in: root)

        // 索引里记录的是第二个提交；把子模块退回第一个提交 ⇒ 应该判定为"回退 1 个提交"
        _ = try await executor.run(["checkout", "-q", source.first],
                                   in: root.appendingPathComponent("lib"), timeout: 60)

        let diff = await repository.submoduleDiff(path: "lib", from: ":", to: nil)
        XCTAssertEqual(diff.kind, .rewind, "索引比检出更新，应判定为回退")
        XCTAssertEqual(diff.commitCount, 1)
        XCTAssertEqual(diff.from?.hash, source.second)
        XCTAssertEqual(diff.to?.hash, source.first)
        XCTAssertEqual(diff.fromLabel, "索引")
        XCTAssertEqual(diff.toLabel, "当前检出")
        XCTAssertEqual(diff.from?.subject, "子模块第二个提交")
        XCTAssertTrue(diff.from?.isAvailable == true)
    }

    func testDirtyWorktreeIsReported() async throws {
        let source = try await makeSubRepository()
        defer { try? FileManager.default.removeItem(at: source.url) }
        _ = try await executor.run(["-c", "protocol.file.allow=always", "submodule", "add", source.url.path, "lib"], in: root, timeout: 300)
        _ = try await executor.run(["commit", "-q", "-m", "加入子模块"], in: root)

        let clean = await repository.submoduleDiff(path: "lib", from: ":", to: nil)
        XCTAssertFalse(clean.isDirty)
        XCTAssertEqual(clean.kind, .sameCommit)

        try "改脏\n".write(to: root.appendingPathComponent("lib/file.txt"),
                           atomically: true, encoding: .utf8)
        let dirty = await repository.submoduleDiff(path: "lib", from: ":", to: nil)
        XCTAssertTrue(dirty.isDirty, "子模块工作区有改动时要报脏")
    }

    func testUninitializedSubmoduleDegradesGracefully() async throws {
        let source = try await makeSubRepository()
        defer { try? FileManager.default.removeItem(at: source.url) }
        _ = try await executor.run(["-c", "protocol.file.allow=always", "submodule", "add", source.url.path, "lib"], in: root, timeout: 300)
        _ = try await executor.run(["commit", "-q", "-m", "加入子模块"], in: root)
        _ = try await executor.run(["submodule", "deinit", "-f", "lib"], in: root, timeout: 120)

        // 反初始化后对象读不到：不能抛错，只能退化成"只有 hash"
        let diff = await repository.submoduleDiff(path: "lib", from: ":", to: nil)
        XCTAssertEqual(diff.kind, .unknown)
        XCTAssertNotNil(diff.from?.hash)
        XCTAssertFalse(diff.isDirty)
    }
}
