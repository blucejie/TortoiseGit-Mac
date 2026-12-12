import AppKit
import SwiftUI
import TGitCore

@main
struct TortoiseGitMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // 必须在第一个视图求值前把语言装进 L10n：所有界面文案都在 body 里取词。
        AppPreferences.syncLocalization()
    }

    var body: some Scene {
        WindowGroup("TortoiseGit Mac") {
            LanguageAware {
                ContentView()
                    .onOpenURL { url in
                        AppModel.shared.handle(url: url)
                    }
            }
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("TortoiseGit") {
                Button(L10n.t("menu.openMain", "打开主窗口")) { AppModel.shared.showDashboard() }
                    .keyboardShortcut("0", modifiers: .command)
                Button(L10n.t("common.settings", "设置…")) { AppModel.shared.handle(url: settingsURL()) }
                    .keyboardShortcut(",", modifiers: .command)
                Button(L10n.t("menu.extensionManagement", "打开扩展管理界面")) { AppModel.shared.openExtensionManagement() }
                Divider()
                Button(L10n.t("menu.refreshAll", "刷新全部仓库")) { AppModel.shared.refresh() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Button(L10n.t("menu.selfCheck", "自检")) { AppModel.shared.runSelfCheck() }
            }
        }

        // 菜单栏常驻入口：这是一个没有主窗口也常驻的进程，
        // 用户不该为了看一眼"哪个仓库脏了"去点 Dock 图标。
        MenuBarExtra {
            LanguageAware {
                MenuBarPanel()
            }
        } label: {
            LanguageAware {
                MenuBarLabel()
            }
        }
        .menuBarExtraStyle(.window)
    }

    private func settingsURL() -> URL {
        URL(string: "\(SharedChannelScheme.scheme)://settings")!
    }
}

/// 只为了在 App 里拼一个 URL，避免依赖 TGitCore 的内部常量命名。
enum SharedChannelScheme {
    static let scheme = "tortoisegit"
}

// MARK: - 菜单栏

private struct MenuBarLabel: View {
    @ObservedObject var model = AppModel.shared

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: model.totalConflicts > 0
                  ? "exclamationmark.triangle.fill"
                  : "tortoise.fill")
            if model.totalChanges > 0 {
                Text("\(model.totalChanges)")
                    .font(TGType.font(10, weight: .semibold, design: .rounded))
            }
        }
        .help(model.totalChanges > 0
              ? L10n.t("menubar.tooltip.dirty", "%d 处改动待提交", [model.totalChanges])
              : L10n.t("menubar.tooltip.clean", "工作区干净"))
    }
}

private struct MenuBarPanel: View {
    @ObservedObject var model = AppModel.shared

    private var rows: [RepoOverview] { model.overviews }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if rows.isEmpty {
                VStack(spacing: 6) {
                    Text(L10n.t("workbench.empty.title", "还没有仓库"))
                        .font(TGType.font(11.5, weight: .medium))
                    Text(L10n.t("menubar.empty.detail", "添加后这里会显示每个仓库的改动数"))
                        .font(TGType.font(10))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            } else {
                ScrollView {
                    VStack(spacing: 1) {
                        ForEach(rows) { repo in
                            repoRow(repo)
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 260)
            }
            Divider()
            footer
        }
        .frame(width: 300)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "tortoise.fill")
                .font(TGType.font(11))
                .foregroundStyle(Color.accentColor)
            Text("TortoiseGit")
                .font(TGType.font(11.5, weight: .semibold))
            Spacer()
            if model.totalConflicts > 0 {
                Text(L10n.t("menubar.conflicts", "%d 冲突", [model.totalConflicts]))
                    .font(TGType.font(10, weight: .medium))
                    .foregroundStyle(.red)
            }
            Text(model.totalChanges > 0 ? L10n.t("menubar.changes", "%d 处改动", [model.totalChanges]) : L10n.t("menubar.clean", "干净"))
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func repoRow(_ repo: RepoOverview) -> some View {
        Button {
            AppModel.shared.openWorkbench(repoRoot: repo.root)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: repo.isFileProvider ? "exclamationmark.icloud.fill" : "folder.fill")
                    .font(TGType.font(10))
                    .foregroundStyle(repo.isFileProvider ? Color.orange : Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(repo.name)
                        .font(TGType.font(11.5))
                        .lineLimit(1)
                    Text(repo.branch)
                        .font(TGType.font(9, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(repo.changes > 0 ? "\(repo.changes)" : "✓")
                    .font(TGType.font(9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(repo.changes > 0 ? Color.orange : Color.green)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(repo.root)
        .contextMenu {
            Button(L10n.t("workbench.reveal.context", "在 Finder 中显示")) {
                openFolderInFinder(repo.root)
            }
            Button(L10n.t("workbench.copyPath", "拷贝路径")) {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(repo.root, forType: .string)
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 1) {
            menuButton(L10n.t("menubar.open", "打开主窗口"), "macwindow") {
                AppModel.shared.showDashboard()
            }
            menuButton(L10n.t("menubar.refresh", "刷新全部"), "arrow.clockwise") {
                AppModel.shared.refresh()
            }
            menuButton(L10n.t("menubar.settings", "设置…"), "gearshape") {
                AppModel.shared.openWorkbench(repoRoot: nil)
                DialogRouter.shared.openGlobalSettings()
            }
            Divider().padding(.vertical, 3)
            menuButton(L10n.t("menubar.quit", "退出 TortoiseGit"), "power") {
                NSApp.terminate(nil)
            }
        }
        .padding(6)
    }

    private func menuButton(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(TGType.font(10))
                    .frame(width: 12)
                Text(title)
                    .font(TGType.font(11.5))
                Spacer()
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
