import Foundation

/// 菜单项的适用范围，决定在什么右键上下文里出现。
public enum MenuScope: Sendable {
    /// 任何位置都显示
    case always
    /// 仅在仓库内显示
    case inRepo
    /// 仅在非仓库目录显示
    case outsideRepo
    /// 仅当选中了文件或目录
    case requiresSelection
    /// 仅单选
    case singleSelectionOnly
    /// 选中了文件或文件夹（目录也允许：对目录就是"这个目录下的全部改动"）
    case selectionOnly
}

public struct MenuEntry: Sendable {
    public let verb: TGVerb
    public let titleKey: String
    /// 兜底标题：漏配语言时显示的原文，同时是中文表的唯一真相来源。
    public let fallbackTitle: String
    public let scope: MenuScope
    /// 是否置顶显示（TortoiseGit 允许把 3 项提到资源管理器顶层）
    public let isTopLevel: Bool

    /// 菜单显示标题。运行时取词：Finder 每次右键都会重新构建菜单，
    /// 所以切语言后不需要重启扩展。
    public var title: String { L10n.t(titleKey, fallbackTitle) }

    public init(_ verb: TGVerb, _ titleKey: String, _ fallbackTitle: String,
                scope: MenuScope = .inRepo, isTopLevel: Bool = false) {
        self.verb = verb
        self.titleKey = titleKey
        self.fallbackTitle = fallbackTitle
        self.scope = scope
        self.isTopLevel = isTopLevel
    }
}

public struct MenuGroup: Sendable {
    public let title: String?
    public let entries: [MenuEntry]

    public init(title: String?, entries: [MenuEntry]) {
        self.title = title
        self.entries = entries
    }
}

/// TortoiseGit 右键菜单的完整结构（对齐官方文档的分组与顺序）。
///
/// 阶段标注见 docs/menu-matrix.md。Phase 0 先全部渲染出来验证菜单容量与延迟，
/// 未实现的动词在主 App 侧返回"尚未实现"提示，不影响原型验证。
public enum MenuCatalog {
    /// 顶层快捷项（TortoiseGit 默认在资源管理器顶层显示 3 项）
    public static let topLevel: [MenuEntry] = [
        MenuEntry(.commit, "menu.top.commit", "Git 提交…", scope: .inRepo, isTopLevel: true),
        MenuEntry(.sync, "menu.top.sync", "Git 同步…", scope: .inRepo, isTopLevel: true),
    ]

    public static let groups: [MenuGroup] = [
        MenuGroup(title: "查看", entries: [   // l10n:ignore —— 分组标题不渲染
            MenuEntry(.log, "menu.view.log", "显示日志"),
            // Windows TortoiseGit 的「Diff」= 工作区 vs HEAD。
            // 允许多选，也允许选目录（= 该目录下的全部改动），所以在仓库里随便右键都能看到。
            MenuEntry(.diff, "menu.view.diff", "差异（Diff）", scope: .selectionOnly),
            // 「与上一版本比较」= 工作区 vs 该文件的上一版本（最后一次提交的父版本）
            MenuEntry(.diffPrevious, "menu.view.diffPrevious", "与上一版本比较", scope: .singleSelectionOnly),
            MenuEntry(.unified, "menu.view.unified", "显示原始补丁（统一格式）", scope: .singleSelectionOnly),
            MenuEntry(.blame, "menu.view.blame", "Blame（逐行归属）", scope: .singleSelectionOnly),
            MenuEntry(.revisionGraph, "menu.view.revisionGraph", "版本图"),
            MenuEntry(.repoBrowser, "menu.view.repoBrowser", "仓库浏览器"),
            MenuEntry(.properties, "menu.view.properties", "属性", scope: .singleSelectionOnly),
            MenuEntry(.reflog, "menu.view.reflog", "引用日志"),
        ]),
        MenuGroup(title: nil, entries: [
            MenuEntry(.commit, "menu.file.commit", "提交…"),
            MenuEntry(.add, "menu.file.add", "添加到索引", scope: .requiresSelection),
            MenuEntry(.revert, "menu.file.revert", "还原…", scope: .requiresSelection),
            MenuEntry(.resolve, "menu.file.resolve", "解决冲突…", scope: .requiresSelection),
            MenuEntry(.clean, "menu.file.clean", "清理…"),
            MenuEntry(.rename, "menu.file.rename", "重命名…", scope: .singleSelectionOnly),
            MenuEntry(.delete, "menu.file.delete", "删除…", scope: .requiresSelection),
            MenuEntry(.ignore, "menu.file.ignore", "忽略…", scope: .requiresSelection),
            MenuEntry(.shelve, "menu.file.shelve", "搁置 / 恢复改动…"),
        ]),
        MenuGroup(title: nil, entries: [
            MenuEntry(.pull, "menu.remote.pull", "拉取…"),
            MenuEntry(.push, "menu.remote.push", "推送…"),
            MenuEntry(.fetch, "menu.remote.fetch", "获取…"),
            MenuEntry(.sync, "menu.remote.sync", "同步…"),
        ]),
        MenuGroup(title: nil, entries: [
            MenuEntry(.switchTo, "menu.branch.switchTo", "切换/检出…"),
            MenuEntry(.branch, "menu.branch.branch", "创建分支…"),
            MenuEntry(.merge, "menu.branch.merge", "合并…"),
            MenuEntry(.rebase, "menu.branch.rebase", "变基…"),
            MenuEntry(.tag, "menu.branch.tag", "打标签…"),
            MenuEntry(.bisect, "menu.branch.bisect", "二分查找（Bisect）…"),
            MenuEntry(.stash, "menu.branch.stash", "储藏…"),
            MenuEntry(.submodule, "menu.branch.submodule", "子模块…"),
        ]),
        MenuGroup(title: nil, entries: [
            MenuEntry(.createPatch, "menu.patch.createPatch", "创建补丁…"),
            MenuEntry(.applyPatch, "menu.patch.applyPatch", "应用补丁…"),
            MenuEntry(.export, "menu.patch.export", "导出…"),
            MenuEntry(.clone, "menu.patch.clone", "克隆…", scope: .always),
            MenuEntry(.initRepo, "menu.patch.initRepo", "在此创建仓库", scope: .outsideRepo),
        ]),
        MenuGroup(title: nil, entries: [
            MenuEntry(.addRepo, "menu.repo.addRepo", "添加此目录到 TortoiseGit", scope: .always),
            MenuEntry(.removeRepo, "menu.repo.removeRepo", "从 TortoiseGit 移除", scope: .inRepo),
            MenuEntry(.terminal, "menu.repo.terminal", "在终端中打开", scope: .always),
            MenuEntry(.refresh, "menu.repo.refresh", "刷新状态", scope: .inRepo),
            MenuEntry(.settings, "menu.repo.settings", "设置…", scope: .always),
            MenuEntry(.help, "menu.repo.help", "帮助", scope: .always),
            MenuEntry(.about, "menu.repo.about", "关于 TortoiseGit Mac", scope: .always),
        ]),
        // 诊断组：不面向日常使用，但从外部无法观测扩展是否被加载时，它是最快的确认手段。
        MenuGroup(title: "诊断", entries: [   // l10n:ignore —— 分组标题不渲染
            MenuEntry(.selfCheck, "menu.diag.selfCheck", "扩展自检", scope: .always),
        ]),
    ]

    /// 子菜单标题
    public static let submenuTitle = "TortoiseGit"

    /// 展开后的全部条目（顶层 + 各分组）。用于完整性校验与文档生成。
    public static var allEntries: [MenuEntry] {
        topLevel + groups.flatMap(\.entries)
    }
}
