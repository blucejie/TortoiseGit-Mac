import Foundation
import TGitCore

// MARK: - 远程认证（HTTPS 凭据）

/// 给 HTTPS 远程存凭据，走 git 自己的 credential helper 体系 ——
/// 这样 App 存的凭据和命令行 `git push` 用的是同一份，不会出现「App 能推、终端不能推」。
///
/// 为什么是钥匙串而不是自己存：Token 属于密码级机密，
/// 用 `git-credential-osxkeychain` 落到系统钥匙串，既加密又跟随用户的登录钥匙串生命周期。
extension GitRepository {

    public enum CredentialError: LocalizedError, Sendable {
        case invalidHost
        case emptyUserName
        case emptySecret

        public var errorDescription: String? {
            switch self {
            case .invalidHost: return L10n.t("auth.error.invalidHost", "远程地址里没解析出主机名")
            case .emptyUserName: return L10n.t("auth.error.emptyUserName", "用户名不能为空")
            case .emptySecret: return L10n.t("auth.error.emptySecret", "Token / 密码不能为空")
            }
        }
    }

    /// 当前生效的 credential.helper（多值时取最后一条非空）。
    public func credentialHelper() async -> String? {
        guard let result = try? await executor.run(
            ["config", "--get-all", "credential.helper"], in: root, timeout: 15),
              result.exitCode == 0 else { return nil }
        let values = result.stdoutText
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return values.last
    }

    /// 系统 git 是否带 osxkeychain helper（macOS 自带的 git 都有）
    public func hasKeychainHelper() async -> Bool {
        guard let result = try? await executor.run(["--exec-path"], in: root, timeout: 15),
              result.exitCode == 0 else { return false }
        let execPath = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !execPath.isEmpty else { return false }
        let helper = execPath + "/git-credential-osxkeychain"
        return FileManager.default.isExecutableFile(atPath: helper)
    }

    /// 决定凭据存哪儿：已有 helper 就沿用，否则优先钥匙串，最后退到明文文件。
    public func detectCredentialStorage() async -> CredentialStorage {
        if let helper = await credentialHelper(), !helper.isEmpty {
            return helper == "osxkeychain" ? .keychain : .custom(helper)
        }
        if await hasKeychainHelper() { return .keychain }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return .file("\(home)/.git-credentials")
    }

    /// 仓库还没配 helper 时补一个 —— 不补的话 `git credential approve` 写完没人接收，等于白存。
    @discardableResult
    public func ensureCredentialHelper(_ storage: CredentialStorage) async -> GitResult? {
        if let current = await credentialHelper(), !current.isEmpty { return nil }
        return try? await executor.run(
            ["config", "credential.helper", storage.helperValue], in: root, timeout: 15)
    }

    /// 存一组 HTTPS 凭据。`storage` 传 nil 表示按 `detectCredentialStorage()` 自动选。
    @discardableResult
    public func saveHTTPSCredential(host: String,
                                    userName: String,
                                    password: String,
                                    storage: CredentialStorage? = nil,
                                    credentialProtocol: String = "https") async throws -> GitResult {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { throw CredentialError.invalidHost }
        let userName = userName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !userName.isEmpty else { throw CredentialError.emptyUserName }
        guard !password.isEmpty else { throw CredentialError.emptySecret }

        let resolved: CredentialStorage
        if let storage { resolved = storage } else { resolved = await detectCredentialStorage() }
        await ensureCredentialHelper(resolved)

        return try await executor.runWithStdin(
            Self.credentialArguments("approve", storage: resolved),
            input: Self.credentialPayload(host: host, userName: userName,
                                          password: password, credentialProtocol: credentialProtocol),
            in: root,
            timeout: 30)
    }

    /// 读某个主机当前有没有存过凭据。只回用户名，密码即使在 stdout 里也直接丢掉。
    public func credentialStatus(host: String,
                                 storage: CredentialStorage? = nil,
                                 credentialProtocol: String = "https") async -> CredentialStatus {
        let resolved: CredentialStorage
        if let storage { resolved = storage } else { resolved = await detectCredentialStorage() }
        guard let result = try? await executor.runWithStdin(
            Self.credentialArguments("fill", storage: resolved),
            input: Self.credentialPayload(host: host, userName: nil,
                                          password: nil, credentialProtocol: credentialProtocol),
            in: root,
            timeout: 20),
              result.exitCode == 0 else {
            return CredentialStatus(storage: resolved, hasStored: false, userName: nil)
        }

        var userName: String?
        for line in result.stdoutText.split(separator: "\n") where line.hasPrefix("username=") {
            userName = String(line.dropFirst("username=".count))
        }
        return CredentialStatus(storage: resolved, hasStored: true, userName: userName)
    }

    /// 删掉某个主机存过的凭据（换 Token、换账号时用）。
    @discardableResult
    public func eraseHTTPSCredential(host: String,
                                     userName: String? = nil,
                                     storage: CredentialStorage? = nil,
                                     credentialProtocol: String = "https") async -> GitResult {
        let resolved: CredentialStorage
        if let storage { resolved = storage } else { resolved = await detectCredentialStorage() }
        let result = try? await executor.runWithStdin(
            Self.credentialArguments("reject", storage: resolved),
            input: Self.credentialPayload(host: host, userName: userName ?? "",
                                          password: nil, credentialProtocol: credentialProtocol),
            in: root,
            timeout: 20)
        return result ?? .empty
    }

    /// 用一次真实握手验证凭据是否可用（`git ls-remote`，不写任何东西）。
    public func testRemoteAccess(remote: String) async -> GitResult {
        let result = try? await executor.run(["ls-remote", "--heads", remote], in: root, timeout: 45)
        return result ?? .empty
    }

    // MARK: - 命令拼装（internal，便于单测）

    /// `-c credential.helper=` 先清空继承来的 helper 链，再指定这一份：
    /// 否则全局 helper（例如别人的 keychain 配置）会先被调用，导致写入位置和预期不一致。
    static func credentialArguments(_ subcommand: String, storage: CredentialStorage?) -> [String] {
        var args: [String] = []
        if let storage {
            args += ["-c", "credential.helper=", "-c", "credential.helper=\(storage.helperValue)"]
        }
        args += ["credential", subcommand]
        return args
    }

    /// git credential 协议要求的键值流，末尾必须有一个空行表示结束。
    static func credentialPayload(host: String,
                                 userName: String?,
                                 password: String?,
                                 credentialProtocol: String = "https") -> String {
        var lines = ["protocol=\(credentialProtocol)", "host=\(host)"]
        if let userName, !userName.isEmpty { lines.append("username=\(userName)") }
        if let password, !password.isEmpty { lines.append("password=\(password)") }
        return lines.joined(separator: "\n") + "\n\n"
    }
}
