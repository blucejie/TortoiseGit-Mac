import Foundation
import TGitCore

/// 一次推送的全部参数。
///
/// 单独抽成值类型（而不是在 UI 里拼字符串）有两个原因：
/// 1. 推送面板要让用户选远程 / 分支 / 上游 / 强推，参数组合多，拼错了只会在 git 报错时才发现；
/// 2. 命令拼装可以单测，避免「界面勾了、命令没带」这类漂移。
public struct PushOptions: Equatable, Sendable {

    /// 标签怎么跟着走。
    public enum Tags: String, CaseIterable, Sendable, Identifiable {
        case none
        case follow
        case all

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .none: return L10n.t("push.options.none", "不推送标签")
            case .follow: return L10n.t("push.options.follow", "只推跟随提交的标签（--follow-tags）")
            case .all: return L10n.t("push.options.all", "推送全部标签（--tags）")
            }
        }
    }

    /// 远程名。nil 表示交给 git 自己决定（分支跟踪的远程，否则 origin）。
    public var remote: String?
    /// 本地分支名。nil 表示当前分支。
    public var sourceBranch: String?
    /// 远端分支名。空或与本地同名时只推一个引用名。
    public var targetBranch: String?
    /// `--set-upstream`：推完把本地分支的上游绑到这次推送的目的地。
    public var setUpstream: Bool
    /// `--force-with-lease`：只在远端没被别人动过时才覆盖。
    public var forceWithLease: Bool
    public var tags: Tags
    public var dryRun: Bool

    public init(remote: String? = nil,
                sourceBranch: String? = nil,
                targetBranch: String? = nil,
                setUpstream: Bool = false,
                forceWithLease: Bool = false,
                tags: Tags = .none,
                dryRun: Bool = false) {
        self.remote = remote
        self.sourceBranch = sourceBranch
        self.targetBranch = targetBranch
        self.setUpstream = setUpstream
        self.forceWithLease = forceWithLease
        self.tags = tags
        self.dryRun = dryRun
    }

    /// 引用规格：本地与远端同名时退化为 `main`，不同名才写 `main:release`。
    public var refspec: String? {
        guard let source = sourceBranch?.trimmingCharacters(in: .whitespaces), !source.isEmpty else {
            return nil
        }
        let target = (targetBranch ?? "").trimmingCharacters(in: .whitespaces)
        if target.isEmpty || target == source { return source }
        return "\(source):\(target)"
    }

    /// 真正交给 git 的 argv（不含可执行文件路径）。
    public var arguments: [String] {
        var args = ["push", "--progress"]
        if forceWithLease { args.append("--force-with-lease") }
        if setUpstream { args.append("--set-upstream") }
        if dryRun { args.append("--dry-run") }
        switch tags {
        case .none: break
        case .follow: args.append("--follow-tags")
        case .all: args.append("--tags")
        }
        if let remote = remote?.trimmingCharacters(in: .whitespaces), !remote.isEmpty {
            args.append(remote)
        }
        if let refspec = self.refspec { args.append(refspec) }
        return args
    }

    /// 面板里给人看的命令行：`--progress` 对用户没有信息量，展示时去掉。
    public var displayCommand: String {
        "git " + arguments.filter { $0 != "--progress" }.joined(separator: " ")
    }
}
