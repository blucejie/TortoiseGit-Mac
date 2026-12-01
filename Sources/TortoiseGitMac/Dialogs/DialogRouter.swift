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

        case .revert, .clean:
            let session = RepoSession(root: root, repository: repository)
            content = AnyView(RevertView(session: session))
            size = NSSize(width: 680, height: 480)

        case .settings:
            let session = SettingsSession(repository: repository)
            content = AnyView(SettingsView(session: session))
            size = NSSize(width: 760, height: 500)

        case .diff, .diffPrevious, .unified:
            let session = DiffSession(root: root, repository: repository, relativePaths: relative)
            content = AnyView(DiffWindowView(session: session))
            size = NSSize(width: 820, height: 580)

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

    // MARK: - 窗口

    private func makeWindow(title: String,
                            content: AnyView,
                            size: NSSize,
                            key: String) -> NSWindow {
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
        window.minSize = NSSize(width: min(size.width, 420), height: min(size.height, 300))
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = false
        window.center()
        window.setFrameAutosaveName("tgit.window.\(key)")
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
