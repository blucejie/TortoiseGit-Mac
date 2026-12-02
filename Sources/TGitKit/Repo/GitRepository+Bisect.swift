import Foundation

// MARK: - 二分查找（Bisect）

/// 对齐 TortoiseGit 的 Bisect：用「这个提交是好的 / 坏的」来回答，
/// git 自动缩小范围，最后指出第一个坏提交。
extension GitRepository {
    public struct BisectState: Equatable, Sendable {
        public let inProgress: Bool
        /// 当前停在哪个提交（bisect 中间态或结束后待 reset 的位置）
        public let currentHash: String
        /// `git bisect log` 的全文，给用户看判定历史
        public let logText: String
        /// 上面输出里带出的结论（"xxx is the first bad commit"）；没有结论为 nil
        public let conclusion: String?
    }

    /// 是否正处于 bisect 中间态：`.git/BISECT_START` 存在即代表进行中。
    public func bisectState() async -> BisectState {
        let startFile = root.appendingPathComponent(".git/BISECT_START")
        let inProgress = FileManager.default.fileExists(atPath: startFile.path)

        let head = (try? await executor.run(["rev-parse", "HEAD"], in: root, timeout: 15))?
            .stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let logResult = (try? await executor.run(["bisect", "log"], in: root, timeout: 30))
        let logText = logResult?.stdoutText ?? ""

        // 结论行：`# first bad commit: [hash] 标题`
        var conclusion: String?
        for line in logText.split(separator: "\n") {
            if line.contains("# first bad commit:") {
                conclusion = line.trimmingCharacters(in: .whitespaces)
            }
        }
        return BisectState(inProgress: inProgress,
                           currentHash: head,
                           logText: logText,
                           conclusion: conclusion)
    }

    /// 开始一轮二分。bad / good 可以给提交号、分支或 tag；两个都给就一步到位，
    /// 只给 bad 也可以，之后再回答 good。
    @discardableResult
    public func bisectStart(bad: String?, good: String?) async throws -> GitResult {
        var args = ["bisect", "start"]
        // git bisect start [<bad> [<good>]]：顺序必须是 bad 在前
        if let bad, !bad.isEmpty { args.append(bad) }
        if let good, !good.isEmpty { args.append(good) }
        return try await executor.run(args, in: root, timeout: 300)
    }

    @discardableResult
    public func bisectGood(_ revision: String? = nil) async throws -> GitResult {
        var args = ["bisect", "good"]
        if let revision, !revision.isEmpty { args.append(revision) }
        return try await executor.run(args, in: root, timeout: 300)
    }

    @discardableResult
    public func bisectBad(_ revision: String? = nil) async throws -> GitResult {
        var args = ["bisect", "bad"]
        if let revision, !revision.isEmpty { args.append(revision) }
        return try await executor.run(args, in: root, timeout: 300)
    }

    @discardableResult
    public func bisectSkip(_ revision: String? = nil) async throws -> GitResult {
        var args = ["bisect", "skip"]
        if let revision, !revision.isEmpty { args.append(revision) }
        return try await executor.run(args, in: root, timeout: 300)
    }

    /// 结束二分，回到开始前检出的位置（BISECT_START 记录的分支或提交）。
    @discardableResult
    public func bisectReset() async throws -> GitResult {
        return try await executor.run(["bisect", "reset"], in: root, timeout: 300)
    }
}
