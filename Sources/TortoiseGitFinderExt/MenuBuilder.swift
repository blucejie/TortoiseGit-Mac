import AppKit
import FinderSync
import TGitCore

/// 右键上下文的快照。构建菜单只需要它，不需要碰文件系统。
struct MenuContext {
    let selection: [URL]
    let target: URL?
    let repoRoot: URL?
    let menuKind: FIMenuKind

    var isInsideRepo: Bool { repoRoot != nil }
    var hasSelection: Bool { !selection.isEmpty }
    var isSingle: Bool { selection.count == 1 }
}

/// 纯函数：上下文 → NSMenu。零 IO、零 stat、零 git，目标 5ms 内返回。
///
/// 这一点非常关键：Finder 会在右键时同步等这个菜单，任何磁盘访问都会让右键"卡一下"。
///
/// 动作的传递走**双通道**，因为 FinderSync 的菜单是跨进程的，任何单通道都可能被静默丢弃：
/// 1. `representedObject` 放 plist 字典（verb / root / paths）——标准做法，但实测
///    macOS 14.6 上 Finder 交回来的菜单项里它是 nil，等于不可用。
/// 2. `tag` 指向本实例内的动作表——**实际生效的就是这条**。
///
/// 两条都留着：一是成本极低，二是若哪天系统开始保留 representedObject，
/// 也不至于因为只依赖 tag 而在扩展重启后失效。
final class MenuFactory {
    private var actions: [Int: MenuActionPayload] = [:]
    private var nextTag = 1000
    /// 防止长时间运行后动作表无限膨胀（每次右键都会重建一次菜单，约 25 个条目）。
    /// 实测只有 tag 通道真正可用，所以这个表是**主通道**，容量给足：
    /// 2000 条 ≈ 80 次右键，远超"打开菜单后停顿很久才点"的现实场景。
    private let actionLimit = 2000

    func build(context: MenuContext,
               target: AnyObject,
               action: Selector) -> NSMenu {
        let menu = NSMenu(title: MenuCatalog.submenuTitle)
        menu.autoenablesItems = false

        // 顶层快捷项（TortoiseGit 默认把提交/同步提到资源管理器顶层）
        for entry in MenuCatalog.topLevel where isVisible(entry, context) {
            menu.addItem(makeItem(entry, context: context, target: target, action: action))
        }

        // TortoiseGit ▸ 子菜单
        let submenuItem = NSMenuItem(title: MenuCatalog.submenuTitle, action: nil, keyEquivalent: "")
        submenuItem.image = symbolImage("tortoise")
        let submenu = NSMenu(title: MenuCatalog.submenuTitle)
        submenu.autoenablesItems = false

        for (index, group) in MenuCatalog.groups.enumerated() {
            let entries = group.entries.filter { isVisible($0, context) }
            guard !entries.isEmpty else { continue }
            if index > 0, !submenu.items.isEmpty, !(submenu.items.last?.isSeparatorItem ?? true) {
                submenu.addItem(.separator())
            }
            for entry in entries {
                submenu.addItem(makeItem(entry, context: context, target: target, action: action))
            }
        }

        submenuItem.submenu = submenu
        menu.addItem(submenuItem)
        return menu
    }

    func action(forTag tag: Int) -> MenuActionPayload? {
        actions[tag]
    }

    // MARK: - 编解码

    /// 兼容旧调用点：编码走 TGitCore，保证主 App / 扩展 / 单测共用同一份实现。
    static func payload(for action: MenuActionPayload) -> NSDictionary {
        action.dictionary as NSDictionary
    }

    static func decode(_ object: Any?) -> MenuActionPayload? {
        MenuActionPayload(any: object)
    }

    // MARK: - 构建细节

    private func isVisible(_ entry: MenuEntry, _ context: MenuContext) -> Bool {
        switch entry.scope {
        case .always:
            return true
        case .inRepo:
            return context.isInsideRepo
        case .outsideRepo:
            return !context.isInsideRepo
        case .requiresSelection:
            return context.isInsideRepo && context.hasSelection
        case .singleSelectionOnly:
            return context.isInsideRepo && context.isSingle
        case .selectionOnly:
            // 目录也放行：选目录时的「差异」= 该目录下的全部改动。
            // 只看 URL 是否带目录尾斜杠，不 stat——Finder 右键要 5ms 内返回。
            return context.isInsideRepo && context.hasSelection
        }
    }

    private func makeItem(_ entry: MenuEntry,
                          context: MenuContext,
                          target: AnyObject,
                          action: Selector) -> NSMenuItem {
        let menuAction = MenuActionPayload(verb: entry.verb,
                                           root: context.repoRoot,
                                           paths: context.selection)

        let tag = nextTag
        nextTag += 1
        actions[tag] = menuAction
        if actions.count > actionLimit {
            // 丢掉最旧的一半：tag 单调递增，按大小切即可
            let cutoff = nextTag - actionLimit / 2
            actions = actions.filter { $0.key >= cutoff }
        }

        let item = NSMenuItem(title: entry.title, action: action, keyEquivalent: "")
        item.target = target
        item.tag = tag
        item.representedObject = Self.payload(for: menuAction)
        item.image = symbolImage(symbol(for: entry.verb))
        return item
    }

    private func symbol(for verb: TGVerb) -> String {
        switch verb {
        case .commit: return "checkmark.seal"
        case .log, .reflog: return "list.bullet.rectangle"
        case .diff, .diffPrevious, .unified: return "rectangle.split.2x1"
        case .compareWithWorktree: return "arrow.left.arrow.right.square"
        case .blame: return "text.alignleft"
        case .revisionGraph: return "point.3.connected.trianglepath.dotted"
        case .repoBrowser: return "folder"
        case .properties: return "info.circle"
        case .add: return "plus.circle"
        case .revert: return "arrow.uturn.backward"
        case .resolve: return "exclamationmark.triangle"
        case .clean: return "trash.slash"
        case .rename: return "pencil"
        case .delete: return "trash"
        case .ignore: return "eye.slash"
        case .pull: return "arrow.down.circle"
        case .push: return "arrow.up.circle"
        case .fetch: return "arrow.down.and.line.horizontal.and.arrow.up"
        case .sync: return "arrow.triangle.2.circlepath"
        case .switchTo: return "arrow.left.arrow.right"
        case .branch: return "arrow.triangle.branch"
        case .merge: return "arrow.triangle.merge"
        case .rebase: return "arrow.up.arrow.down"
        case .tag: return "tag"
        case .stash: return "archivebox"
        case .shelve: return "shippingbox"
        case .bisect: return "arrow.triangle.capsulepath"
        case .submodule: return "square.stack.3d.up"
        case .createPatch, .applyPatch: return "doc.badge.plus"
        case .export: return "square.and.arrow.up"
        case .clone: return "square.on.square"
        case .initRepo: return "plus.square"
        case .addRepo: return "pin"
        case .removeRepo: return "pin.slash"
        case .terminal: return "terminal"
        case .refresh: return "arrow.clockwise"
        case .settings: return "gearshape"
        case .help: return "questionmark.circle"
        case .about: return "tortoise"
        case .selfCheck: return "stethoscope"
        }
    }

    private func symbolImage(_ name: String) -> NSImage? {
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        image.size = NSSize(width: 16, height: 16)
        return image
    }
}
