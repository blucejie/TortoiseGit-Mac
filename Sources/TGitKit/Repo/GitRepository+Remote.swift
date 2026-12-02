import Foundation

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
            throw RemoteEditError("远程名字不能为空")
        }
        if trimmed.contains(where: { $0.isWhitespace }) {
            throw RemoteEditError("远程名字里不能有空格")
        }
        if trimmed.hasPrefix("-") || trimmed.contains("..") {
            throw RemoteEditError("远程名字不能以 - 开头或包含 ..")
        }
    }

    @discardableResult
    public func addRemote(name: String, url: String) async throws -> GitResult {
        try Self.validateRemoteName(name)
        let cleanURL = url.trimmingCharacters(in: .whitespaces)
        guard !cleanURL.isEmpty else { throw RemoteEditError("URL 不能为空") }
        return try await executor.run(["remote", "add", name, cleanURL], in: root, timeout: 15)
    }

    /// 修改 fetch 与 push URL（同一个值，TortoiseGit 的编辑远程也是一次改两处）
    @discardableResult
    public func setRemoteURL(name: String, url: String) async throws -> GitResult {
        let cleanURL = url.trimmingCharacters(in: .whitespaces)
        guard !cleanURL.isEmpty else { throw RemoteEditError("URL 不能为空") }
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

    /// 远程删除的分支引用清理（TortoiseGit 同步窗口的 prune）
    @discardableResult
    public func pruneRemote(name: String) async throws -> GitResult {
        return try await fetch(remote: name, prune: true)
    }
}
