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
    /// 窗口被重新唤起时的刷新动作（差异窗口据此重跑 git；有未保存修改时会自己跳过）
    private var refreshHandlers: [String: () -> Void] = [:]

    /// 打开（或前置）某个仓库的某个对话框。
    ///
    /// - Parameter revision: 只有「与工作区比较」用得上（左侧那个提交）。
    func open(verb: TGVerb, root: URL, paths: [URL] = [], revision: String? = nil) {
        // 不依赖仓库的动作先处理：在非仓库目录里也能用「克隆」「帮助」「关于」。
        switch verb {
        case .clone:
            openClone()
            return
        case .initRepo:
            openInit(directory: paths.first ?? root)
            return
        case .about:
            openPlain(key: "about", title: L10n.t("window.about", "关于 TortoiseGit Mac"),
                      content: AnyView(AboutView()), size: NSSize(width: 640, height: 560))
            return
        case .help:
            openPlain(key: "help", title: L10n.t("window.help", "帮助"),
                      content: AnyView(HelpView()), size: NSSize(width: 740, height: 620))
            return
        case .terminal:
            openTerminal(at: paths.first ?? root)
            return
        case .addRepo:
            // 不需要 git 仓库实例：注册表只认目录路径，BadgeWatcher 自己会处理非仓库目录
            AppModel.shared.registerRepo(paths.first ?? root)
            return
        case .removeRepo:
            AppModel.shared.removeRepo(at: paths.first ?? root)
            return
        case .refresh:
            AppModel.shared.refreshRepo(at: root)
            return
        case .selfCheck:
            // 结果写进主窗口的日志面板，所以先把主窗口带到前台
            MainWindowPolicy.shared.userWantsDashboard()
            AppModel.shared.runSelfCheck()
            return
        default:
            break
        }

        guard let repository = GitService.repository(at: root) else {
            presentError(L10n.t("git.missing.title", "找不到 git"),
                     L10n.t("git.missing.all", "无法定位 git 可执行文件，所有仓库操作都不可用。"))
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

        // 差异窗口必须按「文件 + 比较目标」区分，否则同一仓库比较第二个文件时
        // 只会把旧窗口前置，内容还是第一个文件。
        let key = windowKey(verb: verb, root: root, relative: relative, revision: revision)
        if let existing = windows[key] {
            refreshHandlers[key]?()
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let content: AnyView
        var size = NSSize(width: 900, height: 580)
        /// 关闭前询问（差异窗口用它拦"有未保存修改"）
        var closeGuard: (() -> Bool)?
        /// 退出 App 前询问
        var terminationGuard: (() -> Bool)?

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
            // 从菜单点「推送…」时直接把参数面板弹出来，省掉再点一次「推送…」按钮
            content = AnyView(SyncView(session: session, opensPushOnAppear: verb == .push))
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

        case .diff, .diffPrevious, .unified, .compareWithWorktree:
            // 「差异」/「上一版本」走 TortoiseGitMerge 式双栏；
            // 「显示原始补丁」保留旧的单列渲染；「与工作区比较」左侧是某个提交。
            var target: DiffSession.Target = .worktreeVsHead
            var valid = true
            switch verb {
            case .diffPrevious:
                if relative.count == 1 {
                    target = .worktreeVsPrevious(path: relative[0])
                } else {
                    valid = false
                }
            case .compareWithWorktree:
                // 没有指定路径 = 整个提交与工作区比较（对齐 TortoiseGit 日志窗口在
                // 提交行上的「与工作区比较」）；指定了就是一个文件。
                if let revision, relative.count <= 1 {
                    target = .commitVsWorktree(commit: revision)
                } else {
                    valid = false
                }
            case .diff:
                // 选中恰好两个文件时按 TortoiseGit 的语义直接互相比（A ↔ B），
                // 而不是各自与 HEAD 比；三个以上仍然逐个与 HEAD 比。
                if relative.count == 2, Self.areRegularFiles(relative, under: root) {
                    target = .fileVsFile(first: relative[0], second: relative[1])
                }
            default:
                break
            }

            if valid {
                let session = DiffSession(root: root, repository: repository,
                                          relativePaths: relative,
                                          style: verb == .unified ? .rawPatch : .merge,
                                          target: target)
                content = AnyView(DiffWindowView(session: session))
                size = NSSize(width: 960, height: 620)
                refreshHandlers[key] = { [weak session] in
                    guard let session else { return }
                    Task { @MainActor in await session.refreshIfClean() }
                }
                closeGuard = { [weak session] in session?.requestWindowClose() ?? true }
                terminationGuard = { [weak session] in session?.confirmTermination() ?? true }
            } else {
                content = AnyView(EmptyTargetView(verb: verb))
                size = NSSize(width: 420, height: 220)
            }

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

        case .shelve:
            let session = ShelveSession(root: root, repository: repository)
            content = AnyView(ShelveView(session: session))
            size = NSSize(width: 880, height: 540)

        case .bisect:
            let session = BisectSession(root: root, repository: repository)
            content = AnyView(BisectView(session: session))
            size = NSSize(width: 760, height: 520)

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
            // 从日志 / 版本图的「导出此版本」进来时带上提交号，窗口里就不用手工粘
            if let revision, !revision.isEmpty { session.revision = revision }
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
                                key: key,
                                closeGuard: closeGuard,
                                terminationGuard: terminationGuard)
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
        let window = makeWindow(title: L10n.t("window.settings", "TortoiseGit Mac 设置"),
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
            presentError(L10n.t("git.missing.title", "找不到 git"),
                     L10n.t("git.missing.clone", "无法定位 git 可执行文件，克隆不可用。"))
            return
        }
        let session = CloneSession(workspace: workspace)
        openPlain(key: "clone", title: L10n.t("window.clone", "克隆仓库"),
                  content: AnyView(CloneView(session: session)),
                  size: NSSize(width: 760, height: 480))
    }

    func openInit(directory: URL?) {
        guard let workspace = GitService.workspace else {
            presentError(L10n.t("git.missing.title", "找不到 git"),
                     L10n.t("git.missing.init", "无法定位 git 可执行文件，无法创建仓库。"))
            return
        }
        let session = InitSession(workspace: workspace, suggested: directory)
        openPlain(key: "init", title: L10n.t("window.init", "创建仓库"),
                  content: AnyView(InitRepoView(session: session)),
                  size: NSSize(width: 660, height: 360))
    }

    /// 「在终端中打开」：cd 到仓库根（或选中的文件所在目录）再拉起终端。
    ///
    /// 直接 AppleScript `do script` 让终端立刻执行 cd，而不是只开一个停在目录的新窗口。
    /// iTerm 在运行时优先用它，避免再弹一个原生 Terminal 窗口。
    private func openTerminal(at url: URL) {
        var directory = url
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDir)
        if !isDir.boolValue { directory = directory.deletingLastPathComponent() }

        let escaped = directory.path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "cd \"\(escaped)\" && clear"

        let itermsRunning = NSWorkspace.shared.runningApplications.contains(where: {
            $0.bundleURL?.lastPathComponent == "iTerm.app"
        })
        let sources: [(app: String, source: String)] = itermsRunning
            ? [("iTerm", """
                tell application "iTerm"
                    create window with default profile
                    tell current session of current window to write text "\(script)"
                end tell
                """),
               ("Terminal", """
                tell application "Terminal"
                    activate
                    do script "\(script)"
                end tell
                """)]
            : [("Terminal", """
                tell application "Terminal"
                    activate
                    do script "\(script)"
                end tell
                """)]

        for (name, source) in sources {
            if runAppleScript(source) { return }
            // 第一个失败（没授权自动化之类）就试下一个；都失败再走兜底
            if name == "Terminal" { break }
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", "Terminal", directory.path]
        try? process.run()
    }

    private func runAppleScript(_ source: String) -> Bool {
        guard let script = NSAppleScript(source: source) else { return false }
        var error: NSDictionary?
        script.executeAndReturnError(&error)
        return error == nil
    }

    // MARK: - 窗口

    private func makeWindow(title: String,
                            content: AnyView,
                            size: NSSize,
                            key: String,
                            autosave: Bool = true,
                            closeGuard: (() -> Bool)? = nil,
                            terminationGuard: (() -> Bool)? = nil) -> NSWindow {
        // 语言感知包装：设置里切语言时，已打开的对话框立即换文案
        let hosting = NSHostingView(rootView: LanguageAware { content })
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
            self?.refreshHandlers.removeValue(forKey: key)
        }
        WindowCloser.shared.registerGuards(key: key,
                                           close: closeGuard,
                                           termination: terminationGuard)
        return window
    }

    /// 「与工作区比较」：从日志 / 版本图 / 仓库浏览器发起，必须带上提交哈希。
    func openCompareWithWorktree(root: URL, relativePath: String, commit: String) {
        open(verb: .compareWithWorktree, root: root,
             paths: [root.appendingPathComponent(relativePath)], revision: commit)
    }

    /// 退出 App 前统一询问（⌘Q 走这条路，不经过 windowShouldClose）。
    func confirmTerminationForAllWindows() -> Bool {
        WindowCloser.shared.confirmTermination()
    }

    /// 差异窗口的 key：动词 + 仓库 + 文件集合 + 比较目标。
    ///
    /// 文件集合用 FNV-1a 压成一个短串——窗口 key 同时充当 frameAutosaveName，
    /// 直接塞完整路径会让名字超长（还有斜杠、冒号），恢复尺寸的行为会变得不可预期。
    private func windowKey(verb: TGVerb, root: URL, relative: [String], revision: String?) -> String {
        switch verb {
        case .diff, .diffPrevious, .unified, .compareWithWorktree, .export:
            // 导出窗口也按版本区分：否则点了第二个提交的「导出此版本」只会前置旧窗口，
            // 里面的版本号还停在第一次
            let seed = relative.sorted().joined(separator: "|") + "#" + (revision ?? "")
            return "\(verb.rawValue)#\(root.path)#\(Self.stableHash(seed))"
        default:
            return "\(verb.rawValue)#\(root.path)"
        }
    }

    /// FNV-1a 64 位；不用 `hashValue`，它每次启动都不一样，frameAutosave 会失效。
    /// 两个相对路径是否都指向存在的普通文件（目录不参与文件互比）
    private static func areRegularFiles(_ relative: [String], under root: URL) -> Bool {
        relative.allSatisfy { path in
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(
                atPath: root.appendingPathComponent(path).path,
                isDirectory: &isDirectory)
            return exists && !isDirectory.boolValue
        }
    }

    static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    private func windowTitle(verb: TGVerb, root: URL) -> String {
        "\(FeatureNaming.display(verb)) — \(root.lastPathComponent)"
    }

    private func presentError(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n.t("common.okay", "好"))
        alert.runModal()
    }
}

/// 窗口关闭时把自己从路由表里摘掉，避免字典持有已关闭窗口。
///
/// 同时承担"关闭前询问"：差异窗口有未保存修改时，`windowShouldClose` 会返回 false
/// 把这次关闭拦下来（保存成功后再 `performClose`）。
@MainActor
final class WindowCloser: NSObject, NSWindowDelegate {
    static let shared = WindowCloser()
    private var handlers: [String: () -> Void] = [:]
    private var closeGuards: [String: () -> Bool] = [:]
    private var terminationGuards: [String: () -> Bool] = [:]

    func register(key: String, handler: @escaping () -> Void) {
        handlers[key] = handler
    }

    func registerGuards(key: String,
                        close: (() -> Bool)?,
                        termination: (() -> Bool)?) {
        closeGuards[key] = close
        terminationGuards[key] = termination
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let identifier = sender.identifier?.rawValue,
              let guardClosure = closeGuards[identifier] else { return true }
        return guardClosure()
    }

    /// 退出 App 前的统一询问：任一个窗口不同意就中止退出。
    func confirmTermination() -> Bool {
        for guardClosure in terminationGuards.values {
            if !guardClosure() { return false }
        }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let identifier = window.identifier?.rawValue,
              let handler = handlers[identifier] else { return }
        handler()
        handlers.removeValue(forKey: identifier)
        closeGuards.removeValue(forKey: identifier)
        terminationGuards.removeValue(forKey: identifier)
    }
}
