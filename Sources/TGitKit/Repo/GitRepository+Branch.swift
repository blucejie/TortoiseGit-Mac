import Foundation

/// 一个本地或远程分支。
public struct BranchInfo: Identifiable, Sendable {
    public var id: String { fullName }
    public let name: String
    public let fullName: String
    public let isCurrent: Bool
    public let isRemote: Bool
    public let upstream: String?
    public let subject: String
    public let lastCommitDate: Date?
    public let shortHash: String
    public var ahead: Int = 0
    public var behind: Int = 0
}

/// 一个标签。
public struct TagInfo: Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let shortHash: String
    public let subject: String
    public let isAnnotated: Bool
    public let date: Date?
}

/// 一条储藏。
public struct StashEntry: Identifiable, Sendable {
    public var id: Int { index }
    public let index: Int
    public let selector: String
    public let message: String
    public let branch: String
}

/// 一个子模块。
public struct SubmoduleEntry: Identifiable, Sendable {
    public var id: String { path }
    public let path: String
    public let hash: String
    /// 前缀字符：空格=已初始化且同步，-=未初始化，+=与索引不一致，U=冲突
    public let state: Character
    public let describe: String

    public var stateLabel: String {
        switch state {
        case "-": return "未初始化"
        case "+": return "提交不一致"
        case "U": return "有冲突"
        default: return "正常"
        }
    }
}

public struct RemoteInfo: Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let fetchURL: String
    public let pushURL: String
}

/// 交互式变基的单个步骤。
public struct RebaseStep: Identifiable, Sendable {
    public enum Action: String, CaseIterable, Sendable {
        case pick, squash, fixup, drop, reword

        public var label: String {
            switch self {
            case .pick: return "保留"
            case .squash: return "压缩并合并信息"
            case .fixup: return "压缩并丢弃信息"
            case .drop: return "丢弃"
            case .reword: return "改写提交信息"
            }
        }
    }

    public let id: String
    public let hash: String
    public let subject: String
    public var action: Action
    public var newMessage: String

    public init(hash: String, subject: String, action: Action = .pick, newMessage: String = "") {
        self.id = hash
        self.hash = hash
        self.subject = subject
        self.action = action
        self.newMessage = newMessage
    }
}

extension GitRepository {

    // MARK: - 分支

    /// 一次性取回本地与远程分支及各自的跟踪状态。
    public func branchesDetailed() async throws -> [BranchInfo] {
        let format = "%(refname)%09%(refname:short)%09%(HEAD)%09%(upstream:short)%09%(objectname:short)%09%(committerdate:unix)%09%(subject)"
        let result = try await executor.run(
            ["--no-optional-locks", "-c", "core.quotepath=false", "for-each-ref", "--format=\(format)",
             "refs/heads", "refs/remotes"],
            in: root, timeout: 60)
        guard result.exitCode == 0 else {
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }

        var list: [BranchInfo] = []
        for line in result.stdoutText.split(separator: "\n") {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 7 else { continue }
            // refs/remotes/origin/HEAD 是符号引用，跳过
            if f[0].hasSuffix("/HEAD") { continue }
            list.append(BranchInfo(name: f[1],
                                   fullName: f[0],
                                   isCurrent: f[2] == "*",
                                   isRemote: f[0].hasPrefix("refs/remotes/"),
                                   upstream: f[3].isEmpty ? nil : f[3],
                                   subject: f[6],
                                   lastCommitDate: Date(timeIntervalSince1970: TimeInterval(Int(f[5]) ?? 0)),
                                   shortHash: f[4]))
        }
        return list.sorted {
            if $0.isCurrent != $1.isCurrent { return $0.isCurrent }
            if $0.isRemote != $1.isRemote { return !$0.isRemote }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    public func createBranch(_ name: String, at startPoint: String? = nil, checkout: Bool = false) async throws -> GitResult {
        if checkout {
            var args = ["checkout", "-b", name]
            if let startPoint, !startPoint.isEmpty { args.append(startPoint) }
            return try await executor.run(args, in: root, timeout: 120)
        }
        var args = ["branch", name]
        if let startPoint, !startPoint.isEmpty { args.append(startPoint) }
        return try await executor.run(args, in: root, timeout: 60)
    }

    public func deleteBranch(_ name: String, force: Bool = false) async throws -> GitResult {
        try await executor.run(["branch", force ? "-D" : "-d", name], in: root, timeout: 60)
    }

    public func renameBranch(from old: String, to new: String) async throws -> GitResult {
        try await executor.run(["branch", "-m", old, new], in: root, timeout: 60)
    }

    /// 切换到分支或某个提交（分离 HEAD）。
    public func checkout(reference: String, detachIfCommit: Bool = true) async throws -> GitResult {
        var args = ["checkout"]
        if detachIfCommit, reference.range(of: "^[0-9a-f]{7,40}$", options: .regularExpression) != nil {
            args.append("--detach")
        }
        args.append(reference)
        return try await executor.run(args, in: root, timeout: 180)
    }

    public func setUpstream(branch: String, upstream: String) async throws -> GitResult {
        try await executor.run(["branch", "--set-upstream-to=\(upstream)", branch], in: root, timeout: 60)
    }

    public func currentBranch() async -> String? {
        guard let result = try? await executor.run(["symbolic-ref", "--short", "-q", "HEAD"], in: root, timeout: 15),
              result.exitCode == 0 else { return nil }
        let name = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// 与上游的领先/落后数量。没有上游时返回 nil。
    public func aheadBehind() async -> (ahead: Int, behind: Int)? {
        guard let result = try? await executor.run(
            ["rev-list", "--left-right", "--count", "HEAD...@{upstream}"], in: root, timeout: 30),
              result.exitCode == 0 else { return nil }
        let parts = result.stdoutText.split(whereSeparator: { $0 == "\t" || $0 == " " }).map(String.init)
        guard parts.count >= 2, let ahead = Int(parts[0]), let behind = Int(parts[1]) else { return nil }
        return (ahead, behind)
    }

    // MARK: - 标签

    public func tagsDetailed() async throws -> [TagInfo] {
        let result = try await executor.run(
            ["--no-optional-locks", "-c", "core.quotepath=false", "for-each-ref",
             "--format=%(refname:short)%09%(objecttype)%09%(objectname:short)%09%(taggerdate:unix)%09%(committerdate:unix)%09%(contents:subject)",
             "refs/tags"],
            in: root, timeout: 60)
        guard result.exitCode == 0 else {
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }
        return result.stdoutText.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 6 else { return nil }
            let isAnnotated = f[1] == "tag"
            let seconds = Int(isAnnotated ? f[3] : f[4]) ?? 0
            return TagInfo(name: f[0], shortHash: f[2], subject: f[5],
                           isAnnotated: isAnnotated,
                           date: seconds > 0 ? Date(timeIntervalSince1970: TimeInterval(seconds)) : nil)
        }
    }

    public func createTag(_ name: String, message: String?, at reference: String?, force: Bool = false) async throws -> GitResult {
        var args = ["tag"]
        if force { args.append("-f") }
        if let message, !message.isEmpty { args += ["-a", name, "-F", "-"] } else { args.append(name) }
        if let reference, !reference.isEmpty { args.append(reference) }

        if let message, !message.isEmpty {
            return try await executor.runWithStdin(args, input: message, in: root, timeout: 60)
        }
        return try await executor.run(args, in: root, timeout: 60)
    }

    public func deleteTag(_ name: String) async throws -> GitResult {
        try await executor.run(["tag", "-d", name], in: root, timeout: 60)
    }

    public func pushTag(_ name: String, remote: String = "origin") async throws -> GitResult {
        try await executor.run(["push", remote, name], in: root, timeout: 300)
    }

    // MARK: - 合并 / 变基

    public func merge(_ branch: String,
                      noFastForward: Bool = false,
                      squash: Bool = false,
                      message: String? = nil) async throws -> GitResult {
        var args = ["merge"]
        if noFastForward { args.append("--no-ff") }
        if squash { args.append("--squash") }
        if let message, !message.isEmpty { args += ["-F", "-"] }
        args.append(branch)

        if let message, !message.isEmpty {
            return try await executor.runWithStdin(args, input: message, in: root, timeout: 300)
        }
        return try await executor.run(args, in: root, timeout: 300)
    }

    public func mergeAbort() async throws -> GitResult {
        try await executor.run(["merge", "--abort"], in: root, timeout: 120)
    }

    public func rebase(onto reference: String) async throws -> GitResult {
        try await executor.run(["rebase", reference], in: root, timeout: 600)
    }

    public func rebaseContinue() async throws -> GitResult {
        try await executor.run(["rebase", "--continue"], in: root, timeout: 600)
    }

    public func rebaseAbort() async throws -> GitResult {
        try await executor.run(["rebase", "--abort"], in: root, timeout: 120)
    }

    public func rebaseSkip() async throws -> GitResult {
        try await executor.run(["rebase", "--skip"], in: root, timeout: 600)
    }

    public func cherryPick(_ hash: String) async throws -> GitResult {
        try await executor.run(["cherry-pick", hash], in: root, timeout: 300)
    }

    /// 解决冲突后继续拣选。
    ///
    /// 必须显式把编辑器设成 `true`：冲突后 git 会打开编辑器让你确认提交信息，
    /// GUI 进程没有终端，编辑器起不来就会卡在那里等到超时。
    public func cherryPickContinue() async throws -> GitResult {
        try await executor.runWithEnv(["cherry-pick", "--continue"],
                                      in: root, timeout: 300,
                                      env: ["GIT_EDITOR": "true"])
    }

    public func cherryPickAbort() async throws -> GitResult {
        try await executor.run(["cherry-pick", "--abort"], in: root, timeout: 120)
    }

    /// 反转提交冲突后继续 / 放弃（同 cherry-pick，都需要 GIT_EDITOR=true）
    public func revertContinue() async throws -> GitResult {
        try await executor.runWithEnv(["revert", "--continue"],
                                      in: root, timeout: 300,
                                      env: ["GIT_EDITOR": "true"])
    }

    public func revertAbort() async throws -> GitResult {
        try await executor.run(["revert", "--abort"], in: root, timeout: 120)
    }

    /// 判断当前是否处于合并 / 变基 / cherry-pick 的中断状态。
    public func operationInProgress() async -> String? {
        let gitDirResult = try? await executor.run(["rev-parse", "--git-dir"], in: root, timeout: 15)
        guard let gitDirResult, gitDirResult.exitCode == 0 else { return nil }
        let gitDir = gitDirResult.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = gitDir.hasPrefix("/") ? URL(fileURLWithPath: gitDir) : root.appendingPathComponent(gitDir)
        let fm = FileManager.default
        if fm.fileExists(atPath: base.appendingPathComponent("rebase-merge").path)
            || fm.fileExists(atPath: base.appendingPathComponent("rebase-apply").path) {
            return "变基"
        }
        if fm.fileExists(atPath: base.appendingPathComponent("MERGE_HEAD").path) { return "合并" }
        if fm.fileExists(atPath: base.appendingPathComponent("CHERRY_PICK_HEAD").path) { return "拣选" }
        if fm.fileExists(atPath: base.appendingPathComponent("REVERT_HEAD").path) { return "还原提交" }
        return nil
    }

    /// 生成 todo 列表并执行交互式变基。
    ///
    /// 没有走"打开编辑器让用户手改"的路：GUI 进程没有终端，`GIT_SEQUENCE_EDITOR=true`
    /// 会让 todo 原样通过，等于什么都没做。这里的做法是把用户的选择**预先**写成
    /// todo 文件，再让 sequence editor 只是一条 `cp` 命令；改写提交信息用 `exec git commit --amend`。
    public func interactiveRebase(base: String, steps: [RebaseStep]) async throws -> GitResult {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tgit-rebase-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var todo: [String] = []
        for step in steps {
            switch step.action {
            case .drop:
                continue
            case .pick:
                todo.append("pick \(step.hash) \(step.subject)")
            case .squash:
                todo.append("squash \(step.hash) \(step.subject)")
            case .fixup:
                todo.append("fixup \(step.hash) \(step.subject)")
            case .reword:
                todo.append("pick \(step.hash) \(step.subject)")
                let message = step.newMessage.isEmpty ? step.subject : step.newMessage
                todo.append("exec git commit --amend -m \(Self.shellQuote(message))")
            }
        }
        // 全是 drop 时不执行，避免把分支指到 base 上却没有任何提示
        guard todo.contains(where: { $0.hasPrefix("pick") }) else {
            throw GitError.launchFailed("至少要保留一个提交")
        }

        let todoURL = directory.appendingPathComponent("todo")
        try todo.joined(separator: "\n").appending("\n").write(to: todoURL, atomically: true, encoding: .utf8)

        let editorURL = directory.appendingPathComponent("editor.sh")
        let script = """
        #!/bin/sh
        cp "$TG_TODO_FILE" "$1" || exit 1
        exit 0
        """
        try script.write(to: editorURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: editorURL.path)

        return try await executor.runWithEnv(
            ["rebase", "-i", base],
            in: root, timeout: 900,
            // GIT_SEQUENCE_EDITOR 的环境变量优先级高于 sequence.editor 配置，
            // 而 GitEnvironment 里为了"任何命令都不要弹编辑器"把它设成了 true。
            // 这里必须显式覆盖，否则 todo 会被 true 原样放过，变基等于没做。
            env: ["GIT_SEQUENCE_EDITOR": editorURL.path,
                  "TG_TODO_FILE": todoURL.path,
                  "GIT_EDITOR": "true"])
    }

    static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 交互式变基的候选提交（base..HEAD）。
    public func rebaseCandidates(base: String) async throws -> [RebaseStep] {
        let commits = try await log(limit: 500, branch: "\(base)..HEAD").commits
        // todo 列表是从旧到新，日志是从新到旧
        return commits.reversed().map { RebaseStep(hash: $0.shortHash, subject: $0.subject) }
    }

    /// 改写一条历史提交的信息。
    ///
    /// - 目标就是 HEAD：直接 `commit --amend`，不改写任何其它提交。
    /// - 更要紧的历史提交：只能 rebase。这里刻意比 TortoiseGit 保守——目标之后的区间里
    ///   只要有合并提交就拒绝，因为交互式 rebase 默认会把合并压平，等于静默改坏历史。
    public func rewordCommit(hash: String, message: String) async throws -> GitResult {
        let headResult = try await executor.run(["rev-parse", "HEAD"], in: root, timeout: 15)
        let head = headResult.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = try await executor.run(["rev-parse", "\(hash)^{commit}"], in: root, timeout: 15)
        let targetHash = target.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard target.exitCode == 0 else {
            throw GitError.nonZeroExit(target.exitCode, target.stderr)
        }

        if targetHash == head {
            return try await executor.runWithStdin(["commit", "--amend", "-F", "-"],
                                                   input: message, in: root, timeout: 120)
        }

        // 目标之后（含目标）的提交，从旧到新。
        // 不用 target^..HEAD 区间：目标是根提交时 target^ 不存在，git 会报
        // 「unknown revision」这种用户看不懂的错。直接按日志顺序定位。
        let history = try await log(limit: 2000).commits
        guard let targetIndex = history.firstIndex(where: {
            $0.hash == targetHash || targetHash.hasPrefix($0.shortHash)
        }) else {
            throw GitError.launchFailed("找不到提交 \(String(targetHash.prefix(8)))，它可能不在当前分支的历史里")
        }
        let after = Array(history[...targetIndex])
        if after.contains(where: \.isMerge) {
            throw GitError.launchFailed("这条提交之后还有合并提交，改写信息会把合并压平，已取消。"
                                        + "\n请先完成合并，或用命令行 git rebase -i --rebase-merges。")
        }

        var steps = after.reversed().map { RebaseStep(hash: $0.shortHash, subject: $0.subject) }
        guard let index = steps.firstIndex(where: {
            $0.hash == targetHash || targetHash.hasPrefix($0.hash)
        }) else {
            throw GitError.launchFailed("要改写的那条提交不在 rebase 范围内")
        }
        steps[index].action = .reword
        steps[index].newMessage = message

        // 目标就是根提交时没有 parent，git rebase -i 的 base 要用 --root
        if targetIndex + 1 >= history.count {
            return try await interactiveRebase(base: "--root", steps: steps)
        }
        return try await interactiveRebase(base: history[targetIndex + 1].hash, steps: steps)
    }

    // MARK: - 储藏

    public func stashes() async throws -> [StashEntry] {
        let result = try await executor.run(
            ["--no-optional-locks", "-c", "core.quotepath=false", "stash", "list",
             "--format=%gd%x1f%gs"],
            in: root, timeout: 30)
        guard result.exitCode == 0 else { return [] }
        return result.stdoutText.split(separator: "\n").enumerated().compactMap { offset, line in
            let f = line.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 2 else { return nil }
            // gs 形如 "WIP on main: 1a2b3c 说明" 或 "On main: 自定义信息"
            let raw = f[1]
            var branch = ""
            if let range = raw.range(of: " on ") {
                let rest = raw[range.upperBound...]
                branch = String(rest.split(separator: ":").first ?? "")
            } else if let range = raw.range(of: "On ") {
                branch = String(raw[range.upperBound...].split(separator: ":").first ?? "")
            }
            return StashEntry(index: offset, selector: f[0], message: raw, branch: branch)
        }
    }

    public func stashPush(message: String?, includeUntracked: Bool = true, keepIndex: Bool = false) async throws -> GitResult {
        var args = ["stash", "push"]
        if includeUntracked { args.append("-u") }
        if keepIndex { args.append("--keep-index") }
        if let message, !message.isEmpty { args += ["-m", message] }
        return try await executor.run(args, in: root, timeout: 300)
    }

    public func stashApply(index: Int, pop: Bool = false) async throws -> GitResult {
        try await executor.run(["stash", pop ? "pop" : "apply", "stash@{\(index)}"], in: root, timeout: 300)
    }

    public func stashDrop(index: Int) async throws -> GitResult {
        try await executor.run(["stash", "drop", "stash@{\(index)}"], in: root, timeout: 60)
    }

    /// 查看某条储藏的差异内容。
    ///
    /// `git stash show` 接受 `[<diff-options>]`，`-w` 等可直接透传；
    /// 补上 `--find-renames -U<n>` 让输出结构与 `diff(.commit)` 完全一致，
    /// 复用同一套解析与双栏配对管线。
    public func stashDiff(index: Int,
                          options: DiffOptions = .default,
                          contextLines: Int = GitRepository.standardContextLines) async throws -> UnifiedDiff {
        let result = try await executor.run(
            ["--no-optional-locks", "-c", "core.quotepath=false", "stash", "show", "-p",
             "--no-color", "-U\(contextLines)", "--find-renames"]
            + options.gitArguments
            + ["stash@{\(index)}"],
            in: root, timeout: 60)
        guard result.exitCode == 0 else {
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }
        return UnifiedDiffParser.parse(result.stdoutText, duration: result.duration)
    }

    // MARK: - 子模块

    public func submodules() async throws -> [SubmoduleEntry] {
        let result = try await executor.run(["submodule", "status"], in: root, timeout: 120)
        // 没有 .gitmodules 时退出码为 0 且输出为空；退出码非 0 说明不是仓库
        guard result.exitCode == 0 else { return [] }
        return result.stdoutText.split(separator: "\n").compactMap { line in
            guard let first = line.first else { return nil }
            let rest = line.dropFirst()
            let parts = rest.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true).map(String.init)
            guard parts.count >= 2 else { return nil }
            // parts: [hash, path, (describe)]
            return SubmoduleEntry(path: parts.count > 1 ? parts[1] : parts[0],
                                  hash: parts[0],
                                  state: (first == "-" || first == "+" || first == "U") ? first : " ",
                                  describe: parts.count > 2 ? parts[2] : "")
        }
    }

    public func addSubmodule(url: String, path: String, branch: String? = nil) async throws -> GitResult {
        var args = ["submodule", "add"]
        if let branch, !branch.isEmpty { args += ["-b", branch] }
        args += [url, path]
        return try await executor.run(args, in: root, timeout: 900)
    }

    public func updateSubmodules(initAll: Bool = true, recursive: Bool = true) async throws -> GitResult {
        var args = ["submodule", "update"]
        if initAll { args.append("--init") }
        if recursive { args.append("--recursive") }
        return try await executor.run(args, in: root, timeout: 1800)
    }

    public func syncSubmodules() async throws -> GitResult {
        try await executor.run(["submodule", "sync", "--recursive"], in: root, timeout: 300)
    }

    public func deinitSubmodule(path: String) async throws -> GitResult {
        try await executor.run(["submodule", "deinit", "-f", path], in: root, timeout: 300)
    }

    // MARK: - 远程

    public func remotes() async throws -> [RemoteInfo] {
        let result = try await executor.run(["remote", "-v"], in: root, timeout: 30)
        guard result.exitCode == 0 else { return [] }
        var order: [String] = []
        var fetch: [String: String] = [:]
        var push: [String: String] = [:]
        for line in result.stdoutText.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 3 else { continue }
            let name = parts[0]
            if !order.contains(name) { order.append(name) }
            if parts[2].hasPrefix("(fetch)") { fetch[name] = parts[1] }
            if parts[2].hasPrefix("(push)") { push[name] = parts[1] }
        }
        return order.map { RemoteInfo(name: $0, fetchURL: fetch[$0] ?? "", pushURL: push[$0] ?? "") }
    }

    public func addRemote(name: String, url: String) async throws -> GitResult {
        try await executor.run(["remote", "add", name, url], in: root, timeout: 60)
    }
}
