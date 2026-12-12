import Foundation
import TGitCore

/// 面向 UI 的 git 操作门面。
///
/// 设计原则：**一个方法对应一个用户动作**，不做参数透传。
/// 好处是对话框里不会出现拼错的 git 参数，坏处是新增功能要来这里加方法——
/// 但这正是我们想要的门槛：TortoiseGit 的菜单背后就是一组固定的 git 动作。
public actor GitRepository {
    public let root: URL
    /// 同一个模块内的扩展（+History / +Branch …）需要直接下发命令，故不设 private。
    let executor: GitExecutor

    public init(root: URL, executor: GitExecutor) {
        self.root = root.resolvingSymlinksInPath().standardizedFileURL
        self.executor = executor
    }

    // MARK: - 状态

    /// 直接下发一条 git 命令。
    ///
    /// 仅用于界面里的零散动作（重置、拣选等），复杂流程仍然在下面加专用方法：
    /// 让调用点尽可能少地出现裸参数，是这个门面存在的意义。
    @discardableResult
    public func runRawGit(_ arguments: [String], timeout: TimeInterval = 60) async throws -> GitResult {
        try await executor.run(arguments, in: root, timeout: timeout)
    }

    public func status(includeIgnored: Bool = true) async throws -> StatusSnapshot {
        let started = Date()
        let result = try await executor.status(in: root,
                                               includeIgnored: includeIgnored,
                                               untrackedAll: true)
        guard result.exitCode == 0 else {
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }
        let snapshot = StatusSnapshotParser.parse(porcelainV2: result.stdout,
                                                 root: root,
                                                 duration: result.duration)
        _ = started
        return snapshot
    }

    public func isRepository() async -> Bool {
        guard let result = try? await executor.run(["rev-parse", "--is-inside-work-tree"],
                                                   in: root, timeout: 10) else { return false }
        return result.exitCode == 0 && result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    }

    public func topLevel() async -> URL? {
        guard let result = try? await executor.run(["rev-parse", "--show-toplevel"],
                                                   in: root, timeout: 10),
              result.exitCode == 0 else { return nil }
        let path = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    // MARK: - 暂存

    /// `git add`。未跟踪与已修改都走这一条。
    @discardableResult
    public func stage(paths: [String]) async throws -> GitResult {
        guard !paths.isEmpty else { return try await executor.run(["status"], in: root) }
        return try await executor.run(["--no-optional-locks", "add", "--"] + paths, in: root, timeout: 300)
    }

    /// 取消暂存。用 `restore --staged` 而非 `reset`，语义更准确且不动工作区。
    @discardableResult
    public func unstage(paths: [String]) async throws -> GitResult {
        guard !paths.isEmpty else { return try await executor.run(["status"], in: root) }
        return try await executor.run(["restore", "--staged", "--"] + paths, in: root, timeout: 300)
    }

    // MARK: - 提交

    public struct CommitOptions: Sendable {
        public var message: String
        public var amend: Bool = false
        public var signOff: Bool = false
        public var allowEmpty: Bool = false
        /// 只提交这些路径；nil 表示提交全部已暂存内容
        public var paths: [String]?
        /// 提交前先把这些未跟踪/未暂存路径加入暂存区（TortoiseGit 的勾选语义）
        public var stageFirst: [String] = []

        public init(message: String) { self.message = message }
    }

    public func commit(_ options: CommitOptions) async throws -> GitResult {
        if !options.stageFirst.isEmpty {
            let staged = try await stage(paths: options.stageFirst)
            guard staged.exitCode == 0 else { return staged }
        }

        var args = ["commit"]
        if options.amend { args.append("--amend") }
        if options.signOff { args.append("--signoff") }
        if options.allowEmpty { args.append("--allow-empty") }
        args += ["-F", "-"]
        if let paths = options.paths, !paths.isEmpty { args += ["--"] + paths }

        return try await executor.runWithStdin(args,
                                              input: options.message,
                                              in: root,
                                              timeout: 300)
    }

    // MARK: - 日志

    /// 读取提交历史。
    ///
    /// 一次拉 `limit` 条，UI 滚到底再拉下一页（`skip` 递增），
    /// 避免一进日志窗口就对 10 万提交的仓库跑全量 log。
    public func log(limit: Int = 200,
                    skip: Int = 0,
                    path: String? = nil,
                    branch: String? = nil) async throws -> LogPage {
        var args = ["--no-optional-locks", "-c", "core.quotepath=false", "log",
                    "--date-order",
                    "--max-count=\(limit + 1)",
                    "--skip=\(skip)",
                    "--pretty=format:%H%x1f%h%x1f%an%x1f%ae%x1f%at%x1f%cn%x1f%ct%x1f%P%x1f%D%x1f%s%x1f%b%x1e"]
        if let branch { args.append(branch) }
        if let path { args += ["--", path] }

        let result = try await executor.run(args, in: root, timeout: 120)
        guard result.exitCode == 0 else {
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }

        var commits = parseLog(result.stdoutText)
        let hasMore = commits.count > limit
        if hasMore { commits.removeLast(commits.count - limit) }
        return LogPage(commits: commits, hasMore: hasMore)
    }

    func parseLog(_ text: String) -> [CommitEntry] {
        text.components(separatedBy: "\u{1e}")
            .compactMap { record -> CommitEntry? in
                let trimmed = record.trimmingCharacters(in: .newlines)
                guard !trimmed.isEmpty else { return nil }
                let fields = trimmed.components(separatedBy: "\u{1f}")
                guard fields.count >= 10 else { return nil }
                return CommitEntry(
                    hash: fields[0],
                    shortHash: fields[1],
                    authorName: fields[2],
                    authorEmail: fields[3],
                    authorDate: Date(timeIntervalSince1970: TimeInterval(Int(fields[4]) ?? 0)),
                    committerName: fields[5],
                    committerDate: Date(timeIntervalSince1970: TimeInterval(Int(fields[6]) ?? 0)),
                    parents: fields[7].split(separator: " ").map(String.init),
                    refsRaw: fields[8],
                    subject: fields[9],
                    body: fields.count > 10 ? fields[10...].joined(separator: "\u{1f}")
                                                 .trimmingCharacters(in: .whitespacesAndNewlines) : ""
                )
            }
    }

    /// 某个提交改了哪些文件。
    public func files(inCommit hash: String) async throws -> [CommitFileChange] {
        let result = try await executor.run(
            ["--no-optional-locks", "-c", "core.quotepath=false", "show",
             "--format=", "--name-status", "-z", "--find-renames", hash],
            in: root, timeout: 60)

        guard result.exitCode == 0 else {
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }

        let tokens = String(decoding: result.stdout, as: UTF8.self)
            .split(separator: "\u{0}", omittingEmptySubsequences: true)
            .map(String.init)

        var changes: [CommitFileChange] = []
        var index = 0
        while index < tokens.count {
            let status = tokens[index]
            index += 1
            guard !status.isEmpty, let letter = status.first else { continue }

            if letter == "R" || letter == "C" {
                guard index + 1 < tokens.count else { break }
                let from = tokens[index]
                let to = tokens[index + 1]
                index += 2
                changes.append(CommitFileChange(change: letter == "R" ? .renamed : .copied,
                                                path: to, origPath: from))
            } else {
                guard index < tokens.count else { break }
                let path = tokens[index]
                index += 1
                let change: CommitFileChange.Change
                switch letter {
                case "A": change = .added
                case "D": change = .deleted
                case "T": change = .typeChanged
                default: change = .modified
                }
                changes.append(CommitFileChange(change: change, path: path, origPath: nil))
            }
        }
        return changes
    }

    // MARK: - 差异

    public enum DiffMode: Sendable {
        /// 工作区 vs 暂存区（未暂存的改动）
        case worktreeVsIndex
        /// 暂存区 vs HEAD（已暂存的改动）
        case indexVsHead
        /// 工作区 vs HEAD（全部改动，提交窗口默认用这个）
        case worktreeVsHead
        /// 特定提交
        case commit(String)
        /// 特定提交里的特定文件
        case commitFile(String, String)
        /// 两个提交之间的对比（older → newer 方向，语义为「这段时间引入了什么」）
        case range(String, String)
        /// 某提交里的文件 vs 当前工作区（含暂存与未暂存改动）。
        ///
        /// 注意与 `.commitFile` 的区别：那个是「该提交相对其父提交改了什么」（`git show`），
        /// 这个是「该提交里的内容 vs 磁盘上的现状」（`git diff <hash> -- <path>`）。
        case commitVsWorktree(String)
    }

    /// 标准上下文行数（git 默认值）。补丁、导出等「只要改动」的场景用它。
    public static let standardContextLines = 3

    /// 整文件上下文。
    ///
    /// `git diff` 没有「显示整个文件」的开关，只能给一个足够大的 `-U`，
    /// 让所有 hunk 合并成覆盖全文的单块——这样双栏视图就能像 TortoiseGitMerge
    /// 一样把未改动的行也铺出来。文件行数超过 `SideBySideDiff.maxRows` 时由视图层截断。
    public static let fullContextLines = 100_000

    /// - Parameters:
    ///   - options: 忽略空白/行尾等开关
    ///   - contextLines: 每个 hunk 的上下文行数。双栏整文件视图传 `fullContextLines`；
    ///     默认 3 行，与 `git diff` 原生行为一致。
    public func diff(mode: DiffMode,
                     path: String? = nil,
                     options: DiffOptions = .default,
                     contextLines: Int = GitRepository.standardContextLines) async throws -> UnifiedDiff {
        let args = Self.diffArguments(mode: mode, path: path,
                                      options: options, contextLines: contextLines)
        let result = try await executor.run(args, in: root, timeout: 120)
        guard result.exitCode == 0 else {
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }
        return UnifiedDiffParser.parse(result.stdoutText, duration: result.duration)
    }

    /// 原始补丁文本（GNU patch 格式），用于「导出补丁」。
    ///
    /// 复用 `diffArguments` 保证导出的内容和界面上看到的一致（同样的忽略选项、上下文行数）。
    public func rawPatch(mode: DiffMode,
                         path: String? = nil,
                         options: DiffOptions = .default,
                         contextLines: Int = GitRepository.standardContextLines) async throws -> String {
        let args = Self.diffArguments(mode: mode, path: path,
                                      options: options, contextLines: contextLines)
        let result = try await executor.run(args, in: root, timeout: 120)
        // --no-index 有差异时返回 1，不算错误
        guard result.exitCode == 0 || result.exitCode == 1 else {
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }
        return result.stdoutText
    }

    /// 两个文件互相比较（对齐资源管理器里选中两个文件按 Diff）。
    /// 走 `git diff --no-index`，不要求两个文件都在仓库里。
    /// 两个文件互相比（对齐 TortoiseGit 里选中两个文件按 Diff 的行为）。
    ///
    /// 命令仍然在仓库根跑，路径也尽量转成相对路径：`--no-index` 会把参数原样写进
    /// 补丁头（`a//Users/...`），转成相对路径后界面上看到的才是 `a.txt ↔ b.txt`。
    /// 两个文件不在同一个仓库里时退回绝对路径——内容照样对，只是标题难看一点。
    public func diffBetweenFiles(_ first: URL, _ second: URL,
                                 options: DiffOptions = .default,
                                 contextLines: Int = GitRepository.standardContextLines) async throws -> UnifiedDiff {
        let result = try await executor.run(
            ["--no-optional-locks", "-c", "core.quotepath=false", "diff",
             "--no-color", "--no-ext-diff", "--no-index", "-U\(contextLines)"]
            + options.gitArguments
            + ["--", relativePathForDiff(first), relativePathForDiff(second)],
            in: root, timeout: 60)
        guard result.exitCode == 0 || result.exitCode == 1 else {
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }
        return UnifiedDiffParser.parse(result.stdoutText, duration: result.duration)
    }

    /// 尽量把绝对路径折成相对仓库根的路径；不在仓库里就原样返回。
    private func relativePathForDiff(_ url: URL) -> String {
        let target = url.standardizedFileURL.resolvingSymlinksInPath().path
        let base = root.standardizedFileURL.resolvingSymlinksInPath().path
        guard base != "/" else { return target }
        guard target == base || target.hasPrefix(base + "/") else { return target }
        let suffix = String(target.dropFirst(base.count))
        return suffix.hasPrefix("/") ? String(suffix.dropFirst()) : suffix
    }

    /// 拼出 diff 命令参数。
    ///
    /// 抽成纯函数是为了能在单测里核对参数顺序（`-U<n>` 的位置、路径是否重复追加），
    /// 这类错误在 UI 上只表现为"结果为空"，很难看出来。
    public static func diffArguments(mode: DiffMode,
                                     path: String?,
                                     options: DiffOptions,
                                     contextLines: Int) -> [String] {
        let context = "-U\(contextLines)"
        var args = ["--no-optional-locks", "-c", "core.quotepath=false", "diff",
                    "--no-color", "--no-ext-diff", context, "--find-renames"]
        args += options.gitArguments

        var acceptsPathArgument = true
        switch mode {
        case .worktreeVsIndex:
            break
        case .indexVsHead:
            args.append("--cached")
        case .worktreeVsHead:
            args.append("HEAD")
        case .commitVsWorktree(let hash):
            args.append(hash)
        case .commit(let hash):
            args = ["--no-optional-locks", "-c", "core.quotepath=false", "show",
                    "--no-color", "--no-ext-diff", "--format=", context,
                    "--find-renames", hash]
            args += options.gitArguments
        case .commitFile(let hash, let file):
            args = ["--no-optional-locks", "-c", "core.quotepath=false", "show",
                    "--no-color", "--no-ext-diff", "--format=", context,
                    "--find-renames", hash, "--", file]
            args += options.gitArguments
            // 路径已经在模式里给过了，不能再追加
            acceptsPathArgument = false
        case .range(let older, let newer):
            // 走 diff（固定参数前缀已拼好），方向语义：older → newer
            args += [older, newer]
        }

        if let path, acceptsPathArgument { args += ["--", path] }
        return args
    }

    /// 未跟踪文件没有 `git diff` 结果，用 `--no-index` 对着 /dev/null 造一份。
    public func diffForUntracked(path: String,
                                 options: DiffOptions = .default,
                                 contextLines: Int = GitRepository.standardContextLines) async throws -> UnifiedDiff {
        let absolute = root.appendingPathComponent(path).path
        let result = try await executor.run(
            ["--no-optional-locks", "-c", "core.quotepath=false", "diff",
             "--no-color", "--no-ext-diff", "--no-index", "-U\(contextLines)"]
            + options.gitArguments
            + ["--", "/dev/null", absolute],
            in: root, timeout: 60)
        // --no-index 有差异时返回 1，不算错误
        guard result.exitCode == 0 || result.exitCode == 1 else {
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }
        return UnifiedDiffParser.parse(result.stdoutText, duration: result.duration)
    }

    // MARK: - 还原

    /// 还原一组条目。按条目类型分派，避免"删除的文件被 checkout 回来"这种事故。
    public func discard(entries: [StatusEntry]) async throws -> [String] {
        var messages: [String] = []

        let untracked = entries.filter { $0.kind == .untracked }
        let added = entries.filter { $0.kind == .tracked && $0.x == "A" }
        let modified = entries.filter {
            $0.kind == .tracked && $0.x != "A" && ($0.hasWorktreeChange || $0.hasIndexChange)
        }

        if !untracked.isEmpty {
            // 已经提交过的不动，只清理未跟踪
            let result = try await executor.run(
                ["clean", "-f", "-d", "--"] + untracked.map(\.path), in: root, timeout: 300)
            if result.exitCode != 0 { messages.append(result.stderr) }
        }

        if !added.isEmpty {
            let result = try await executor.run(
                ["rm", "-f", "--"] + added.map(\.path), in: root, timeout: 300)
            if result.exitCode != 0 { messages.append(result.stderr) }
        }

        if !modified.isEmpty {
            let paths = modified.map(\.path)
            if modified.contains(where: { $0.hasIndexChange }) {
                _ = try await executor.run(["restore", "--staged", "--"] + paths, in: root, timeout: 300)
            }
            let result = try await executor.run(
                ["restore", "--worktree", "--source=HEAD", "--"] + paths, in: root, timeout: 300)
            if result.exitCode != 0 {
                // HEAD 不存在（初始仓库）时退回 checkout
                let fallback = try await executor.run(["checkout", "--"] + paths, in: root, timeout: 300)
                if fallback.exitCode != 0 { messages.append(fallback.stderr) }
            }
        }

        return messages
    }

    /// 撤销上一次提交但保留改动（TortoiseGit 的「撤销提交」）
    public func undoLastCommit() async throws -> GitResult {
        try await executor.run(["reset", "--soft", "HEAD~1"], in: root, timeout: 60)
    }

    /// 重置模式。与 TortoiseGit「重置当前分支到此版本」的三档一致。
    public enum GitResetMode: String, Sendable, CaseIterable {
        case soft
        case mixed
        case hard
        /// UI 文案（与 ReflogSession.ResetMode.label 保持一致）
        public var label: String {
            switch self {
            case .soft: return L10n.t("reset.soft", "保留改动在暂存区")
            case .mixed: return L10n.t("reset.mixed", "保留改动在工作区")
            case .hard: return L10n.t("reset.hard", "丢弃全部改动")
            }
        }
    }

    /// 把当前分支重置到某个提交（对齐 TortoiseGit "Reset to this revision"）。
    public func reset(reference: String, mode: GitResetMode) async throws -> GitResult {
        try await executor.run(["reset", "--\(mode.rawValue)", reference], in: root, timeout: 120)
    }

    /// 反转一个提交：`git revert --no-commit`，把反向改动应用到暂存区+工作区，不自动提交。
    /// 对齐 TortoiseGit「Revert changes by this commit」——用户确认后再提交。
    /// 合并提交会歧义（需要 mainline 父选择），调用方应先排除 isMerge。
    public func revertCommitNoCommit(hash: String) async throws -> GitResult {
        try await executor.run(["revert", "--no-commit", hash], in: root, timeout: 300)
    }

    /// 列出当前未合并（冲突）的路径。
    public func unmergedPaths() async -> [String] {
        guard let result = try? await executor.run(
            ["--no-optional-locks", "-c", "core.quotepath=false", "diff",
             "--name-only", "--diff-filter=U"], in: root, timeout: 30) else { return [] }
        guard result.exitCode == 0 else { return [] }
        return result.stdoutText.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    /// 把单个文件恢复到某个提交的版本（同时更新暂存区与工作区）。
    /// 对齐 TortoiseGit「Restore to this revision」：恢复后即以"已暂存的修改"呈现。
    public func restoreFile(path: String, from hash: String) async throws -> GitResult {
        try await executor.run(["checkout", hash, "--", path], in: root, timeout: 120)
    }

    // MARK: - 同步

    public func fetch(remote: String? = nil, prune: Bool = true) async throws -> GitResult {
        var args = ["fetch", "--progress"]
        if prune { args.append("--prune") }
        if let remote { args.append(remote) } else { args.append("--all") }
        return try await executor.run(args, in: root, timeout: 600)
    }

    public func pull(ffOnly: Bool = true, rebase: Bool = false) async throws -> GitResult {
        var args = ["pull", "--progress"]
        if ffOnly { args.append("--ff-only") }
        if rebase { args.append("--rebase") }
        return try await executor.run(args, in: root, timeout: 600)
    }

    /// 按 `PushOptions` 推送。参数拼装全在 `PushOptions.arguments` 里，便于单测。
    @discardableResult
    public func push(options: PushOptions) async throws -> GitResult {
        try await executor.run(options.arguments, in: root, timeout: 600)
    }

    /// 简化入口，保留给只需要「推某个分支」的调用方。
    ///
    /// 注意 `setUpstream: false` 且分支还没有上游时，裸 `git push` 会直接失败
    /// （`fatal: The current branch main has no upstream branch.`），
    /// 需要一次性绑上游的调用方必须传 `setUpstream: true`。
    @discardableResult
    public func push(branch: String? = nil,
                     remote: String? = nil,
                     setUpstream: Bool = false,
                     force: Bool = false) async throws -> GitResult {
        try await push(options: PushOptions(remote: remote,
                                            sourceBranch: branch,
                                            targetBranch: branch,
                                            setUpstream: setUpstream,
                                            forceWithLease: force))
    }

    // MARK: - 分支

    public func branches() async throws -> (local: [String], current: String?) {
        let result = try await executor.run(
            ["for-each-ref", "--format=%(refname:short)%09%(HEAD)", "refs/heads"],
            in: root, timeout: 30)
        guard result.exitCode == 0 else {
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }
        var local: [String] = []
        var current: String?
        for line in result.stdoutText.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard let name = parts.first.map(String.init), !name.isEmpty else { continue }
            local.append(name)
            if parts.count > 1, parts[1] == "*" { current = name }
        }
        return (local, current)
    }

    public func checkout(branch: String, create: Bool = false) async throws -> GitResult {
        var args = ["checkout"]
        if create { args.append("-b") }
        args.append(branch)
        return try await executor.run(args, in: root, timeout: 120)
    }

    // MARK: - 配置

    /// 读取仓库级 + 全局级配置（`--list` 会合并，后面的覆盖前面的）
    public func configList() async throws -> [String: String] {
        let result = try await executor.run(["config", "--list", "--null"], in: root, timeout: 30)
        guard result.exitCode == 0 else { return [:] }
        var values: [String: String] = [:]
        for token in String(decoding: result.stdout, as: UTF8.self).split(separator: "\u{0}") {
            // 形如 key\nvalue（--null 用换行分隔键值）
            let pair = token.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            guard let key = pair.first.map(String.init), !key.isEmpty else { continue }
            values[key.lowercased()] = pair.count > 1 ? String(pair[1]) : ""
        }
        return values
    }

    public func setConfig(key: String, value: String, global: Bool = false) async throws -> GitResult {
        var args = ["config"]
        if global { args.append("--global") }
        args += [key, value]
        return try await executor.run(args, in: root, timeout: 30)
    }

    /// 仓库根路径的简短显示名
    public var displayName: String { root.lastPathComponent }

    public var executorPath: String {
        get async { await executor.binaryPath }
    }
}
