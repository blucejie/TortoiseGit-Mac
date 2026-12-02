import AppKit
import SwiftUI
import TGitCore

/// 控制面板（主窗口）的显示策略。
///
/// 要解决的问题：Finder 右键菜单通过 `tortoisegit://` 唤起 App，而 SwiftUI 的
/// `WindowGroup` 在**进程启动时无条件创建窗口**——于是每次从右键菜单打开「日志」，
/// 用户都会额外看到一个控制面板窗口（v0.2.0 的实际反馈）。
///
/// macOS 15 有 `.defaultLaunchBehavior(.suppressed)` 可以彻底不建窗口，
/// 本项目的部署目标是 14.0，只能自己收尾：窗口建好后，如果这次启动只是为了
/// 打开某个对话框，就把它 `orderOut` 掉。
///
/// 两个坑（都是实测踩到的）：
/// 1. `WindowGroup` 会按上次退出时的窗口状态**恢复多个**控制面板窗口，
///    只藏「最后 attach 的那一个」会留下其它窗口在屏幕上，必须全部登记。
/// 2. 用 `close()` 关掉后 SwiftUI 会认为场景已销毁，点 Dock 图标不一定能重建；
///    `orderOut` 只是把窗口从屏幕上拿走，随时可以再显示。
@MainActor
final class MainWindowPolicy {

    static let shared = MainWindowPolicy()

    static let dashboardIdentifier = NSUserInterfaceItemIdentifier("tgit.dashboard")

    private static let dashboardTitle = "TortoiseGit Mac"

    /// 进程启动时刻。用来区分「启动时顺带创建的窗口」和「用户后来自己开的窗口」。
    private let launchedAt = Date()

    /// 所有控制面板窗口。用强引用 + 手动清理：这些窗口是 App 的长期对象，
    /// 只要 App 还在运行就不该被释放（`WindowGroup` 自己也不释放它们）。
    private var dashboards: [NSWindow] = []

    /// 这次启动是为了打开某个对话框（Finder 右键 / 外部 URL），控制面板应当一直藏着，
    /// 直到用户自己点 Dock 或菜单「打开主窗口」。
    ///
    /// 早先的实现是「抑制 3 秒」——实测不够：SwiftUI 会在应用激活等时机把窗口重新
    /// orderFront，3 秒一过它就留在屏幕上了。改成状态位而不是计时器。
    private var suppressed = false

    /// 用户明确要过控制面板（点 Dock 图标、菜单「打开主窗口」）。
    /// 一旦为真，本次运行内不再自动隐藏。
    private var userRequested = false

    /// 进程是被 tortoisegit:// 拉起来的（而不是用户双击图标）。
    private var launchedByURL = false

    private init() {}

    // MARK: - 安装

    /// 在 `applicationWillFinishLaunching` 里调用一次。
    func install() {
        let center = NotificationCenter.default
        // SwiftUI 在建好窗口、应用激活等时机都可能把窗口 orderFront，
        // 单次隐藏不可靠，这里在窗口成为 key 时再兜一层。
        center.addObserver(forName: NSWindow.didBecomeKeyNotification,
                           object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let window = note.object as? NSWindow else { return }
                self.hideIfSuppressed(window)
            }
        }
        center.addObserver(forName: NSApplication.didBecomeActiveNotification,
                           object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.hideIfSuppressed(nil)
            }
        }
    }

    // MARK: - 外部事件

    /// 启动事件本身就是一次 URL 打开（LaunchServices 把 GURL 作为启动事件发过来）。
    /// 在 `applicationWillFinishLaunching` 里设置。
    func noteLaunchedByURL() {
        launchedByURL = true
    }

    /// 收到一个「打开对话框」的 URL。
    ///
    /// 只有「进程是被这个 URL 拉起来的」才抑制控制面板：
    /// 应用已经跑了一会儿还来 URL，说明控制面板是用户自己开着的，不该去动它。
    func noteDialogURL() {
        guard !userRequested, !suppressed else { return }
        // 主信号是启动事件（GURL）；拿不到时用「刚启动」兜底。
        let justLaunched = Date().timeIntervalSince(launchedAt) < 1.2
        guard launchedByURL || justLaunched else { return }
        suppressed = true
        trace("抑制控制面板（启动由右键菜单触发）")
        hideIfSuppressed(nil)
    }

    /// 控制面板的窗口建好了（由 ContentView 里的探针调用）。
    func attachDashboard(_ window: NSWindow?) {
        guard let window else { return }
        window.identifier = Self.dashboardIdentifier
        // 不参与窗口状态恢复，否则每次启动都会按历史记录多开一个控制面板
        window.isRestorable = false

        pruneDashboards()

        guard !dashboards.contains(where: { $0 === window }) else {
            hideIfSuppressed(window)
            return
        }

        // 同时存在多个控制面板没有意义，只留第一个。
        if !dashboards.isEmpty {
            window.orderOut(nil)
            DispatchQueue.main.async { window.close() }
            return
        }

        dashboards.append(window)
        hideIfSuppressed(window)
    }

    /// 用户明确要求看控制面板（点 Dock 图标 / 菜单「打开主窗口」）。
    func userWantsDashboard() {
        userRequested = true
        suppressed = false
        guard let window = ensureDashboard() else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// 供 `applicationShouldHandleReopen` 使用：有窗口被藏起来就放回来，否则交给 SwiftUI 重建。
    func reopenDashboardIfHidden() -> Bool {
        pruneDashboards()
        guard let window = dashboards.first(where: { !$0.isVisible }) else { return false }
        userRequested = true
        suppressed = false
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        return true
    }

    // MARK: - 内部

    private var isSuppressed: Bool { suppressed && !userRequested }

    private func pruneDashboards() {
        // `close()` 之后的窗口会从 NSApp.windows 里消失，只保留还活着的
        dashboards.removeAll { window in
            !NSApp.windows.contains(where: { $0 === window })
        }
    }

    /// 拿到一个可用的控制面板窗口；一个都没有（用户按过 ⌘W）就现造一个。
    ///
    /// 为什么要自己造：SwiftUI 的 `WindowGroup` 在窗口被关掉后会销毁场景，
    /// 之后再点 Dock 图标未必会重建，菜单里的「打开主窗口」就会变成空操作。
    private func ensureDashboard() -> NSWindow? {
        pruneDashboards()
        if let existing = dashboards.first { return existing }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        window.title = Self.dashboardTitle
        window.identifier = Self.dashboardIdentifier
        window.minSize = NSSize(width: 760, height: 640)
        window.isReleasedWhenClosed = false
        // 赋值 contentView 时探针视图会立刻回调 attachDashboard，窗口自己就登记好了
        window.contentView = NSHostingView(rootView: ContentView())
        if !dashboards.contains(where: { $0 === window }) {
            dashboards.append(window)
        }
        window.center()
        return window
    }

    private func hideIfSuppressed(_ candidate: NSWindow?) {
        guard isSuppressed else { return }
        pruneDashboards()

        var targets = dashboards.filter(\.isVisible)
        if let candidate, isDashboard(candidate), candidate.isVisible,
           !targets.contains(where: { $0 === candidate }) {
            targets.append(candidate)
        }
        guard !targets.isEmpty else { return }

        for window in targets {
            window.orderOut(nil)
        }
        trace("藏起控制面板（\(targets.count) 个窗口）")

        // 控制面板若是当前 key window，orderOut 之后可能没有任何窗口接收键盘事件，
        // 把已经打开的对话框顶上来，保证用户按快捷键仍然作用在对话框上。
        if let front = NSApp.windows.first(where: {
            $0.isVisible && $0.canBecomeKey && !isDashboard($0) && $0.attachedSheet == nil
        }) {
            front.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func isDashboard(_ window: NSWindow) -> Bool {
        if window.identifier == Self.dashboardIdentifier { return true }
        // 探针还没跑（窗口刚建）时用标题兜底
        return window.title == Self.dashboardTitle
    }

    /// 窗口显示/隐藏的决策写进调度日志（诊断页能看到），出问题时不用再猜。
    private func trace(_ text: String) {
        DispatchJournal.append(text, in: SharedChannel.resolve(), source: "WIN")
    }
}
