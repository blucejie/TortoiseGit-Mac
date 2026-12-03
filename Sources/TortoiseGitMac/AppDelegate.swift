import AppKit
import TGitCore

final class AppDelegate: NSObject, NSApplicationDelegate {

    func applicationWillFinishLaunching(_ notification: Notification) {
        MainWindowPolicy.shared.install()

        // 从 Finder 右键打开时，LaunchServices 会把 tortoisegit:// 当作"启动事件"送来。
        // 认出它，才能区分「用户双击了 App」和「用户只想看某个对话框」。
        if let event = NSAppleEventManager.shared().currentAppleEvent,
           event.eventClass == AEEventClass(kInternetEventClass),
           event.eventID == AEEventID(kAEGetURL) {
            MainWindowPolicy.shared.noteLaunchedByURL()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 保证从 Finder 唤起时窗口能上前台
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        // 外观偏好必须在窗口出现前落到 NSApp 上，否则第一帧会闪一下系统主题
        AppPreferences.applyAppearance()
    }

    /// Finder 扩展通过 `tortoisegit://` 唤起主 App 的唯一入口。
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            AppModel.shared.handle(url: url)
        }
        // 这里以前会遍历所有窗口 makeKeyAndOrderFront —— 那是「右键打开日志却
        // 额外弹出一个控制面板」的直接原因之一：控制面板也被一起拎到前台。
        // 现在只激活进程，具体哪个窗口上前由 DialogRouter / MainWindowPolicy 决定。
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // 已经有可见窗口（通常就是刚打开的对话框）：只把它们带到前面。
        // 不能顺手把藏起来的控制面板放出来——用户点 Dock 只是想回到那个对话框。
        if flag { return true }

        // 一个窗口都没有：点 Dock 说明用户要看主界面。
        if MainWindowPolicy.shared.reopenDashboardIfHidden() {
            return false
        }
        MainWindowPolicy.shared.userWantsDashboard()
        return true
    }

    /// 关闭最后一个窗口时不退出——它要常驻算状态、写角标索引。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// 退出前询问：差异窗口里可能有还没保存的工作树修改。
    ///
    /// 只靠 `windowShouldClose` 拦不住 ⌘Q——退出流程不会走窗口关闭代理。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        DialogRouter.shared.confirmTerminationForAllWindows() ? .terminateNow : .terminateCancel
    }
}
