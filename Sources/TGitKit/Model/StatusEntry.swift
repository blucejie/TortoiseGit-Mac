import Foundation
import TGitCore

/// 一条工作区变更记录，对应 `git status --porcelain=v2` 的一行。
///
/// 与 `OverlayState` 的关系：`OverlayState` 是"给 Finder 画角标用的九宫格"，
/// 信息量刻意压到最小；`StatusEntry` 是"给提交对话框用的完整记录"，
/// 保留 XY 两列、重命名来源、子模块标记，才能画出 TortoiseGit 那种分组列表。
public struct StatusEntry: Sendable, Hashable, Identifiable {
    /// 仓库相对路径
    public let path: String
    /// 绝对路径
    public let absolutePath: String
    /// 暂存区状态字符（X 列）。未跟踪/已忽略时为 nil。
    public let x: Character?
    /// 工作区状态字符（Y 列）。未跟踪/已忽略时为 nil。
    public let y: Character?
    /// 子模块状态字段，如 `S.M.`；非子模块为 `N...`
    public let sub: String
    /// 重命名/复制的原路径
    public let origPath: String?
    /// 记录种类
    public let kind: Kind

    public var id: String { absolutePath }

    public enum Kind: Sendable, Hashable {
        case tracked      // 1 / 2 记录
        case unmerged     // u 记录
        case untracked    // ? 记录
        case ignored      // ! 记录
    }

    public var isSubmodule: Bool { sub.hasPrefix("S") }

    /// 暂存区有变更（X 列不是 '.' 或 '?'）
    public var hasIndexChange: Bool {
        guard let x else { return false }
        return x != "." && x != " " && x != "?"
    }

    /// 工作区有变更（Y 列不是 '.' 或 '?'）
    public var hasWorktreeChange: Bool {
        guard let y else { return false }
        return y != "." && y != " " && y != "?"
    }

    /// 该条目是否可以进入暂存区（未跟踪可 add，已忽略不可）
    public var canStage: Bool { kind == .untracked || hasWorktreeChange }

    public var isConflicted: Bool { kind == .unmerged }

    /// 中文状态描述，用于列表第二列
    public var statusText: String {
        switch kind {
        case .untracked: return L10n.t("state.untracked", "未跟踪")
        case .ignored: return L10n.t("state.ignored", "已忽略")
        case .unmerged: return L10n.t("state.conflict", "冲突")
        case .tracked:
            let parts = [
                hasIndexChange ? Self.label(for: x, staged: true) : nil,
                hasWorktreeChange ? Self.label(for: y, staged: false) : nil,
            ].compactMap { $0 }
            return parts.isEmpty ? L10n.t("state.unchanged", "无变化") : parts.joined(separator: " / ")
        }
    }

    private static func label(for column: Character?, staged: Bool) -> String? {
        guard let column else { return nil }
        switch column {
        case "M": return staged ? L10n.t("state.stagedModified", "已暂存修改")
                                : L10n.t("state.modified", "已修改")
        case "A": return L10n.t("state.stagedAdded", "已暂存新增")
        case "D": return staged ? L10n.t("state.stagedDeleted", "已暂存删除")
                                : L10n.t("state.deleted", "已删除")
        case "R": return L10n.t("state.renamed", "已重命名")
        case "C": return L10n.t("state.copied", "已复制")
        case "T": return L10n.t("state.typeChanged", "类型变更")
        case "U": return L10n.t("state.conflict", "冲突")
        default: return nil
        }
    }

    /// → Finder 角标状态
    public var overlayState: OverlayState {
        switch kind {
        case .untracked: return .unversioned
        case .ignored: return .ignored
        case .unmerged: return .conflicted
        case .tracked:
            if isSubmodule && (hasWorktreeChange || hasIndexChange) { return .external }
            if let x, let y {
                if x == "A" { return .added }
                if x == "D" || y == "D" { return .deleted }
                if x == "R" || x == "C" { return .modified }
                if x == "M" || y == "M" || x == "T" || y == "T" { return .modified }
                return .normal
            }
            return .normal
        }
    }
}

/// 一次 `git status` 的完整快照。
public struct StatusSnapshot: Sendable {
    public let root: URL
    public let branch: String?
    public let upstream: String?
    public let ahead: Int
    public let behind: Int
    public let headOID: String?
    public let entries: [StatusEntry]
    public let generatedAt: Date
    public let duration: TimeInterval

    public var staged: [StatusEntry] {
        entries.filter { $0.hasIndexChange || ($0.kind == .tracked && $0.x == "A") }
    }

    public var unstaged: [StatusEntry] {
        entries.filter { $0.hasWorktreeChange && !$0.hasIndexChange }
    }

    public var untracked: [StatusEntry] { entries.filter { $0.kind == .untracked } }
    public var ignored: [StatusEntry] { entries.filter { $0.kind == .ignored } }
    public var conflicted: [StatusEntry] { entries.filter { $0.isConflicted } }

    /// TortoiseGit 提交窗口默认勾选的条目：所有非忽略、非冲突条目。
    /// 冲突文件必须先在「解决冲突」里处理掉，否则 git 会拒绝提交。
    public var committable: [StatusEntry] {
        entries.filter { $0.kind != .ignored && !$0.isConflicted }
    }

    /// 仓库根是否处于 detached HEAD
    public var isDetached: Bool { branch == nil || branch == "(detached)" }

    public var branchSummary: String {
        let name = branch ?? L10n.t("state.unknownBranch", "(未知分支)")
        var parts = [name]
        if ahead > 0 { parts.append(L10n.t("state.ahead", "领先 %d", [ahead])) }
        if behind > 0 { parts.append(L10n.t("state.behind", "落后 %d", [behind])) }
        return parts.joined(separator: " · ")
    }
}

public extension StatusSnapshot {
    /// 从快照派生给 Finder 用的「绝对路径 → 状态」映射（含目录聚合）。
    func overlayStates(includeIgnored: Bool) -> (files: [String: OverlayState], directories: [String: OverlayState]) {
        var files: [String: OverlayState] = [:]
        for entry in entries {
            if entry.kind == .ignored && !includeIgnored { continue }
            let state = entry.overlayState
            if state == .normal { continue }
            files[entry.absolutePath] = state
        }
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        var directories: [String: OverlayState] = [:]
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        for (path, state) in files {
            guard state != .ignored else { continue }
            var parent = (path as NSString).deletingLastPathComponent
            while parent.count > rootPath.count, parent.hasPrefix(rootPrefix) {
                directories[parent] = OverlayState.highest(directories[parent] ?? .normal, state)
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        return (files, directories)
    }
}
