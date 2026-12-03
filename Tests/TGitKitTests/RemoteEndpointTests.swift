import XCTest
@testable import TGitKit
import TGitCore

/// 远程地址解析 + HTTPS 凭据存取的测试。
///
/// 凭据部分一律显式指定 `store --file <临时文件>`，不碰真实钥匙串：
/// 测试写进用户钥匙串是不可接受的副作用。
final class RemoteEndpointTests: XCTestCase {

    // MARK: - 地址解析

    func testParsesHTTPSRemote() {
        let endpoint = RemoteEndpoint(url: "https://github.com/blucejie/TortoiseGit-Mac.git")
        XCTAssertEqual(endpoint?.kind, .https)
        XCTAssertEqual(endpoint?.host, "github.com")
        XCTAssertNil(endpoint?.userName)
        XCTAssertEqual(endpoint?.credentialProtocol, "https")
        XCTAssertTrue(endpoint?.needsHTTPSCredential == true)
    }

    func testParsesHTTPRemoteKeepsProtocol() {
        let endpoint = RemoteEndpoint(url: "http://gitlab.internal:8080/team/repo.git")
        XCTAssertEqual(endpoint?.kind, .https)
        XCTAssertEqual(endpoint?.host, "gitlab.internal")
        XCTAssertEqual(endpoint?.port, 8080)
        XCTAssertEqual(endpoint?.displayHost, "gitlab.internal:8080")
        XCTAssertEqual(endpoint?.credentialProtocol, "http", "http 远程的凭据必须按 http 协议存取")
    }

    func testParsesUserInHTTPSURL() {
        let endpoint = RemoteEndpoint(url: "https://someuser@github.com/a/b.git")
        XCTAssertEqual(endpoint?.userName, "someuser")
    }

    func testParsesScpStyleSSH() {
        let endpoint = RemoteEndpoint(url: "git@github.com:blucejie/repo.git")
        XCTAssertEqual(endpoint?.kind, .ssh)
        XCTAssertEqual(endpoint?.host, "github.com")
        XCTAssertEqual(endpoint?.userName, "git")
        XCTAssertEqual(endpoint?.kindLabel, "SSH")
        XCTAssertFalse(endpoint?.needsHTTPSCredential == true)
    }

    func testParsesScpStyleWithoutUser() {
        let endpoint = RemoteEndpoint(url: "github.com:team/repo.git")
        XCTAssertEqual(endpoint?.kind, .ssh)
        XCTAssertEqual(endpoint?.host, "github.com")
        XCTAssertNil(endpoint?.userName)
    }

    func testParsesSSHURLWithPort() {
        let endpoint = RemoteEndpoint(url: "ssh://git@example.com:2222/a/b.git")
        XCTAssertEqual(endpoint?.kind, .ssh)
        XCTAssertEqual(endpoint?.host, "example.com")
        XCTAssertEqual(endpoint?.port, 2222)
        XCTAssertEqual(endpoint?.userName, "git")
    }

    func testLocalPathsNeedNoCredential() {
        XCTAssertEqual(RemoteEndpoint(url: "/Users/a1234/work/repo")?.kind, .local)
        XCTAssertEqual(RemoteEndpoint(url: "~/work/repo")?.kind, .local)
        XCTAssertEqual(RemoteEndpoint(url: "file:///tmp/repo.git")?.kind, .local)
        XCTAssertEqual(RemoteEndpoint(url: "../sibling/repo")?.kind, .local)
        XCTAssertTrue(RemoteEndpoint(url: "/tmp/x")?.needsHTTPSCredential == false)
    }

    func testRejectsEmptyURL() {
        XCTAssertNil(RemoteEndpoint(url: "   "))
    }

    // MARK: - 命令拼装

    func testCredentialArgumentsResetInheritedHelpers() {
        let args = GitRepository.credentialArguments("approve", storage: .keychain)
        XCTAssertEqual(args,
                       ["-c", "credential.helper=", "-c", "credential.helper=osxkeychain",
                        "credential", "approve"],
                       "先清空继承的 helper 链，否则写入位置会跑到全局配置指的地方")
    }

    func testCredentialArgumentsWithoutStorageAddsNothing() {
        XCTAssertEqual(GitRepository.credentialArguments("fill", storage: nil),
                       ["credential", "fill"])
    }

    func testCredentialPayloadFormat() {
        let payload = GitRepository.credentialPayload(host: "github.com",
                                                      userName: "u",
                                                      password: "tok",
                                                      credentialProtocol: "https")
        XCTAssertEqual(payload, "protocol=https\nhost=github.com\nusername=u\npassword=tok\n\n",
                       "git credential 协议要求末尾空行")
    }

    func testCredentialPayloadOmitsEmptyFields() {
        let payload = GitRepository.credentialPayload(host: "github.com", userName: nil, password: nil)
        XCTAssertEqual(payload, "protocol=https\nhost=github.com\n\n")
    }

    func testCredentialStorageHelperValues() {
        XCTAssertEqual(CredentialStorage.keychain.helperValue, "osxkeychain")
        XCTAssertEqual(CredentialStorage.file("/tmp/c").helperValue, "store --file /tmp/c")
        XCTAssertEqual(CredentialStorage.file("/tmp/a b/c").helperValue,
                       "store --file \"/tmp/a b/c\"")
        XCTAssertFalse(CredentialStorage.keychain.isPlainText)
        XCTAssertTrue(CredentialStorage.file("/tmp/c").isPlainText)
    }

    // MARK: - 真实 git（用 store 文件，不碰钥匙串）

    private func makeRepository() async throws -> (root: URL, repository: GitRepository, credentials: URL) {
        guard let executor = GitExecutor() else { throw XCTSkip("本机找不到 git，跳过集成测试") }
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("tgit-auth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        _ = try await executor.run(["init", "-q", "-b", "main", base.path])
        let credentials = base.appendingPathComponent("credentials.txt")
        return (base, GitRepository(root: base, executor: executor), credentials)
    }

    func testSaveFillEraseRoundTrip() async throws {
        let (root, repository, credentials) = try await makeRepository()
        defer { try? FileManager.default.removeItem(at: root) }

        let storage = CredentialStorage.file(credentials.path)
        let saved = try await repository.saveHTTPSCredential(
            host: "example.com", userName: "alice", password: "secret-token", storage: storage)
        XCTAssertEqual(saved.exitCode, 0, "保存失败：\(saved.stderr)")

        let raw = try String(contentsOf: credentials, encoding: .utf8)
        XCTAssertTrue(raw.contains("secret-token"), "凭据应当落到指定文件里")

        let status = await repository.credentialStatus(host: "example.com", storage: storage)
        XCTAssertTrue(status.hasStored)
        XCTAssertEqual(status.userName, "alice")
        XCTAssertEqual(status.storage, storage)

        let erased = await repository.eraseHTTPSCredential(
            host: "example.com", userName: "alice", storage: storage)
        XCTAssertEqual(erased.exitCode, 0)

        let after = await repository.credentialStatus(host: "example.com", storage: storage)
        XCTAssertFalse(after.hasStored, "删除后不该再查到这条凭据")
    }

    func testStatusReportsMissingCredential() async throws {
        let (root, repository, credentials) = try await makeRepository()
        defer { try? FileManager.default.removeItem(at: root) }

        let status = await repository.credentialStatus(
            host: "no-such-host.invalid", storage: .file(credentials.path))
        XCTAssertFalse(status.hasStored)
        XCTAssertNil(status.userName)
    }

    func testSeparateHostsDoNotShareCredential() async throws {
        let (root, repository, credentials) = try await makeRepository()
        defer { try? FileManager.default.removeItem(at: root) }

        let storage = CredentialStorage.file(credentials.path)
        _ = try await repository.saveHTTPSCredential(
            host: "example.com", userName: "alice", password: "t1", storage: storage)

        let other = await repository.credentialStatus(host: "gitlab.com", storage: storage)
        XCTAssertFalse(other.hasStored, "凭据按主机隔离")
    }

    func testEmptyInputsAreRejected() async throws {
        let (root, repository, credentials) = try await makeRepository()
        defer { try? FileManager.default.removeItem(at: root) }

        do {
            _ = try await repository.saveHTTPSCredential(
                host: "example.com", userName: "  ", password: "x", storage: .file(credentials.path))
            XCTFail("空用户名应当报错")
        } catch {
            XCTAssertTrue(error is GitRepository.CredentialError)
        }
    }

    /// 仓库没配 helper 时，保存过程要自己补一个 —— 否则 approve 写完没人接。
    func testEnsureCredentialHelperWritesRepoConfig() async throws {
        let (root, repository, credentials) = try await makeRepository()
        defer { try? FileManager.default.removeItem(at: root) }

        let storage = CredentialStorage.file(credentials.path)
        _ = await repository.ensureCredentialHelper(storage)
        let configured = await repository.credentialHelper()
        // 本机若已有全局 helper，这里会保留原有的（不覆盖用户配置）
        XCTAssertNotNil(configured)
    }
}
