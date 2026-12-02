import AppKit
import SwiftUI

@main
struct TortoiseGitMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("TortoiseGit Mac") {
            ContentView()
                .onOpenURL { url in
                    AppModel.shared.handle(url: url)
                }
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("TortoiseGit") {
                Button("打开主窗口") { AppModel.shared.showDashboard() }
                    .keyboardShortcut("0", modifiers: .command)
                Button("设置…") { AppModel.shared.handle(url: settingsURL()) }
                    .keyboardShortcut(",", modifiers: .command)
                Button("打开扩展管理界面") { AppModel.shared.openExtensionManagement() }
                Divider()
                Button("自检") { AppModel.shared.runSelfCheck() }
            }
        }
    }

    private func settingsURL() -> URL {
        URL(string: "\(SharedChannelScheme.scheme)://settings")!
    }
}

/// 只为了在 App 里拼一个 URL，避免依赖 TGitCore 的内部常量命名。
enum SharedChannelScheme {
    static let scheme = "tortoisegit"
}
