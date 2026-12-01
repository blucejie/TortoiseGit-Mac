import AppKit
import TGitCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // 保证从 Finder 唤起时窗口能上前台
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Finder 扩展通过 `tortoisegit://` 唤起主 App 的唯一入口。
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            AppModel.shared.handle(url: url)
        }
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows where window.canBecomeMain {
            window.makeKeyAndOrderFront(nil)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            for window in sender.windows { window.makeKeyAndOrderFront(nil) }
        }
        return true
    }

    /// 关闭最后一个窗口时不退出——它要常驻算状态、写角标索引。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
