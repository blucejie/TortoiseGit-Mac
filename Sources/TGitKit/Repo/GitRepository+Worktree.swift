import Foundation
import TGitCore

/// 某个文件"上一版本"的解析结果。
public struct FileRevision: Sendable, Equatable {
    /// 该文件最后一次出现在提交里的哈希
    public let commit: String
    /// 该提交的父提交；根提交为 nil
    public let parent: String?
    /// 实际拿去当差异左侧的 tree-ish：`parent`，根提交时是空树
    public let baseTreeish: String
    /// 该路径在 `baseTreeish` 里是否存在（区分「新增文件」与「读取失败」）
    public let existsInBase: Bool
}

public enum FileRevisionError: Error, CustomStringConvertible, Sendable {
    case notTracked(String)
    case gitFailure(String)

    public var description: String {
        switch self {
        case .notTracked(let path):
            return L10n.t("worktree.error.notTracked",
                          "「%@」尚未提交，没有上一版本可比较。",
                          [(path as NSString).lastPathComponent])
        case .gitFailure(let message):
            return L10n.t("worktree.error.readFailed", "读取上一版本失败：%@", [message])
        }
    }
}

/// 「某提交里的文件 ↔ 当前工作树」的比较结果。
///
/// 单看 `git diff <hash> -- <path>` 的输出无法区分「两边内容一样」和「路径在提交里根本不存在」，
/// 所以把两侧的存在性一并带出来，界面才能给出准确的中文提示。
public struct CommitWorktreeComparison: Sendable {
    public let diff: UnifiedDiff
    public let pathInCommit: Bool
    public let pathInWorktree: Bool
    public let trackedInIndex: Bool

    public var bothMissing: Bool { !pathInCommit && !pathInWorktree }

    /// 提交里没有、工作区有、但还没被 git 跟踪：git diff 看不到，需要按"全新增"造一份。
    public var isUntrackedOnly: Bool { !pathInCommit && pathInWorktree && !trackedInIndex }
}

extension GitRepository {
    /// git 的空树对象哈希。用来和根提交的父版本比较（根提交没有父提交）。
    public static let emptyTreeHash = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

    // MARK: - 上一版本

    /// 解析某个工作树文件的上一版本。
    ///
    /// 语义对齐 TortoiseGit 的「与上一版本比较」：取该文件最后一次提交，再用它的**父提交**做左侧，
    /// 所以未修改的文件也能看到"最后一次改动"的内容，而不是一片空白。
    /// 注意：不追 `--follow`，重命名过的文件在 v1 里会被当成新增（已知限制）。
    public func previousVersion(of path: String) async throws -> FileRevision {
        let log = try await executor.run(
            ["--no-optional-locks", "-c", "core.quotepath=false",
             "log", "-1", "--format=%H", "--", path],
            in: root, timeout: 30)
        guard log.exitCode == 0 else {
            throw FileRevisionError.gitFailure(log.stderr.isEmpty ? L10n.t("worktree.error.logFailed", "git log 失败") : log.stderr)
        }
        let commit = log.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !commit.isEmpty else {
            throw FileRevisionError.notTracked(path)
        }

        let parentResult = try? await executor.run(
            ["rev-parse", "--verify", "--quiet", "\(commit)^"], in: root, timeout: 15)
        var parent: String?
        if let parentResult, parentResult.exitCode == 0 {
            let value = parentResult.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
            parent = value.isEmpty ? nil : value
        }

        let base = parent ?? Self.emptyTreeHash
        let exists = await pathExists(path, in: base)
        return FileRevision(commit: commit, parent: parent, baseTreeish: base, existsInBase: exists)
    }

    /// 某个路径在某个版本里是否存在（`git cat-file -e <rev>:<path>`）。
    public func pathExists(_ path: String, in revision: String) async -> Bool {
        guard let result = try? await executor.run(
            ["--no-optional-locks", "cat-file", "-e", "\(revision):\(path)"],
            in: root, timeout: 15) else { return false }
        return result.exitCode == 0
    }

    /// 路径是否已被 git 跟踪（未跟踪文件不参与 `git diff <commit>`）。
    public func isTrackedInIndex(_ path: String) async -> Bool {
        guard let result = try? await executor.run(
            ["--no-optional-locks", "ls-files", "--error-unmatch", "--", path],
            in: root, timeout: 15) else { return false }
        return result.exitCode == 0
    }

    // MARK: - 提交 ↔ 工作区

    public func compareCommitVsWorktree(commit: String,
                                        path: String,
                                        options: DiffOptions = .default,
                                        contextLines: Int = GitRepository.standardContextLines)
        async throws -> CommitWorktreeComparison {
        let absolute = root.appendingPathComponent(path)
        let inCommit = await pathExists(path, in: commit)
        let inWorktree = FileManager.default.fileExists(atPath: absolute.path)
        let tracked = await isTrackedInIndex(path)

        if !inCommit && !inWorktree {
            return CommitWorktreeComparison(diff: .empty, pathInCommit: false,
                                            pathInWorktree: false, trackedInIndex: tracked)
        }
        if !inCommit && inWorktree && !tracked {
            // 工作区新加、还没 add 的文件：`git diff <commit>` 里根本不会出现
            let diff = try await diffForUntracked(path: path, options: options,
                                                  contextLines: contextLines)
            return CommitWorktreeComparison(diff: diff, pathInCommit: false,
                                            pathInWorktree: true, trackedInIndex: false)
        }

        let diff = try await diff(mode: .commitVsWorktree(commit), path: path,
                                  options: options, contextLines: contextLines)
        return CommitWorktreeComparison(diff: diff, pathInCommit: inCommit,
                                        pathInWorktree: inWorktree, trackedInIndex: tracked)
    }

    // MARK: - 工作树文件读写

    /// 读取工作树文件（编码/行尾/权限一次到位）。路径必须落在仓库内。
    public func readWorktreeFile(path: String,
                                 maxBytes: Int = WorktreeFileCodec.defaultMaxBytes)
        async throws -> WorktreeTextFile {
        let url = try worktreeURL(for: path)
        return try await Task.detached(priority: .userInitiated) {
            try WorktreeFileCodec.read(at: url, maxBytes: maxBytes)
        }.value
    }

    /// 按原编码/行尾/权限写回工作树文件。
    ///
    /// - Parameter force: 用户确认"覆盖"时跳过外部修改检查。
    @discardableResult
    public func writeWorktreeFile(_ file: WorktreeTextFile,
                                  lines: [String],
                                  hasTrailingNewline: Bool? = nil,
                                  force: Bool = false,
                                  backup: Bool = false) async throws -> WorktreeTextFile {
        try ensureInsideRoot(file.url)
        return try await Task.detached(priority: .userInitiated) {
            try WorktreeFileCodec.write(file, lines: lines,
                                        hasTrailingNewline: hasTrailingNewline,
                                        force: force, backup: backup)
        }.value
    }

    /// 相对路径 → 绝对路径，并拦住 `../` 越界。
    public func worktreeURL(for path: String) throws -> URL {
        let absolute = root.appendingPathComponent(path).standardizedFileURL
        try ensureInsideRoot(absolute)
        return absolute
    }

    private func ensureInsideRoot(_ url: URL) throws {
        let rootPath = root.standardizedFileURL.path
        let target = url.standardizedFileURL.resolvingSymlinksInPath().path
        guard target == rootPath || target.hasPrefix(rootPath + "/") else {
            throw WorktreeFileError.unsupported(url, L10n.t("worktree.error.outsideRoot", "路径超出仓库范围"))
        }
    }
}
