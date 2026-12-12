import Foundation
import TGitCore

// MARK: - 搁置（Shelve）

/// TortoiseGit 的 Shelve：把工作区改动存成一个命名补丁，文件回到 HEAD 状态，
/// 之后随时可以 Unshelve 应用回来。与 stash 的区别是货架是**命名、持久**的——
/// stash 是栈，货架是抽屉；适合「这活儿先放两周」而不是「临时切一下分支」。
///
/// 实现走补丁文件（存放在 `.git/shelves/` 内，git 不会跟踪），与 TortoiseGit 的做法一致：
/// 内容包含二进制差异，恢复用 `git apply --3way`，文件被移动 / 重命名也能还原。
public struct ShelfEntry: Identifiable, Equatable, Sendable {
    public let name: String
    public let fileDate: Date
    public let fileSize: Int
    /// 补丁里涉及的路径（来自 diff --git 头）
    public let paths: [String]

    public var id: String { name }
    private static let displayDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    public var displayDate: String {
        Self.displayDateFormatter.string(from: fileDate)
    }
}

extension GitRepository {
    public struct ShelveError: LocalizedError, Sendable {
        public let message: String
        public var errorDescription: String? { message }
        public init(_ message: String) { self.message = message }
    }

    private var shelvesRoot: URL {
        // `.git` 可能是文件（worktree/submodule），先解析真实仓库目录
        let gitPath = root.appendingPathComponent(".git")
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: gitPath.path, isDirectory: &isDir), !isDir.boolValue {
            // worktree：.git 文件里写 gitdir: <路径>
            if let content = try? String(contentsOf: gitPath, encoding: .utf8),
               let line = content.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }),
               let gitdir = URL(fileURLWithPath: line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces),
                                relativeTo: gitPath.deletingLastPathComponent()).standardizedFileURL as URL? {
                return gitdir.appendingPathComponent("shelves", isDirectory: true)
            }
        }
        return gitPath.appendingPathComponent("shelves", isDirectory: true)
    }

    /// 列出全部货架。目录不存在时返回空数组（还没搁置过任何东西）。
    public func shelves() -> [ShelfEntry] {
        let fm = FileManager.default
        let dir = shelvesRoot
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        return files
            .filter { $0.pathExtension == "patch" }
            .compactMap { url -> ShelfEntry? in
                let name = url.deletingPathExtension().lastPathComponent
                guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
                let paths = content.split(separator: "\n")
                    .compactMap { line -> String? in
                        guard line.hasPrefix("diff --git a/") else { return nil }
                        // diff --git a/<path> b/<path>
                        let tail = line.dropFirst("diff --git a/".count)
                        return tail.split(separator: " b/").last.map(String.init)
                    }
                let attrs = try? fm.attributesOfItem(atPath: url.path)
                let date = (attrs?[.modificationDate] as? Date) ?? Date()
                let size = (attrs?[.size] as? Int) ?? 0
                return ShelfEntry(name: name, fileDate: date, fileSize: size, paths: paths)
            }
            .sorted { $0.fileDate > $1.fileDate }
    }

    /// 把当前改动存为货架。
    ///
    /// - Parameter paths: 只搁置这些路径；nil 表示全部已跟踪改动（含暂存区）。
    ///   未跟踪文件不进货架——它们不属于 diff，删除也不会丢（TortoiseGit 同样默认不含）。
    /// 搁置成功后这些文件恢复到 HEAD 状态。
    @discardableResult
    public func shelve(name: String, paths: [String]? = nil) async throws -> GitResult {
        let cleanName = name.trimmingCharacters(in: .whitespaces)
        guard !cleanName.isEmpty else { throw ShelveError(L10n.t("shelve.error.emptyName", "货架名字不能为空")) }
        if cleanName.contains("/") || cleanName.contains("\\") {
            throw ShelveError(L10n.t("shelve.error.pathSeparator", "货架名字不能包含路径分隔符"))
        }
        if shelves().contains(where: { $0.name == cleanName }) {
            throw ShelveError(L10n.t("shelve.error.duplicate",
                                     "已有同名的货架「%@」，换一个名字或先删除它", [cleanName]))
        }

        var args = ["--no-optional-locks", "diff", "HEAD", "--binary", "--full-index"]
        if let paths, !paths.isEmpty {
            args += ["--"] + paths
        }
        let diff = try await executor.run(args, in: root, timeout: 120)
        guard diff.exitCode == 0 else {
            throw GitError.nonZeroExit(diff.exitCode, diff.stderr)
        }
        let patch = diff.stdoutText
        guard !patch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ShelveError(L10n.t("shelve.error.nothing", "没有可搁置的改动（工作区与上次提交一致）"))
        }

        let dir = shelvesRoot
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("\(cleanName).patch")
        try patch.write(to: fileURL, atomically: true, encoding: .utf8)

        // 恢复到 HEAD 状态。只搁置部分路径时也只恢复这些路径。
        var restore = ["restore", "--source=HEAD", "--staged", "--worktree"]
        if let paths, !paths.isEmpty {
            restore += ["--"] + paths
        } else {
            restore += ["--", "."]
        }
        let restoreResult = try await executor.run(restore, in: root, timeout: 300)
        if restoreResult.exitCode != 0 {
            // 恢复失败时把补丁删掉，避免「货架说有、工作区也还有」的双重状态
            try? FileManager.default.removeItem(at: fileURL)
            throw GitError.nonZeroExit(restoreResult.exitCode, restoreResult.stderr)
        }
        return restoreResult
    }

    /// 应用货架。`--3way` 保证补丁基于旧版本时尽量自动合并；冲突会在输出里列出。
    /// 应用成功后**保留**货架（可以再次应用，比如放到另一个分支上），删除走 deleteShelve。
    @discardableResult
    public func unshelve(name: String) async throws -> GitResult {
        let fileURL = shelvesRoot.appendingPathComponent("\(name).patch")
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw ShelveError(L10n.t("shelve.error.notFound", "找不到货架「%@」", [name]))
        }
        return try await executor.run(
            ["apply", "--3way", "--binary", "--whitespace=nowarn", fileURL.path],
            in: root, timeout: 300)
    }

    @discardableResult
    public func deleteShelve(name: String) async throws -> GitResult {
        let fileURL = shelvesRoot.appendingPathComponent("\(name).patch")
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw ShelveError(L10n.t("shelve.error.notFound", "找不到货架「%@」", [name]))
        }
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch {
            throw ShelveError(L10n.t("shelve.error.deleteFailed", "删除失败：%@", [error.localizedDescription]))
        }
        return GitResult.empty
    }
}
