import Foundation
import TGitCore

/// 补丁、导出、克隆、初始化这类「不依附于某个已打开仓库」的操作。
///
/// 克隆和初始化必须在目标目录之外执行（`git clone <url> <target>` 的 cwd 是父目录），
/// 而 `GitRepository` 的所有命令都钉在 `root` 上，所以单开一个入口。
public actor GitWorkspace {
    private let executor: GitExecutor

    public init(executor: GitExecutor) {
        self.executor = executor
    }

    public struct CloneRequest: Sendable {
        public var url: String
        public var destination: URL
        public var branch: String?
        public var depth: Int?
        public var recursiveSubmodules: Bool = false
        public var bare: Bool = false

        public init(url: String, destination: URL) {
            self.url = url
            self.destination = destination
        }
    }

    public func clone(_ request: CloneRequest) async throws -> GitResult {
        var args = ["clone", "--progress"]
        if request.bare { args.append("--bare") }
        if request.recursiveSubmodules { args.append("--recurse-submodules") }
        if let depth = request.depth, depth > 0 { args += ["--depth", String(depth)] }
        if let branch = request.branch, !branch.isEmpty { args += ["--branch", branch] }
        args += [request.url, request.destination.path]

        let parent = request.destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        return try await executor.run(args, in: parent, timeout: 3600)
    }

    public func initialize(at directory: URL, initialBranch: String? = "main") async throws -> GitResult {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var args = ["init"]
        if let initialBranch, !initialBranch.isEmpty {
            args += ["--initial-branch=\(initialBranch)"]
        }
        args.append(directory.path)
        return try await executor.run(args, timeout: 120)
    }

    /// 校验补丁能否干净应用。返回 (是否可应用, 输出)。
    public func checkPatch(_ file: URL, in directory: URL, threeWay: Bool = false) async throws -> (ok: Bool, output: String) {
        var args = ["apply", "--check", "--whitespace=nowarn"]
        if threeWay { args.append("--3way") }
        args.append(file.path)
        let result = try await executor.run(args, in: directory, timeout: 120)
        return (result.exitCode == 0, result.exitCode == 0 ? L10n.t("patch.check.applicable", "补丁可以应用。") : result.stderr)
    }

    public func applyPatch(_ file: URL, in directory: URL, threeWay: Bool = false, statsOnly: Bool = false) async throws -> GitResult {
        var args = ["apply"]
        if threeWay { args.append("--3way") }
        if statsOnly { args.append("--stat") }
        args.append(file.path)
        return try await executor.run(args, in: directory, timeout: 300)
    }

    /// 用 `git am` 应用 mbox 补丁（保留作者与提交信息）。
    public func applyMailPatch(_ file: URL, in directory: URL, threeWay: Bool = false) async throws -> GitResult {
        var args = ["am"]
        if threeWay { args.append("-3") }
        args.append(file.path)
        return try await executor.run(args, in: directory, timeout: 300)
    }

    public func isRepository(_ directory: URL) async -> Bool {
        guard let result = try? await executor.run(["rev-parse", "--is-inside-work-tree"], in: directory, timeout: 15) else {
            return false
        }
        return result.exitCode == 0
    }
}

extension GitRepository {

    // MARK: - 补丁

    /// 生成工作区补丁（含暂存区）。
    public func createPatch(paths: [String] = [], includeUntracked: Bool = false) async throws -> Data {
        var args = ["--no-optional-locks", "-c", "core.quotepath=false", "diff", "--binary", "HEAD",
                    "--no-color", "--no-ext-diff"]
        if !paths.isEmpty { args += ["--"] + paths }
        let result = try await executor.run(args, in: root, timeout: 300)
        guard result.exitCode == 0 else {
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }
        var data = result.stdout
        if includeUntracked {
            let untracked = try await status(includeIgnored: false).entries
                .filter { $0.kind == .untracked }
                .filter { paths.isEmpty || paths.contains($0.path) }
            for entry in untracked where !isDirectoryPath(entry.absolutePath) {
                let diff = try await diffForUntracked(path: entry.path)
                data.append(contentsOf: Data(diff.rawText.utf8))
            }
        }
        return data
    }

    /// 某个提交的补丁（`git format-patch -1`），可直接 `git am`。
    public func formatPatch(commit: String) async throws -> Data {
        let result = try await executor.run(
            ["--no-optional-locks", "-c", "core.quotepath=false", "format-patch", "-1", "--stdout", commit],
            in: root, timeout: 120)
        guard result.exitCode == 0 else {
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }
        return result.stdout
    }

    private func isDirectoryPath(_ path: String) -> Bool {
        var flag: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &flag) else { return false }
        return flag.boolValue
    }

    // MARK: - 导出

    /// 导出某个提交的树为 zip / tar。
    public func exportArchive(revision: String, to destination: URL, format: ExportFormat) async throws -> GitResult {
        var args = ["--no-optional-locks", "archive", "--format=\(format.rawValue)",
                    "-o", destination.path, revision]
        if format == .zip { args.insert("--prefix=\(root.lastPathComponent)/", at: 2) }
        return try await executor.run(args, in: root, timeout: 900)
    }

    public enum ExportFormat: String, Sendable {
        case zip, tar
        public var label: String {
            self == .zip ? L10n.t("patch.export.zip", "ZIP 压缩包")
                         : L10n.t("patch.export.tar", "TAR 归档")
        }
    }

    // MARK: - 忽略

    /// 把若干路径写进 `.gitignore`，并把已跟踪的从索引里摘掉。
    ///
    /// TortoiseGit 的「忽略」有两种语义：未跟踪的只写规则；已跟踪的必须 `rm --cached`，
    /// 否则规则对已跟踪文件永远不生效。这里按条目状态自动分派。
    public func ignore(entries: [StatusEntry], pattern: String? = nil) async throws -> [String] {
        var messages: [String] = []
        let ignoreFile = root.appendingPathComponent(".gitignore")

        var rules: [String] = []
        for entry in entries {
            let rule = pattern?.isEmpty == false
                ? pattern!
                : "/" + entry.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            rules.append(rule)
        }
        rules = Array(NSOrderedSet(array: rules)) as? [String] ?? rules

        var existing = (try? String(contentsOf: ignoreFile, encoding: .utf8)) ?? ""
        let existingLines = Set(existing.components(separatedBy: .newlines))
        let additions = rules.filter { !existingLines.contains($0) }
        if !additions.isEmpty {
            if !existing.isEmpty && !existing.hasSuffix("\n") { existing += "\n" }
            existing += additions.joined(separator: "\n") + "\n"
            try existing.write(to: ignoreFile, atomically: true, encoding: .utf8)
        }

        // 已跟踪文件要先从索引移除，忽略规则才会生效
        let tracked = entries.filter { $0.kind == .tracked }.map(\.path)
        if !tracked.isEmpty {
            let result = try await executor.run(["rm", "--cached", "-r", "--"] + tracked, in: root, timeout: 300)
            if result.exitCode != 0 { messages.append(result.stderr) }
        }
        return messages
    }

    // MARK: - 文件操作

    public func move(from source: String, to destination: String) async throws -> GitResult {
        try await executor.run(["mv", "--", source, destination], in: root, timeout: 120)
    }

    /// 删除：已跟踪用 `git rm`，未跟踪直接进废纸篓。
    public func deletePaths(_ paths: [String], keepLocal: Bool = false) async throws -> [String] {
        var messages: [String] = []

        // 不能用 status 判断"是否已跟踪"：工作区干净的已跟踪文件根本不出现在 status 里，
        // 会被当成未跟踪直接扔进废纸篓，`git rm` 也就没执行。
        var trackedSet = Set<String>()
        if !paths.isEmpty {
            let result = try await executor.run(["ls-files", "-z", "--"] + paths, in: root, timeout: 60)
            if result.exitCode == 0 {
                let listed = String(decoding: result.stdout, as: UTF8.self)
                    .split(separator: "\u{0}")
                    .map(String.init)
                trackedSet = Set(listed)
            }
        }

        let trackedToRemove = paths.filter { trackedSet.contains($0) }
        let untracked = paths.filter { !trackedSet.contains($0) }

        if !trackedToRemove.isEmpty {
            var args = ["rm"]
            if keepLocal { args.append("--cached") }
            args.append("-r")
            args += ["--"] + trackedToRemove
            let result = try await executor.run(args, in: root, timeout: 300)
            if result.exitCode != 0 { messages.append(result.stderr) }
        }

        if !keepLocal {
            for path in untracked {
                let url = root.appendingPathComponent(path)
                var resulting: NSURL?
                do {
                    try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
                } catch {
                    messages.append("\(path)：\(error.localizedDescription)")
                }
            }
        }
        return messages
    }

    /// 清理未跟踪文件（`git clean`）。
    public func cleanUntracked(includeIgnored: Bool = false, includeDirectories: Bool = true, dryRun: Bool = false) async throws -> (result: GitResult, removed: [String]) {
        var probe = ["clean", "-n"]
        if includeIgnored { probe.append("-x") }
        if includeDirectories { probe.append("-d") }
        let listing = try await executor.run(probe, in: root, timeout: 120)
        let removed = listing.stdoutText.split(separator: "\n").map {
            String($0).replacingOccurrences(of: "Would remove ", with: "")
        }
        if dryRun { return (listing, removed) }

        var args = ["clean", "-f"]
        if includeIgnored { args.append("-x") }
        if includeDirectories { args.append("-d") }
        let result = try await executor.run(args, in: root, timeout: 600)
        return (result, removed)
    }
}
