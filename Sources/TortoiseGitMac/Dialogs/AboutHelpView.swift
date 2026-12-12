import AppKit
import SwiftUI
import TGitCore
import TGitKit

/// 关于窗口：把「当前环境到底是不是正常」直接摊开。
///
/// 这类工具出问题时，用户最先问的是"我的 git 用对了吗、扩展跑起来了吗"。
/// 与其让人去翻设置，不如在这里一次性给出结论。
struct AboutView: View {
    @ObservedObject var model = AppModel.shared
    @State private var gitVersion = L10n.t("app.git.detecting", "检测中…")

    var body: some View {
        DialogScaffold(icon: "tortoise",
                       title: L10n.t("window.about", "关于 TortoiseGit Mac"),
                       subtitle: L10n.t("about.subtitle", "版本 %@（%@)", [Self.version, Self.build])) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        // 用 App 自己的图标，跟 Dock / Finder 里保持一致
                        Image(nsImage: NSApp.applicationIconImage)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 48, height: 48)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("TortoiseGit Mac")
                                .font(TGType.font(15, weight: .semibold))
                            Text(L10n.t("about.tagline", "把 Windows 上 TortoiseGit 的使用方式搬到 Finder"))
                                .font(TGType.font(10.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }

                    section(L10n.t("about.section.environment", "运行环境")) {
                        row("git", gitVersion)
                        row(L10n.t("about.row.channel", "共享通道"), "\(model.channelTier.rawValue) @ \(model.channelRootPath)")
                        row(L10n.t("about.row.channelWritable", "通道可写"),
                            model.channelWritable ? L10n.t("common.yes", "是") : L10n.t("common.no", "否"))
                        row(L10n.t("settings.tab.extension", "Finder 扩展"),
                            model.extensionEnabled ? L10n.t("common.enabled", "已启用") : L10n.t("common.disabled", "未启用"))
                        if let beat = model.heartbeat {
                            row(L10n.t("about.row.heartbeat", "扩展心跳"),
                                L10n.t("about.heartbeat.detail", "%.0f 秒前 · pid %d · %d 个仓库",
                                       [beat.age(), beat.pid, beat.repoCount]))
                        } else {
                            row(L10n.t("about.row.heartbeat", "扩展心跳"), L10n.t("about.heartbeat.never", "从未收到"))
                        }
                        row(L10n.t("about.row.registeredRepos", "已注册仓库"),
                            L10n.t("about.repos.count", "%d 个", [model.repos.count]))
                    }

                    section(L10n.t("about.section.capabilities", "核心能力")) {
                        row(L10n.t("about.row.badges", "角标"),
                            L10n.t("about.badges.detail", "nine 状态全覆盖（冲突/删除/修改/新增/未跟踪/忽略/只读/子模块/正常）"))
                        row(L10n.t("about.row.contextMenu", "右键菜单"),
                            L10n.t("about.contextMenu.detail", "%d 个动作，全部走签名链接",
                                   [MenuCatalog.allEntries.count]))
                        row(L10n.t("about.row.windows", "窗口"),
                            L10n.t("about.windows.detail", "提交、日志、差异、同步、还原、设置、Blame、版本图、引用日志、仓库浏览器、分支、标签、合并、变基、储藏、子模块、补丁、导出、克隆"))
                    }

                    HStack(spacing: 8) {
                        Button(L10n.t("about.openSettings", "打开设置")) { DialogRouter.shared.openGlobalSettings() }
                        Button(L10n.t("about.checkExtension", "检查扩展")) {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.FinderSync")!)
                        }
                        Spacer()
                    }
                    .controlSize(.small)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } footer: {
            Spacer()
            Button(L10n.t("common.close", "关闭")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 620, minHeight: 540)
        .task {
            if let executor = GitService.executor {
                let path = await executor.binaryPath
                gitVersion = "\(path)"
            } else {
                gitVersion = L10n.t("settings.git.notFound", "未找到")
            }
        }
    }

    static var version: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.1.0"
    }

    static var build: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "dev"
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(TGType.font(9.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            VStack(alignment: .leading, spacing: 4) {
                content()
            }
        }
    }

    private func row(_ key: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(key)
                .font(TGType.font(10.5))
                .foregroundStyle(.secondary)
                .frame(width: 84, alignment: .trailing)
            Text(value)
                .font(TGType.font(10.5, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

/// 帮助：Windows → macOS 的对照，以及几个高频故障的排查顺序。
struct HelpView: View {
    @Environment(\.openURL) private var openURL

    private struct Mapping: Identifiable {
        let id: String
        let windows: String
        let mac: String
        let note: String
    }

    private var mappings: [Mapping] {
        [
            .init(id: "explorer",
                  windows: L10n.t("help.map.explorer.windows", "资源管理器右键 → TortoiseGit"),
                  mac: L10n.t("help.map.explorer.mac", "Finder 右键 → TortoiseGit 子菜单"),
                  note: L10n.t("help.map.explorer.note", "顶层直接放「提交」「同步」两项")),
            .init(id: "overlay",
                  windows: L10n.t("help.map.overlay.windows", "文件状态覆盖图标"),
                  mac: L10n.t("help.map.overlay.mac", "Finder 角标"),
                  note: L10n.t("help.map.overlay.note", "一个文件只能有一个角标；iCloud/Dropbox 目录不显示")),
            .init(id: "commit",
                  windows: L10n.t("help.map.commit.windows", "提交对话框"),
                  mac: L10n.t("help.map.commit.mac", "「提交」窗口"),
                  note: L10n.t("help.map.commit.note", "分组、勾选与自动暂存的语义一致")),
            .init(id: "log",
                  windows: L10n.t("help.map.log.windows", "日志消息 / 修订图"),
                  mac: L10n.t("help.map.log.mac", "「显示日志」/「版本图」"),
                  note: L10n.t("help.map.log.note", "版本图用泳道算法绘制")),
            .init(id: "diff",
                  windows: L10n.t("help.map.diff.windows", "差异 / 与上一版本比较"),
                  mac: L10n.t("help.map.diff.mac", "「差异」/「与上一版本比较」窗口"),
                  note: L10n.t("help.map.diff.note", "「差异」比工作区与上次提交，「与上一版本比较」比该文件上次提交的父版本；都能在右栏直接改工作树文件；单击差异块选中它，再右键或点底部「块」菜单可采用左栏 / 两边都要，还支持折叠未改动段、查找定位、导出补丁")),
            .init(id: "worktree",
                  windows: L10n.t("help.map.worktree.windows", "与工作区比较"),
                  mac: L10n.t("help.map.worktree.mac", "日志 / 版本图 / 仓库浏览器右键文件"),
                  note: L10n.t("help.map.worktree.note", "拿任意提交里的文件与磁盘内容对比，同样支持编辑保存")),
            .init(id: "blame",
                  windows: L10n.t("help.map.blame.windows", "TortoiseGitBlame"),
                  mac: L10n.t("help.map.blame.mac", "「Blame（逐行归属）」"),
                  note: L10n.t("help.map.blame.note", "按作者着色，可过滤")),
            .init(id: "sync",
                  windows: L10n.t("help.map.sync.windows", "同步对话框（拉取/推送）"),
                  mac: L10n.t("help.map.sync.mac", "「Git 同步」"),
                  note: L10n.t("help.map.sync.note", "支持 --ff-only、rebase、force-with-lease")),
            .init(id: "settings",
                  windows: L10n.t("help.map.settings.windows", "设置（全局 / 仓库）"),
                  mac: L10n.t("help.map.settings.mac", "「设置」"),
                  note: L10n.t("help.map.settings.note", "含诊断页，可看扩展心跳")),
            .init(id: "conflict",
                  windows: L10n.t("help.map.conflict.windows", "冲突编辑（TortoiseMerge）"),
                  mac: L10n.t("help.map.conflict.mac", "「解决冲突」窗口 / 差异窗口下半部分"),
                  note: L10n.t("help.map.conflict.note", "「解决冲突」做整份三方对比与逐块采用；差异窗口里对冲突文件会自动展开「合并结果」，边看逐行差异边产出结果，保存即 git add")),
            .init(id: "patch",
                  windows: L10n.t("help.map.patch.windows", "创建/应用补丁"),
                  mac: L10n.t("help.map.patch.mac", "「补丁」窗口"),
                  note: L10n.t("help.map.patch.note", "支持 git apply 与 git am")),
        ]
    }

    var body: some View {
        DialogScaffold(icon: "questionmark.circle",
                       title: L10n.t("window.help", "帮助"),
                       subtitle: L10n.t("help.subtitle", "Windows TortoiseGit 对照与排障")) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.t("help.mapping.title", "菜单对照"))
                            .font(TGType.font(11, weight: .semibold))
                        VStack(spacing: 0) {
                            ForEach(Array(mappings.enumerated()), id: \.element.id) { index, item in
                                HStack(alignment: .top, spacing: 10) {
                                    Text(item.windows)
                                        .font(TGType.font(10.5))
                                        .frame(width: 190, alignment: .leading)
                                    Text("→")
                                        .font(TGType.font(10))
                                        .foregroundStyle(.tertiary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.mac)
                                            .font(TGType.font(10.5, weight: .medium))
                                        Text(item.note)
                                            .font(TGType.font(9.5))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.vertical, 4)
                                .padding(.horizontal, 8)
                                .background(index.isMultiple(of: 2) ? Color.secondary.opacity(0.06) : Color.clear)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.t("help.badges.title", "角标不显示？按这个顺序查"))
                            .font(TGType.font(11, weight: .semibold))
                        ForEach(Array(Self.troubleshooting.enumerated()), id: \.offset) { index, line in
                            HStack(alignment: .top, spacing: 6) {
                                Text("\(index + 1).")
                                    .font(TGType.font(10, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                Text(line)
                                    .font(TGType.font(10.5))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.t("help.shortcuts.title", "快捷键"))
                            .font(TGType.font(11, weight: .semibold))
                        ForEach(Array(Self.shortcuts.enumerated()), id: \.offset) { _, pair in
                            HStack(spacing: 8) {
                                Text(pair.0)
                                    .font(TGType.font(9.5, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                                Text(pair.1).font(TGType.font(10.5))
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        Button(L10n.t("help.openExtensionSettings", "打开扩展设置")) {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.FinderSync") {
                                openURL(url)
                            }
                        }
                        Button(L10n.t("help.runSelfCheck", "运行自检")) { AppModel.shared.runSelfCheck() }
                        Spacer()
                    }
                    .controlSize(.small)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } footer: {
            Spacer()
            Button(L10n.t("common.close", "关闭")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 720, minHeight: 600)
    }

    static var troubleshooting: [String] {
        [
            L10n.t("help.troubleshooting.1", "系统设置 → 通用 → 登录项与扩展 → 访达扩展，确认 TortoiseGit 已勾选。"),
            L10n.t("help.troubleshooting.2", "在「设置 → 诊断」点「写一次心跳」，看日志里扩展是否回写。没有回写说明扩展进程没被启动。"),
            L10n.t("help.troubleshooting.3", "确认仓库已经加入 TortoiseGit（右键菜单里有「从 TortoiseGit 移除」说明已加入）。"),
            L10n.t("help.troubleshooting.4", "看「设置 → 诊断」里的通道 tier：必须是 appGroup，扩展才读得到索引。"),
            L10n.t("help.troubleshooting.5", "iCloud 云盘、Dropbox、OneDrive 这类 File Provider 目录，macOS 不允许第三方角标。"),
            L10n.t("help.troubleshooting.6", "一个文件只能显示一个角标，已经装有其他同步工具时会互相覆盖。"),
        ]
    }

    static var shortcuts: [(String, String)] {
        [
            ("⌘R", L10n.t("help.shortcut.refresh", "在对话框里刷新状态")),
            ("⌘.", L10n.t("help.shortcut.close", "关闭当前窗口")),
            ("⌘↩", L10n.t("help.shortcut.primary", "执行主操作（提交 / 应用 / 合并……）")),
        ]
    }
}