import AppKit
import FinderSync
import TGitCore

/// 菜单项要执行的动作。用 representedObject 携带，菜单构建时不做任何实际工作。
final class MenuAction: NSObject {
    let verb: TGVerb
    let root: URL?
    let paths: [URL]

    init(verb: TGVerb, root: URL?, paths: [URL]) {
        self.verb = verb
        self.root = root
        self.paths = paths
    }
}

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
enum MenuBuilder {
    static func build(context: MenuContext,
                      target: AnyObject,
                      action: Selector) -> NSMenu {
        let menu = NSMenu(title: MenuCatalog.submenuTitle)
        menu.autoenablesItems = false

        // 顶层 3 项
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

    private static func isVisible(_ entry: MenuEntry, _ context: MenuContext) -> Bool {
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
        }
    }

    private static func makeItem(_ entry: MenuEntry,
                                 context: MenuContext,
                                 target: AnyObject,
                                 action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: entry.title, action: action, keyEquivalent: "")
        item.target = target
        item.representedObject = MenuAction(verb: entry.verb,
                                            root: context.repoRoot,
                                            paths: context.selection)
        item.image = symbolImage(symbol(for: entry.verb))
        return item
    }

    private static func symbol(for verb: TGVerb) -> String {
        switch verb {
        case .commit: return "checkmark.seal"
        case .log, .reflog: return "list.bullet.rectangle"
        case .diff, .diffPrevious, .unified: return "rectangle.split.2x1"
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

    private static func symbolImage(_ name: String) -> NSImage? {
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        image.size = NSSize(width: 16, height: 16)
        return image
    }
}
