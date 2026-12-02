import AppKit
import SwiftUI
import TGitCore
import TGitKit

/// 窗口调度器。
///
/// 为什么不用 SwiftUI 的 `openWindow(id:value:)`：它要求场景标识事先在 `WindowGroup` 里声明，
/// 而我们需要「同一仓库同一动词复用同一个窗口、不同仓库各开一个」，还要能从
/// `application(_:open:)` 里按 URL 参数动态创建。直接管 NSWindow 更可控。
@MainActor
final class DialogRouter {

    static let shared = DialogRouter()

    private var windows: [String: NSWindow] = [:]

    /// 打开（或前置）某个仓库的某个对话框。
    func open(verb: TGVerb, root: URL, paths: [URL] = []) {
        // 不依赖仓库的动作先处理：在非仓库目录里也能用「克隆」「帮助」「关于」。
        switch verb {
        case .clone:
            openClone()
            return
        case .initRepo:
            openInit(directory: paths.first ?? root)
            return
        case .about:
            openPlain(key: "about", title: "关于 TortoiseGit Mac",
                      content: AnyView(AboutView()), size: NSSize(width: 640, height: 560))
            return
        case .help:
            openPlain(key: "help", title: "帮助",
                      content: AnyView(HelpView()), size: NSSize(width: 740, height: 620))
            return
        default:
            break
        }

        guard let repository = GitService.repository(at: root) else {
            presentError("找不到 git", "无法定位 git 可执行文件，所有仓库操作都不可用。")
            return
        }

        let key = "\(verb.rawValue)#\(root.path)"
        if let existing = windows[key] {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        // 右键点在仓库根目录本身时，paths 里就是根目录——不能拿它当过滤条件，
        // 否则日志窗口会按"仓库名"去过滤，结果是一条都不显示。
        let rootPath = root.standardizedFileURL.path
        let relative = paths.compactMap { path -> String? in
            let full = path.standardizedFileURL.path
            guard full != rootPath else { return nil }
            let prefix = rootPath + "/"
            return full.hasPrefix(prefix) ? String(full.dropFirst(prefix.count)) : path.lastPathComponent
        }

        let content: AnyView
        var size = NSSize(width: 900, height: 580)

        switch verb {
        case .commit, .add:
            let session = RepoSession(root: root, repository: repository)
            content = AnyView(CommitView(session: session))
            size = NSSize(width: 1020, height: 640)

        case .log:
            let session = LogSession(root: root, repository: repository)
            if relative.count == 1 { session.pathFilter = relative[0] }
            content = AnyView(LogView(session: session))
            size = NSSize(width: 1100, height: 680)

        case .sync, .pull, .push, .fetch:
            let session = SyncSession(root: root, repository: repository)
            content = AnyView(SyncView(session: session))
            size = NSSize(width: 760, height: 500)

        case .revert:
            let session = RepoSession(root: root, repository: repository)
            content = AnyView(RevertView(session: session))
            size = NSSize(width: 680, height: 480)

        case .settings:
            let session = SettingsSession(repository: repository)
            content = AnyView(SettingsView(session: session))
            size = NSSize(width: 760, height: 500)

        case .branch, .switchTo:
            let session = BranchSession(root: root, repository: repository)
            content = AnyView(BranchView(session: session))
            size = NSSize(width: 800, height: 580)

        case .tag:
            let session = TagSession(root: root, repository: repository)
            content = AnyView(TagView(session: session))
            size = NSSize(width: 820, height: 580)

        case .merge:
            let session = MergeSession(root: root, repository: repository)
            content = AnyView(MergeView(session: session))
            size = NSSize(width: 800, height: 600)

        case .rebase:
            let session = RebaseSession(root: root, repository: repository)
            content = AnyView(RebaseView(session: session))
            size = NSSize(width: 860, height: 620)

        case .diff, .diffPrevious, .unified:
            // 「与上一版本比较」走 TortoiseGitMerge 式双栏视图；
            // 「显示原始补丁（统一格式）」保留旧的单列渲染。
            let session = DiffSession(root: root, repository: repository, relativePaths: relative,
                                      style: verb == .unified ? .rawPatch : .merge)
            content = AnyView(DiffWindowView(session: session))
            size = NSSize(width: 880, height: 600)

        case .blame:
            let target = relative.first ?? ""
            guard !target.isEmpty else {
                content = AnyView(EmptyTargetView(verb: .blame))
                size = NSSize(width: 420, height: 220)
                break
            }
            let session = BlameSession(root: root, repository: repository, path: target)
            content = AnyView(BlameView(session: session))
            size = NSSize(width: 980, height: 660)

        case .revisionGraph:
            let session = GraphSession(root: root, repository: repository)
            content = AnyView(GraphView(session: session))
            size = NSSize(width: 1120, height: 700)

        case .reflog:
            let session = ReflogSession(root: root, repository: repository)
            content = AnyView(ReflogView(session: session))
            size = NSSize(width: 1060, height: 640)

        case .repoBrowser:
            let session = RepoBrowserSession(root: root, repository: repository)
            content = AnyView(RepoBrowserView(session: session))
            size = NSSize(width: 1020, height: 640)

        case .properties:
            let target = relative.first ?? "."
            let session = PropertiesSession(root: root, repository: repository, path: target)
            content = AnyView(PropertiesView(session: session))
            size = NSSize(width: 600, height: 520)

        case .clean:
            let session = CleanSession(root: root, repository: repository)
            content = AnyView(CleanView(session: session))
            size = NSSize(width: 680, height: 520)

        case .stash:
            let session = StashSession(root: root, repository: repository)
            content = AnyView(StashView(session: session))
            size = NSSize(width: 940, height: 600)

        case .submodule:
            let session = SubmoduleSession(root: root, repository: repository)
            content = AnyView(SubmoduleView(session: session))
            size = NSSize(width: 860, height: 600)

        case .createPatch, .applyPatch:
            guard let workspace = GitService.workspace else {
                content = AnyView(UnavailableFeatureView(verb: verb, root: root))
                size = NSSize(width: 440, height: 260)
                break
            }
            let session = PatchSession(root: root, repository: repository, workspace: workspace)
            session.mode = verb == .applyPatch ? .apply : .create
            content = AnyView(PatchView(session: session))
            size = NSSize(width: 800, height: 600)

        case .export:
            let session = ExportSession(root: root, repository: repository)
            content = AnyView(ExportView(session: session))
            size = NSSize(width: 680, height: 400)

        case .ignore:
            let session = IgnoreSession(root: root, repository: repository, preselect: relative)
            content = AnyView(IgnoreView(session: session))
            size = NSSize(width: 760, height: 560)

        case .rename:
            guard let target = relative.first else {
                content = AnyView(EmptyTargetView(verb: .rename))
                size = NSSize(width: 420, height: 220)
                break
            }
            let session = RenameSession(root: root, repository: repository, path: target)
            content = AnyView(RenameView(session: session))
            size = NSSize(width: 600, height: 320)

        case .delete:
            guard !relative.isEmpty else {
                content = AnyView(EmptyTargetView(verb: .delete))
                size = NSSize(width: 420, height: 220)
                break
            }
            let session = DeleteSession(root: root, repository: repository, paths: relative)
            content = AnyView(DeleteView(session: session))
            size = NSSize(width: 560, height: 460)

        case .resolve:
            let session = ResolveSession(root: root, repository: repository, initialPath: relative.first)
            content = AnyView(ResolveView(session: session))
            size = NSSize(width: 1120, height: 700)

        default:
            content = AnyView(UnavailableFeatureView(verb: verb, root: root))
            size = NSSize(width: 440, height: 260)
        }

        let window = makeWindow(title: windowTitle(verb: verb, root: root),
                                content: content,
                                size: size,
                                key: key)
        windows[key] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 打开全局设置（不绑定仓库）
    func openGlobalSettings() {
        let key = "settings#global"
        if let existing = windows[key] {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let session = SettingsSession(repository: nil)
        let window = makeWindow(title: "TortoiseGit Mac 设置",
                                content: AnyView(SettingsView(session: session)),
                                size: NSSize(width: 760, height: 500),
                                key: key)
        windows[key] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 不绑定仓库也不绑定动词的窗口（关于 / 帮助 / 克隆 / 新建仓库）。
    private func openPlain(key: String, title: String, content: AnyView, size: NSSize) {
        if let existing = windows[key] {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = makeWindow(title: title, content: content,
                                size: size, key: key, autosave: false)
        windows[key] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func openClone() {
        guard let workspace = GitService.workspace else {
            presentError("找不到 git", "无法定位 git 可执行文件，克隆不可用。")
            return
        }
        let session = CloneSession(workspace: workspace)
        openPlain(key: "clone", title: "克隆仓库",
                  content: AnyView(CloneView(session: session)),
                  size: NSSize(width: 760, height: 480))
    }

    func openInit(directory: URL?) {
        guard let workspace = GitService.workspace else {
            presentError("找不到 git", "无法定位 git 可执行文件，无法创建仓库。")
            return
        }
        let session = InitSession(workspace: workspace, suggested: directory)
        openPlain(key: "init", title: "创建仓库",
                  content: AnyView(InitRepoView(session: session)),
                  size: NSSize(width: 660, height: 360))
    }

    // MARK: - 窗口

    private func makeWindow(title: String,
                            content: AnyView,
                            size: NSSize,
                            key: String,
                            autosave: Bool = true) -> NSWindow {
        let hosting = NSHostingView(rootView: content)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.contentView = hosting
        window.identifier = NSUserInterfaceItemIdentifier(key)
        window.setContentSize(size)
        // 最小尺寸就用设计尺寸：窗口上了 frameAutosave 之后会恢复上次的尺寸，
        // 之前恢复成 420×300 把内容挤扁过（用户看到的是"内容被裁掉"）。
        // 同时按屏幕可用区域封顶，免得在小屏上窗口比屏幕还大。
        let visible = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        window.minSize = NSSize(width: min(size.width, visible.width),
                                height: min(size.height, visible.height))
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = false
        window.center()
        // 关于/帮助/克隆这类窗口尺寸固定，记位置反而会让下次打开偏到屏幕外
        if autosave {
            window.setFrameAutosaveName("tgit.window.\(key)")
            // setFrameAutosaveName 会立刻套用上次保存的尺寸，可能比这次设计的小，
            // 就会出现"内容被裁掉"的观感（clean 窗口曾被恢复成 400×300）。
            // 恢复之后再把不足的部分补回设计尺寸。
            let current = window.contentLayoutRect.size
            if current.width < size.width || current.height < size.height {
                window.setContentSize(NSSize(width: max(current.width, size.width),
                                             height: max(current.height, size.height)))
            }
        }
        window.delegate = WindowCloser.shared
        WindowCloser.shared.register(key: key) { [weak self] in
            self?.windows.removeValue(forKey: key)
        }
        return window
    }

    private func windowTitle(verb: TGVerb, root: URL) -> String {
        "\(FeatureNaming.chinese(verb)) — \(root.lastPathComponent)"
    }

    private func presentError(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}

/// 窗口关闭时把自己从路由表里摘掉，避免字典持有已关闭窗口。
@MainActor
final class WindowCloser: NSObject, NSWindowDelegate {
    static let shared = WindowCloser()
    private var handlers: [String: () -> Void] = [:]

    func register(key: String, handler: @escaping () -> Void) {
        handlers[key] = handler
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let identifier = window.identifier?.rawValue,
              let handler = handlers[identifier] else { return }
        handler()
        handlers.removeValue(forKey: identifier)
    }
}
