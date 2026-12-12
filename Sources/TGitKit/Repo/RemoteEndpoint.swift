import Foundation
import TGitCore

/// 远程 URL 的解析结果：确定这个远程用什么协议、连接哪台主机。
///
/// 认证方式完全取决于它：HTTPS 走用户名 + Token（存钥匙串），
/// SSH 走 ~/.ssh 密钥 + ssh-agent，本地路径不需要认证。
public struct RemoteEndpoint: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case https
        case ssh
        case local
    }

    public let kind: Kind
    /// 原始协议名（https / http / ssh / file），凭据协议要跟它一致
    public let scheme: String
    /// SSH / HTTPS 的主机名；本地路径为空串
    public let host: String
    /// URL 里显式写的用户名（`git@github.com` 的 `git`、`https://user@host` 的 `user`）
    public let userName: String?
    public let port: Int?

    public init?(url rawURL: String) {
        let url = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return nil }
        let lower = url.lowercased()

        if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
            guard let components = URLComponents(string: url),
                  let host = components.host, !host.isEmpty else { return nil }
            kind = .https
            scheme = lower.hasPrefix("http://") ? "http" : "https"
            self.host = host
            self.userName = components.user
            self.port = components.port
            return
        }

        if lower.hasPrefix("ssh://") {
            guard let components = URLComponents(string: url),
                  let host = components.host, !host.isEmpty else { return nil }
            kind = .ssh
            scheme = "ssh"
            self.host = host
            self.userName = components.user
            self.port = components.port
            return
        }

        if lower.hasPrefix("file://") || url.hasPrefix("/") || url.hasPrefix("~") || url.hasPrefix(".") {
            kind = .local
            scheme = "file"
            host = ""
            userName = nil
            port = nil
            return
        }

        // scp 风格：git@github.com:user/repo.git —— 冒号前不许有斜杠，否则是本地路径
        if let colon = url.firstIndex(of: ":"),
           !url[url.startIndex..<colon].contains("/") {
            let head = String(url[url.startIndex..<colon])
            let userParts = head.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
            let user = userParts.count == 2 ? String(userParts[0]) : nil
            let host = userParts.count == 2 ? String(userParts[1]) : head
            guard !host.isEmpty else { return nil }
            kind = .ssh
            scheme = "ssh"
            self.host = host
            self.userName = (user?.isEmpty ?? true) ? nil : user
            port = nil
            return
        }

        // 其余按本地路径处理（相对路径、裸路径）
        kind = .local
        scheme = "local"
        host = ""
        userName = nil
        port = nil
    }

    /// 鉴权面板标题里用的「主机[:端口]」
    public var displayHost: String {
        guard let port else { return host }
        return "\(host):\(port)"
    }

    public var needsHTTPSCredential: Bool { kind == .https }

    /// 喂给 `git credential` 的 protocol 值：https 远程就得是 https，http 就得是 http，
    /// 否则 helper 查的是另一条钥匙串条目，看起来「存了却不生效」。
    public var credentialProtocol: String { scheme == "http" ? "http" : "https" }

    public var kindLabel: String {
        switch kind {
        case .https: return "HTTPS"
        case .ssh: return "SSH"
        case .local: return L10n.t("remote.kind.local", "本地路径")
        }
    }
}

/// 凭据存到哪儿。git 一侧通过 `credential.helper` 决定，这里只是那套配置的类型化表达。
public enum CredentialStorage: Equatable, Sendable {
    /// macOS 钥匙串：git-credential-osxkeychain，加密存储，系统自带 git 都有
    case keychain
    /// 明文文件：git credential-store，路径可由用户指定（默认 ~/.git-credentials）
    case file(String)
    /// 用户自己配置的 helper 表达式，原样透传
    case custom(String)

    public var helperValue: String {
        switch self {
        case .keychain:
            return "osxkeychain"
        case .file(let path):
            let quoted = path.contains(" ") ? "\"\(path)\"" : path
            return "store --file \(quoted)"
        case .custom(let value):
            return value
        }
    }

    public var summary: String {
        switch self {
        case .keychain:
            return L10n.t("remote.storage.keychain", "macOS 钥匙串（credential.helper=osxkeychain）")
        case .file(let path):
            return L10n.t("remote.storage.file", "明文文件 %@（credential.helper=store）", [path])
        case .custom(let value):
            if value == "osxkeychain" { return L10n.t("remote.storage.keychain", "macOS 钥匙串（credential.helper=osxkeychain）") }
            if value.hasPrefix("store") { return L10n.t("remote.storage.store", "git credential store（%@）", [value]) }
            return L10n.t("remote.storage.custom", "自定义 helper：%@", [value])
        }
    }

    /// 明文存 Token 有风险，界面要提示
    public var isPlainText: Bool {
        switch self {
        case .keychain: return false
        case .file: return true
        case .custom(let value): return value.contains("store")
        }
    }
}

/// 某个主机当前的凭据状况。密码永远不出现在这里，只回用户名。
public struct CredentialStatus: Equatable, Sendable {
    public let storage: CredentialStorage
    public let hasStored: Bool
    public let userName: String?

    public init(storage: CredentialStorage, hasStored: Bool, userName: String?) {
        self.storage = storage
        self.hasStored = hasStored
        self.userName = userName
    }
}
