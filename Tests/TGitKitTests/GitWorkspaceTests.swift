import XCTest
@testable import TGitKit

/// 克隆与初始化：不依附于已有仓库的两个入口。
final class GitWorkspaceTests: XCTestCase {

    private var sandbox: URL!
    private var executor: GitExecutor!

    override func setUp() async throws {
        try await super.setUp()
        guard let executor = GitExecutor() else {
            throw XCTSkip("本机找不到 git，跳过集成测试")
        }
        self.executor = executor
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("tgit-ws-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let sandbox { try? FileManager.default.removeItem(at: sandbox) }
        try await super.tearDown()
    }

    private func makeSourceRepo() async throws -> URL {
        let source = sandbox.appendingPathComponent("source", isDirectory: true)
        _ = try await executor.run(["init", "-q", "-b", "main", source.path])
        _ = try await executor.run(["config", "user.name", "T"], in: source)
        _ = try await executor.run(["config", "user.email", "t@e"], in: source)
        try "hello\n".write(to: source.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        _ = try await executor.run(["add", "-A"], in: source)
        _ = try await executor.run(["commit", "-qm", "初始"], in: source)
        return source
    }

    func testCloneLocalRepository() async throws {
        let source = try await makeSourceRepo()
        let target = sandbox.appendingPathComponent("cloned", isDirectory: true)
        let workspace = GitWorkspace(executor: executor)

        var request = GitWorkspace.CloneRequest(url: source.path, destination: target)
        request.branch = "main"

        let result = try await workspace.clone(request)
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.appendingPathComponent("a.txt").path))
        let isRepo = await workspace.isRepository(target)
        XCTAssertTrue(isRepo)
    }

    func testInitializeEmptyDirectory() async throws {
        let directory = sandbox.appendingPathComponent("fresh", isDirectory: true)
        let workspace = GitWorkspace(executor: executor)
        let result = try await workspace.initialize(at: directory, initialBranch: "trunk")
        XCTAssertEqual(result.exitCode, 0, result.stderr)

        let isRepo = await workspace.isRepository(directory)
        XCTAssertTrue(isRepo)

        let head = try await executor.run(["symbolic-ref", "--short", "HEAD"], in: directory)
        XCTAssertEqual(head.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines), "trunk")
    }

    func testCheckPatchRejectsGarbage() async throws {
        let repo = try await makeSourceRepo()
        let patch = sandbox.appendingPathComponent("bad.patch")
        try "这不是补丁\n".write(to: patch, atomically: true, encoding: .utf8)

        let workspace = GitWorkspace(executor: executor)
        let check = try await workspace.checkPatch(patch, in: repo)
        XCTAssertFalse(check.ok)
        XCTAssertFalse(check.output.isEmpty)
    }
}
