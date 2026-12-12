import Foundation
import TGitCore

// MARK: - 远程仓库管理

/// `git remote -v` 的一行。
/// fetch 与 push URL 通常相同，但也可能被分别设置过，所以要分开记录。
public struct RemoteInfo: Identifiable, Equatable, Sendable {
    public let name: String
    public let fetchURL: String
    public let pushURL: String

    public var id: String { name }
    /// 展示用：只取 URL 的主机+路径，去掉协议噪音
    public var displayURL: String {
        let url = fetchURL
        if let range = url.range(of: "://") {
            let rest = url[range.upperBound...]
            return rest.hasSuffix(".git") ? String(rest.dropLast(4)) : String(rest)
        }
        return url
    }
}

/// 推送前的现状体检：远端同名分支在不在、和本地有没有共同祖先、领先 / 落后多少。
///
/// 存在的原因是「推送被拒」有两大类原因，而 git 的报错都埋在 stderr 最后两行：
/// 一类是没上游（`has no upstream branch`），另一类是历史对不上（non-fast-forward /
/// 无关祖先）。后者在本地就能算出来，没必要让用户点一次推送再读错误。
public struct PushPreflight: Sendable, Equatable {
    public let remote: String
    public let branch: String
    /// 远端同名分支（`refs/remotes/<remote>/<branch>`）是否存在，基于最近一次 fetch。
    public let remoteExists: Bool
    /// 与本地有无共同祖先。远端是另外初始化的（GitHub 建仓时生成 LICENSE / README）
    /// 时这里是 false，此时任何普通推送都会被拒。
    public let sharesHistory: Bool
    public let ahead: Int
    public let behind: Int

    public init(remote: String, branch: String, remoteExists: Bool,
                sharesHistory: Bool, ahead: Int, behind: Int) {
        self.remote = remote
        self.branch = branch
        self.remoteExists = remoteExists
        self.sharesHistory = sharesHistory
        self.ahead = ahead
        self.behind = behind
    }

    /// 展示用的引用名，如 `origin/main`
    public var remoteRef: String { "\(remote)/\(branch)" }

    /// 普通推送会不会被 git 拒。新分支（远端还没有）是允许的，不算阻塞。
    public var blocksNormalPush: Bool {
        remoteExists && (!sharesHistory || behind > 0)
    }
}

extension GitRepository {
    public struct RemoteEditError: LocalizedError, Sendable {
        public let message: String
        public var errorDescription: String? { message }
        public init(_ message: String) { self.message = message }
    }

    /// 列出全部远程。`git remote -v` 每个远程两行（fetch / push），同名行合并。
    public func remotes() async throws -> [RemoteInfo] {
        let result = try await executor.run(
            ["--no-optional-locks", "-c", "core.quotepath=false", "remote", "-v"],
            in: root, timeout: 15)
        guard result.exitCode == 0 else {
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }

        var order: [String] = []
        var fetch: [String: String] = [:]
        var push: [String: String] = [:]
        for line in result.stdoutText.split(separator: "\n") {
            // 形如：origin\tgit@example.com:a/b.git (fetch)
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let name = String(parts[0])
            let payload = String(parts[1])
            if !order.contains(name) { order.append(name) }
            if payload.hasSuffix("(fetch)") {
                fetch[name] = String(payload.dropLast("(fetch)".count)).trimmingCharacters(in: .whitespaces)
            } else if payload.hasSuffix("(push)") {
                push[name] = String(payload.dropLast("(push)".count)).trimmingCharacters(in: .whitespaces)
            }
        }
        // 按名字排序：git config 的写入顺序不稳定，UI 列表需要稳定顺序
        return order.sorted().map { RemoteInfo(name: $0,
                                               fetchURL: fetch[$0] ?? "",
                                               pushURL: push[$0] ?? fetch[$0] ?? "") }
    }

    /// 名字合法性：与分支类似，但更宽松（不与现有 remote 重名在 add 时由 git 拦）。
    static func validateRemoteName(_ name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            throw RemoteEditError(L10n.t("remote.error.emptyName", "远程名字不能为空"))
        }
        if trimmed.contains(where: { $0.isWhitespace }) {
            throw RemoteEditError(L10n.t("remote.error.space", "远程名字里不能有空格"))
        }
        if trimmed.hasPrefix("-") || trimmed.contains("..") {
            throw RemoteEditError(L10n.t("remote.error.leadingDash", "远程名字不能以 - 开头或包含 .."))
        }
    }

    @discardableResult
    public func addRemote(name: String, url: String) async throws -> GitResult {
        try Self.validateRemoteName(name)
        let cleanURL = url.trimmingCharacters(in: .whitespaces)
        guard !cleanURL.isEmpty else { throw RemoteEditError(L10n.t("remote.error.emptyURL", "URL 不能为空")) }
        return try await executor.run(["remote", "add", name, cleanURL], in: root, timeout: 15)
    }

    /// 修改 fetch 与 push URL（同一个值，TortoiseGit 的编辑远程也是一次改两处）
    @discardableResult
    public func setRemoteURL(name: String, url: String) async throws -> GitResult {
        let cleanURL = url.trimmingCharacters(in: .whitespaces)
        guard !cleanURL.isEmpty else { throw RemoteEditError(L10n.t("remote.error.emptyURL", "URL 不能为空")) }
        let fetchResult = try await executor.run(
            ["remote", "set-url", name, cleanURL], in: root, timeout: 15)
        guard fetchResult.exitCode == 0 else { return fetchResult }
        return try await executor.run(
            ["remote", "set-url", "--push", name, cleanURL], in: root, timeout: 15)
    }

    @discardableResult
    public func renameRemote(from oldName: String, to newName: String) async throws -> GitResult {
        try Self.validateRemoteName(newName)
        return try await executor.run(["remote", "rename", oldName, newName], in: root, timeout: 15)
    }

    @discardableResult
    public func removeRemote(name: String) async throws -> GitResult {
        return try await executor.run(["remote", "remove", name], in: root, timeout: 15)
    }

    /// 分支跟踪的远程名（`branch.<name>.remote`），没配置返回 nil。
    /// 单独读这一个键，而不是走 `configList()`：后者会把键名整体小写，
    /// 分支名大小写敏感时（`Main` / `Feature-X`）就对不上了。
    public func trackingRemote(of branch: String) async -> String? {
        let result = try? await executor.run(
            ["config", "--get", "branch.\(branch).remote"], in: root, timeout: 15)
        guard let result, result.exitCode == 0 else { return nil }
        let value = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        // "." 表示跟踪本地分支（rebase 场景），推送没有目的地，按「没有远程」处理
        return value.isEmpty || value == "." ? nil : value
    }

    /// 远程删除的分支引用清理（TortoiseGit 同步窗口的 prune）
    @discardableResult
    public func pruneRemote(name: String) async throws -> GitResult {
        return try await fetch(remote: name, prune: true)
    }

    // MARK: - 推送前体检

    /// 查出「这次推送会发生什么」。不发网络请求，只看本地已知的远程跟踪引用，
    /// 所以结果以最近一次 fetch 为准（面板里要提示用户这一点）。
    public func pushPreflight(remote: String, branch: String) async -> PushPreflight {
        let ref = "refs/remotes/\(remote)/\(branch)"
        guard await refExists(ref) else {
            return PushPreflight(remote: remote, branch: branch, remoteExists: false,
                                 sharesHistory: false, ahead: 0, behind: 0)
        }

        // merge-base 退出码 0 = 有共同祖先；1 = 无关历史（GitHub 网页建仓再本地 init 的典型情况）
        let mergeBase = try? await executor.run(["merge-base", "HEAD", ref], in: root, timeout: 30)
        let sharesHistory = (mergeBase?.exitCode ?? 1) == 0

        var ahead = 0
        var behind = 0
        if sharesHistory,
           let counts = try? await executor.run(
               ["rev-list", "--left-right", "--count", "HEAD...\(ref)"], in: root, timeout: 30) {
            // 输出形如 "0\t1\n"：必须先去尾换行，否则 Int("1\n") 是 nil，落后数会永远为 0
            let parts = counts.stdoutText
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: { $0 == "\t" || $0 == " " })
            if parts.count >= 2 {
                ahead = Int(parts[0]) ?? 0
                behind = Int(parts[1]) ?? 0
            }
        }

        return PushPreflight(remote: remote, branch: branch, remoteExists: true,
                             sharesHistory: sharesHistory, ahead: ahead, behind: behind)
    }

    private func refExists(_ ref: String) async -> Bool {
        guard let result = try? await executor.run(
            ["rev-parse", "--verify", "--quiet", ref], in: root, timeout: 15) else { return false }
        return result.exitCode == 0
    }

    /// 合并无关历史。远端只有 LICENSE / README 这类初始文件时，这一步把它们带进工作区
    /// 并把两条历史连起来，之后普通推送就能成功 —— 比强推更不容易丢东西。
    /// 有冲突时返回非零退出码，调用方负责展示冲突让用户解决。
    @discardableResult
    public func mergeUnrelatedHistories(_ ref: String) async throws -> GitResult {
        try await executor.run(["merge", "--allow-unrelated-histories", "--no-edit", ref],
                               in: root, timeout: 600)
    }
}
