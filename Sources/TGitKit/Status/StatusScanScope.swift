import Foundation
import TGitCore

/// 决定一次状态刷新要不要、以及怎样缩小范围。
///
/// FSEvents 给的是「哪些路径动了」，但并不是每条路径都值得跑 `git status`：
/// 落在忽略目录里的改动 git 根本不关心；反过来，`.git/` 或 `.gitignore` 变了，
/// 任何文件的状态都可能跟着变，只能全量。
///
/// 单独放在 TGitKit 而不是协调器里，是因为这套判定全是边界条件，必须能单测。
public enum StatusScanScope {

    /// 一次给太多路径，拼出来的命令行比全量扫描还贵。
    public static let pathLimit = 256

    public enum Decision: Equatable {
        /// 全量扫描
        case full
        /// 只扫这些绝对路径，结果并进上一次的全量结果
        case partial([String])
        /// 改动都不影响 git 状态（例如落在忽略目录里），这次什么都不用做
        case nothing
    }

    public static func decide(changedPaths: [String], root: String, base: RepoStatus?) -> Decision {
        guard let base, !changedPaths.isEmpty else { return .full }

        let prefix = root.hasSuffix("/") ? root : root + "/"
        var scope = Set<String>()

        for raw in changedPaths {
            let path = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
            // 仓库外的路径（符号链接、仓库被移动）：说不清，退回全量
            guard path.hasPrefix(prefix), path.count > prefix.count else { return .full }
            let relative = String(path.dropFirst(prefix.count))

            // 索引 / HEAD / 引用变了，任何文件的状态都可能变
            if relative == ".git" || relative.hasPrefix(".git/") { return .full }

            // 改一条忽略规则能把成千上万个文件的状态翻过来
            let name = (path as NSString).lastPathComponent
            if name == ".gitignore" || name == ".gitattributes" || name == ".gitmodules" { return .full }

            // 忽略目录内部：`--ignored=matching` 对路径限制不吐内容，
            // 局部扫反而会把目录的忽略角标删掉，所以这里什么都不做
            if hasIgnoredAncestor(path, states: base.fileStates) { continue }

            scope.insert(path)
        }

        if scope.isEmpty { return .nothing }
        if scope.count > pathLimit { return .full }
        return .partial(Array(scope))
    }

    private static func hasIgnoredAncestor(_ path: String, states: [String: OverlayState]) -> Bool {
        var parent = (path as NSString).deletingLastPathComponent
        while parent.count > 1 {
            if states[parent] == OverlayState.ignored { return true }
            let next = (parent as NSString).deletingLastPathComponent
            if next == parent { break }
            parent = next
        }
        return false
    }
}
