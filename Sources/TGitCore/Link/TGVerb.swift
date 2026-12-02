import Foundation

/// 与 TortoiseGitProc 的 `/command:` 动词命名对齐，便于迁移文档与用户习惯。
public enum TGVerb: String, Sendable, CaseIterable {
    // 查看
    case log
    case diff
    case diffPrevious = "diffprev"
    case unified
    /// 某提交里的文件 vs 当前工作区（TortoiseGit 的 Compare with working tree）。
    /// 只在 App 内的日志 / 版本图 / 仓库浏览器里发起，Finder 右键没有「某提交」这个上下文。
    case compareWithWorktree = "compareworktree"
    case blame
    case revisionGraph = "revisiongraph"
    case repoBrowser = "repobrowser"
    case properties
    case reflog

    // 工作区
    case commit
    case add
    case revert
    case resolve
    case clean
    case rename
    case delete
    case ignore
    /// 搁置（Shelve）：命名、持久的改动暂存，与栈式的 stash 互补
    case shelve

    // 分支辅助
    /// 二分查找（Bisect）：回答 good / bad，定位第一个坏提交
    case bisect

    // 远程
    case pull
    case push
    case fetch
    case sync

    // 分支
    case switchTo = "switch"
    case branch
    case merge
    case rebase
    case tag
    case stash
    case submodule

    // 补丁 / 仓库
    case createPatch = "createpatch"
    case applyPatch = "applypatch"
    case export
    case clone
    case initRepo = "init"
    case addRepo = "addrepo"
    case removeRepo = "removerepo"

    // 系统
    case terminal
    case refresh
    case settings
    case help
    case about

    /// 诊断动词：由扩展自己处理，不唤起主 App。
    /// 作用是让用户亲手触发一次心跳写入，用来验证"菜单回调 → 文件写入"这条链路。
    case selfCheck = "selfcheck"

    public var isDestructive: Bool {
        switch self {
        case .revert, .clean, .delete, .removeRepo, .rename, .ignore, .applyPatch:
            return true
        default:
            return false
        }
    }

    /// 只读动词可放宽签名校验；破坏性动词强制校验。
    public var isReadOnly: Bool {
        switch self {
        case .log, .diff, .diffPrevious, .unified, .compareWithWorktree, .blame, .revisionGraph,
             .repoBrowser, .properties, .reflog, .settings, .help, .about, .refresh, .selfCheck:
            return true
        default:
            return false
        }
    }
}
