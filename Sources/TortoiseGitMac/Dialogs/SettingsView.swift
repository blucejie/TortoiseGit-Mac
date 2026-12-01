import AppKit
import FinderSync
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class SettingsSession: ObservableObject {
    let channel = SharedChannel.resolve()
    private let repository: GitRepository?

    @Published var userName = ""
    @Published var userEmail = ""
    @Published var configScopeIsGlobal = true
    @Published var repos: [RepoRef] = []
    @Published private(set) var extensionEnabled = false
    @Published private(set) var heartbeat: ExtensionHeartbeat?
    @Published private(set) var gitPath = "未找到"
    @Published private(set) var gitVersion = "—"
    @Published private(set) var savedMessage: String?

    init(repository: GitRepository?) {
        self.repository = repository
    }

    /// 全部异步读取。
    ///
    /// 之前这里用信号量同步等待，结果在主线程上等 actor 返回，配置读不到值。
    /// 阻塞主线程本身就是错的，改成 async 后窗口先出现、数据随后填上。
    func load() async {
        repos = channel.readRegistry().repos
        extensionEnabled = FIFinderSyncController.isExtensionEnabled
        heartbeat = ExtensionHeartbeatFile.read(in: channel)

        if let executor = GitService.executor {
            let path = await executor.binaryPath
            let result = try? await executor.run(["--version"])
            let version = result?.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) ?? "未知"
            gitPath = path
            gitVersion = "\(version)  ·  \(path)"
        } else {
            gitPath = "未找到"
            gitVersion = "未找到 git，仓库操作不可用"
        }

        guard let repository else { return }
        let config = (try? await repository.configList()) ?? [:]
        // 用户已经在编辑时不要覆盖输入
        if userName.isEmpty { userName = config["user.name"] ?? "" }
        if userEmail.isEmpty { userEmail = config["user.email"] ?? "" }
    }

    func saveIdentity() async {
        guard let repository else {
            savedMessage = "当前窗口没有绑定仓库，无法写入配置"
            return
        }
        do {
            _ = try await repository.setConfig(key: "user.name", value: userName,
                                               global: configScopeIsGlobal)
            _ = try await repository.setConfig(key: "user.email", value: userEmail,
                                               global: configScopeIsGlobal)
            savedMessage = "已保存到\(configScopeIsGlobal ? "全局" : "本仓库")配置"
        } catch {
            savedMessage = "保存失败：\(error)"
        }
    }

    func addRepository() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "加入"
        panel.message = "选择要显示 Git 角标的仓库目录"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var registry = channel.readRegistry()
        let standardized = url.resolvingSymlinksInPath().standardizedFileURL
        guard !registry.repos.contains(where: { $0.root == standardized.path }) else { return }
        registry.repos.append(RepoRef(root: standardized.path,
                                      badge: true,
                                      isFileProvider: FileProviderDetector.isFileProviderPath(standardized.path)))
        try? channel.writeRegistry(registry)
        repos = registry.repos
        notifyExtension()
    }

    func remove(_ repo: RepoRef) {
        var registry = channel.readRegistry()
        registry.repos.removeAll { $0.root == repo.root }
        try? channel.writeRegistry(registry)
        repos = registry.repos
        notifyExtension()
    }

    private func notifyExtension() {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("com.suchen.tortoisegit.registryChanged"),
            object: nil, userInfo: nil, deliverImmediately: true)
    }

    func openExtensionManagement() {
        FIFinderSyncController.showExtensionManagementInterface()
    }
}

struct SettingsView: View {
    @ObservedObject var session: SettingsSession
    @Environment(\.dismiss) private var dismiss
    @State private var tab = Tab.identity

    enum Tab: String, CaseIterable, Identifiable {
        case identity = "身份"
        case repos = "仓库"
        case extensionState = "Finder 扩展"
        case about = "关于"
        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .identity: return "person.crop.circle"
            case .repos: return "folder"
            case .extensionState: return "puzzlepiece.extension"
            case .about: return "info.circle"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sidebar
                Divider()
                content
            }
            Divider()
            HStack {
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.bar)
        }
        .frame(minWidth: 720, minHeight: 460)
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await session.load() }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Tab.allCases) { item in
                Button {
                    tab = item
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 11))
                            .frame(width: 14)
                        Text(item.rawValue)
                            .font(.system(size: 11.5))
                        Spacer()
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 5)
                        .fill(tab == item ? Color.accentColor.opacity(0.16) : Color.clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(8)
        .frame(width: 140)
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .identity: identityPane
        case .repos: reposPane
        case .extensionState: extensionPane
        case .about: aboutPane
        }
    }

    private var identityPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("提交时使用的身份")
                    .font(.system(size: 13, weight: .semibold))
                Text("对应 git 配置 user.name 与 user.email。留空会回退到 git 自身的推断结果。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 8) {
                    labeledField("姓名", text: $session.userName, placeholder: "例如：张三")
                    labeledField("邮箱", text: $session.userEmail, placeholder: "you@example.com")
                }

                Picker("写入范围", selection: $session.configScopeIsGlobal) {
                    Text("全局（所有仓库）").tag(true)
                    Text("仅本仓库").tag(false)
                }
                .pickerStyle(.radioGroup)

                HStack(spacing: 10) {
                    Button("保存") {
                        Task { await session.saveIdentity() }
                    }
                    .buttonStyle(.borderedProminent)
                    if let message = session.savedMessage {
                        Text(message)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Text("git 可执行文件")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(session.gitVersion)
                        .font(.system(size: 10.5, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func labeledField(_ label: String, text: Binding<String>, placeholder: String) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 11.5))
                .frame(width: 52, alignment: .trailing)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 320)
        }
    }

    private var reposPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("显示角标的仓库")
                        .font(.system(size: 13, weight: .semibold))
                    Text("只有列表里的目录才会在 Finder 中显示 Git 状态角标")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    session.addRepository()
                } label: {
                    Label("添加目录", systemImage: "plus")
                }
            }
            .padding(16)

            Divider()

            if session.repos.isEmpty {
                EmptyStateView(text: "还没有添加仓库",
                               systemImage: "folder.badge.plus",
                               detail: "添加后 Finder 里这些目录的文件会显示修改/新增/冲突角标")
            } else {
                List {
                    ForEach(session.repos) { repo in
                        HStack(spacing: 8) {
                            Image(systemName: repo.isFileProvider ? "exclamationmark.icloud" : "folder.fill")
                                .foregroundStyle(repo.isFileProvider
                                                 ? Color(red: 0.80, green: 0.48, blue: 0.10) : .secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text((repo.root as NSString).lastPathComponent)
                                    .font(.system(size: 11.5))
                                Text(repo.root)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }
                            Spacer()
                            if repo.isFileProvider {
                                Text("iCloud 等位置不支持角标")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(Color(red: 0.80, green: 0.48, blue: 0.10))
                            }
                            Button {
                                session.remove(repo)
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private var extensionPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Finder 扩展")
                    .font(.system(size: 13, weight: .semibold))

                row("状态", session.extensionEnabled ? "已启用" : "未启用",
                    color: session.extensionEnabled
                        ? Color(red: 0.11, green: 0.55, blue: 0.24)
                        : Color(red: 0.72, green: 0.16, blue: 0.19))

                if let beat = session.heartbeat {
                    row("最近心跳", "\(Int(beat.age())) 秒前", color: .secondary)
                    row("角标种类", "\(beat.badgeCount) 种", color: .secondary)
                    row("共享通道", beat.tier, color: .secondary)
                } else {
                    row("最近心跳", "从未加载过", color: Color(red: 0.72, green: 0.16, blue: 0.19))
                }

                Text("macOS 不允许程序自行启用 Finder 扩展，必须在系统设置里由你手动勾选。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Button("打开扩展管理界面") {
                        session.openExtensionManagement()
                    }
                    Button("重新检测") {
                        Task { await session.load() }
                    }
                }
                .controlSize(.small)

                Divider()

                Text("已知限制")
                    .font(.system(size: 11, weight: .semibold))
                VStack(alignment: .leading, spacing: 5) {
                    limitation("iCloud 云盘、Dropbox、OneDrive 等 File Provider 目录无法显示角标（系统级互斥）")
                    limitation("已从磁盘删除的文件在 Finder 中不再有图标，因此看不到「已删除」角标——父目录会显示聚合状态")
                    limitation("一个文件同时只能显示一个角标，复合状态会被优先级最高的那个覆盖")
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func limitation(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("•").foregroundStyle(.tertiary)
            Text(text)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ label: String, _ value: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 74, alignment: .leading)
            Text(value)
                .font(.system(size: 11))
                .foregroundStyle(color)
            Spacer()
        }
    }

    private var aboutPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("TortoiseGit Mac")
                    .font(.system(size: 16, weight: .semibold))
                Text("把 Windows TortoiseGit 的使用体验带到 macOS：Finder 状态角标 + 右键菜单 + 原生对话框。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()

                row("版本", Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—",
                    color: .secondary)
                row("构建", Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—",
                    color: .secondary)
                row("共享通道", session.channel.tier.rawValue, color: .secondary)
                row("通道位置", session.channel.root.path, color: .secondary)

                Divider()

                Text("与 TortoiseGit 的差异")
                    .font(.system(size: 11, weight: .semibold))
                Text("本产品是独立实现，不复用 TortoiseGit 的 C++/MFC 代码，仅对齐其功能定义、菜单结构与状态语义。所有 git 操作通过系统 git 命令行完成，行为与命令行一致。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
