import AppKit
import FinderSync
import Foundation
import SwiftUI
import TGitCore
import TGitKit

struct LogLine: Identifiable {
    let id = UUID()
    let time = Date()
    let text: String
    let isError: Bool

    var stamp: String {
        Self.formatter.string(from: time)
    }

    /// DateFormatter 创建开销大，全局共用一个（只在主线程读）
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()
}

/// 事件日志。从 AppModel 里拆出来：扫描每完成一次都会写一行日志，
/// 如果日志还挂在 AppModel 上，每写一行都会让所有观察 AppModel 的视图（含工作台）整体重算。
@MainActor
final class LogStore: ObservableObject {
    @Published private(set) var lines: [LogLine] = []

    func append(_ text: String, error: Bool) {
        lines.insert(LogLine(text: text, isError: error), at: 0)
        if lines.count > 200 { lines.removeLast(lines.count - 200) }
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    // 共享通道
    @Published private(set) var channelTier: SharedChannelTier = .none
    @Published private(set) var channelRootPath = ""
    @Published private(set) var channelWritable = false
    @Published private(set) var extensionVisible = false

    // 扩展
    @Published private(set) var extensionEnabled = false

    /// 扩展最近一次写下心跳的内容。nil = 扩展从未被加载过。
    @Published private(set) var heartbeat: ExtensionHeartbeat?

    // 仓库
    @Published private(set) var repos: [RepoRef] = []

    // git
    @Published private(set) var gitSummary = L10n.t("app.git.detecting", "检测中…")

    /// 每个仓库的扫描摘要（文件数 / 目录数 / 耗时 / 索引文件名）
    @Published private(set) var statusSummaries: [String: String] = [:]

    /// 每个仓库最近一次扫描的明细（工作台用它渲染变更列表与分支信息）
    @Published private(set) var repoStatuses: [String: RepoStatus] = [:]

    /// 侧栏 / 菜单栏条目。仓库集合或扫描结果变化时算一次，视图只读不算。
    @Published private(set) var overviews: [RepoOverview] = []

    // 日志（独立对象，只有诊断页观察它）
    let logs = LogStore()

    private var channel = SharedChannel.resolve()
    private var signer: LinkSigner?
    private var gitExecutor: GitExecutor?
    private var coordinator: StatusCoordinator?

    var demoDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("tgit-demo", isDirectory: true)
    }

    private init() {
        bootstrap()
    }

    // MARK: - 启动

    func bootstrap() {
        channel = SharedChannel.resolve()
        channelTier = channel.tier
        channelRootPath = channel.root.path
        channelWritable = SharedChannel.probe(channel.root) == .writable
        extensionVisible = channel.isVisibleToExtension

        signer = LinkSigner.loadOrCreate(in: channel)
        append(L10n.t("app.log.channel", "共享通道：%@ @ %@",
                      [channel.tier.rawValue, channel.root.path]), error: false)
        if !channelWritable {
            append(L10n.t("app.log.channelNotWritable", "⚠️ 共享通道不可写，将降级到 %@",
                      [SharedChannelTier.appSupport.rawValue]), error: true)
        }
        if !extensionVisible {
            append(L10n.t("app.log.extensionInvisible", "⚠️ Finder 扩展读不到这个通道，角标不会工作"), error: true)
        }

        // 与对话框共用同一个 executor：它只保存 git 路径与环境变量，多建一个只会多探测一次
        gitExecutor = GitService.executor
        if let executor = gitExecutor {
            Task { @MainActor in
                let binaryPath = await executor.binaryPath
                let result = try? await executor.run(["--version"])
                let version = result?.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) ?? L10n.t("common.unknown", "未知")
                self.gitSummary = "\(version)  ·  \(binaryPath)"
            }

            // 状态引擎：主 App 侧唯一跑 git status 的地方，算完写 mmap 索引给扩展读
            let coordinator = StatusCoordinator(channel: channel)
            coordinator.configure(executor: executor)
            coordinator.log = { [weak self] text, isError in
                self?.append(text, error: isError)
            }
            coordinator.onChange = { [weak self, weak coordinator] in
                guard let self, let coordinator else { return }
                self.statusSummaries = coordinator.summaries
                self.repoStatuses = coordinator.lastStatus
                self.rebuildOverviews()
            }
            self.coordinator = coordinator
        } else {
            gitSummary = L10n.t("app.git.notFound", "未找到 git")
        }

        repos = channel.readRegistry().repos
        rebuildOverviews()
        coordinator?.apply(repos: repos)
        refreshExtensionState()
        refreshHeartbeat()
    }

    /// 仓库集合或扫描结果变了之后调用一次。
    private func rebuildOverviews() {
        overviews = WorkbenchModel.shared.overviews(repos: repos, statuses: repoStatuses)
    }

    /// 用户主动要打开控制面板（菜单项 / Dock 图标）。会被算作「不是启动副作用」，
    /// 之后从 Finder 右键开对话框也不会再把它藏起来。
    func showDashboard() {
        MainWindowPolicy.shared.userWantsDashboard()
    }

    /// 从菜单栏 / 深层入口打开主窗口，并定位到某个仓库。
    func openWorkbench(repoRoot: String?) {
        if let repoRoot {
            WorkbenchModel.shared.selection = repoRoot
        }
        MainWindowPolicy.shared.userWantsDashboard()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 全部仓库合计的待提交改动数（忽略项不算），菜单栏图标显示它。
    var totalChanges: Int {
        overviews.reduce(0) { $0 + $1.changes }
    }

    var totalConflicts: Int {
        overviews.reduce(0) { $0 + $1.conflicts }
    }

    func refresh() {
        repos = channel.readRegistry().repos
        rebuildOverviews()
        coordinator?.apply(repos: repos)
        coordinator?.rescanAll(force: true)
        refreshExtensionState()
        refreshHeartbeat()
        append(L10n.t("app.log.refreshedAll", "已刷新（%d 个仓库）", [repos.count]), error: false)
    }

    /// 读扩展心跳。这是判断"扩展到底有没有被 Finder 拉起来"的唯一可外部观测信号——
    /// 本机的 pluginkit 枚举被系统禁用，截屏也拿不到，只能靠它。
    func refreshHeartbeat() {
        let beat = ExtensionHeartbeatFile.read(in: channel)
        heartbeat = beat
        if let beat {
            let ageText = String(format: "%.0f", beat.age())
            append(L10n.t("app.log.heartbeat", "扩展心跳：%@ 秒前，pid=%d，tier=%@，仓库=%d，角标=%d",
                          [ageText, beat.pid, beat.tier, beat.repoCount, beat.badgeCount]),
                   error: !beat.isFresh())
        } else {
            append(L10n.t("app.log.noHeartbeat", "没有扩展心跳 —— 扩展进程从未被 Finder 启动过"), error: true)
        }
    }

    func refreshExtensionState() {
        extensionEnabled = FIFinderSyncController.isExtensionEnabled
        append(L10n.t("app.log.extensionState", "Finder 扩展启用状态：%@",
                          [extensionEnabled ? L10n.t("common.enabled", "已启用")
                                            : L10n.t("common.disabled", "未启用")]),
               error: !extensionEnabled)
    }

    // MARK: - 演示环境

    /// 造一个包含 9 种状态示例文件的目录。
    /// Phase 0 的角标是**按文件名硬编码**的，目的是一次性看到 9 种渲染效果，
    /// 与真实 git 状态无关（真实解析在 Phase 1）。
    func prepareDemo() {
        let fm = FileManager.default
        let root = demoDirectory
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)

        // l10n:ignore-start —— 演示仓库的文件名/内容故意用中文，用来演示 CJK 路径
        let files: [(String, String)] = [
            ("01-conflicted.txt", "冲突示例"),
            ("02-deleted.txt", "删除示例"),
            ("03-modified.txt", "修改示例"),
            ("04-added.txt", "新增示例"),
            ("05-unversioned.txt", "未跟踪示例"),
            ("06-ignored.txt", "已忽略示例"),
            ("07-readonly.txt", "只读示例"),
            ("08-submodule.txt", "子模块示例"),
            ("09-normal.txt", "正常示例"),
            ("10-修改示例.txt", "中文名示例"),
        ]
        for (name, content) in files {
            try? content.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        try? fm.createDirectory(at: root.appendingPathComponent("子目录", isDirectory: true), withIntermediateDirectories: true)
        try? "子目录内的修改示例".write(to: root.appendingPathComponent("子目录/03-modified.txt"),
                                   atomically: true, encoding: .utf8)
        // l10n:ignore-end

        // 真实 git 仓库，用于后续把状态接到真实 git
        if !fm.fileExists(atPath: root.appendingPathComponent(".git").path) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["init", "-q", root.path]
            try? process.run()
            process.waitUntilExit()
        }

        append(L10n.t("app.log.demoReady", "演示目录已准备好：%@", [root.path]), error: false)
        registerRepo(root)
    }

    func addRepository() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.t("app.panel.addPrompt", "加入 TortoiseGit")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        registerRepo(url)
    }

    func registerRepo(_ url: URL) {
        let standardized = url.resolvingSymlinksInPath().standardizedFileURL
        var registry = channel.readRegistry()
        if !registry.repos.contains(where: { $0.root == standardized.path }) {
            registry.repos.append(RepoRef(root: standardized.path,
                                          badge: true,
                                          isFileProvider: FileProviderDetector.isFileProviderPath(standardized.path)))
        }
        do {
            try channel.writeRegistry(registry)
            repos = registry.repos
            rebuildOverviews()
            rebuildOverviews()
            coordinator?.apply(repos: registry.repos)
            append(L10n.t("app.log.repoAdded", "已注册仓库：%@", [standardized.path]), error: false)
            if FileProviderDetector.isFileProviderPath(standardized.path) {
                append(L10n.t("app.log.fileProvider", "⚠️ 该目录位于 File Provider 位置（iCloud/Dropbox/OneDrive），macOS 无法显示角标"), error: true)
            }
            notifyExtensionConfigChanged()
        } catch {
            append(L10n.t("app.log.registryWriteFailed", "写注册表失败：%@", [String(describing: error)]), error: true)
        }
    }

    /// Finder 菜单「从 TortoiseGit 移除」：按目录路径移除，找不到时给出提示。
    /// 与 `removeRepo(_:)` 的区别只是入参形态——菜单进来的是 URL，不是 RepoRef。
    func removeRepo(at url: URL) {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard let repo = repos.first(where: { $0.root == path }) else {
            append(L10n.t("app.log.notRegistered", "这个目录没有注册过，无需移除：%@", [path]), error: true)
            return
        }
        removeRepo(repo)
    }

    /// Finder 菜单「刷新状态」：强制重扫某个仓库，立刻更新角标与摘要。
    /// 适用于扩展的状态缓存落后（比如刚在终端里改完东西）。
    func refreshRepo(at url: URL) {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard coordinator != nil else {
            append(L10n.t("app.log.engineNotReady", "状态引擎还没就绪，无法刷新：%@", [path]), error: true)
            return
        }
        coordinator?.rescan(path: path, force: true)
        append(L10n.t("app.log.repoRefreshed", "已刷新仓库状态：%@", [path]), error: false)
    }

    func removeRepo(_ repo: RepoRef) {
        var registry = channel.readRegistry()
        registry.repos.removeAll { $0.root == repo.root }
        do {
            try channel.writeRegistry(registry)
        } catch {
            // 写不进去就不能假装已经移除：注册表还是旧的，角标也会继续显示
            append(L10n.t("app.log.registryWriteKeep", "写注册表失败，仓库未移除：%@", [String(describing: error)]), error: true)
            return
        }
        repos = registry.repos
        rebuildOverviews()
        coordinator?.apply(repos: registry.repos)
        append(L10n.t("app.log.repoRemoved", "已移除仓库：%@", [repo.root]), error: false)
        notifyExtensionConfigChanged()
    }

    private func notifyExtensionConfigChanged() {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("com.suchen.tortoisegit.registryChanged"),
            object: nil, userInfo: nil, deliverImmediately: true)
    }

    // MARK: - 扩展管理

    func openExtensionManagement() {
        FIFinderSyncController.showExtensionManagementInterface()
    }

    func openExtensionSystemSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.FinderSync",
            "x-apple.systempreferences:com.apple.LoginItems-Settings.extension",
        ]
        for string in urls {
            if let url = URL(string: string), NSWorkspace.shared.open(url) { return }
        }
    }

    // MARK: - URL 处理

    func handle(url: URL) {
        guard let link = TGLink.parse(url) else {
            append(L10n.t("app.log.urlParseFailed", "无法解析的 URL：%@", [url.absoluteString]), error: true)
            DispatchJournal.append("失败：URL 解析不了 \(url.absoluteString)", in: channel, source: "APP")
            notifyFailure(L10n.t("url.error.title", "TortoiseGit 无法执行这个操作"),
                          L10n.t("url.error.parse", "右键菜单传来的链接无法解析"))
            return
        }

        // l10n:ignore-start —— 调度日志是调试输出，不进界面
        DispatchJournal.append("收到 verb=\(link.verb.rawValue) 签名=\(link.signature == nil ? "无" : "有") "
                               + "root=\(link.root?.path ?? "-") 路径数=\(link.paths.count) ts=\(link.timestamp)",
                               in: channel, source: "APP")
        // l10n:ignore-end

        var message = L10n.t("app.log.dispatch", "收到 %@", [link.verb.rawValue])
        if let root = link.root { message += "  root=\(root.path)" }
        if !link.paths.isEmpty { message += "  paths=\(link.paths.map(\.lastPathComponent).joined(separator: ", "))" }

        // 破坏性动词必须验签
        if !link.verb.isReadOnly {
            if let signer, let signature = link.signature {
                let ok = signer.verify(payload: link.canonicalPayload(), signature: signature, timestamp: link.timestamp)
                let verdict = ok ? L10n.t("common.valid", "有效") : L10n.t("common.invalid", "无效")
                append(message + L10n.t("app.log.signature", "  签名=%@", [verdict]), error: !ok)
                // l10n:ignore-start —— 同上
                DispatchJournal.append("验签 verb=\(link.verb.rawValue) 结果=\(ok ? "有效" : "无效")",
                                       in: channel, source: "APP")
                // l10n:ignore-end
                guard ok else {
                    notifyFailure(L10n.t("url.error.title", "TortoiseGit 无法执行这个操作"),
                                  L10n.t("url.error.signature", "「%@」的请求签名无效，已拒绝执行", [FeatureNaming.display(link.verb)]))
                    return
                }
            } else {
                append(message + L10n.t("app.log.unsigned", "  ⚠️ 无签名（原型期放行）"), error: true)
                DispatchJournal.append("验签 verb=\(link.verb.rawValue) 结果=无签名放行", in: channel, source: "APP")
            }
        } else {
            append(message, error: false)
        }

        switch link.verb {
        case .addRepo:
            if let root = link.root { registerRepo(root) }
        case .removeRepo:
            if let root = link.root {
                var registry = channel.readRegistry()
                registry.repos.removeAll { $0.root == root.path }
                do {
                    try channel.writeRegistry(registry)
                } catch {
                    notifyFailure(L10n.t("url.error.title", "TortoiseGit 无法执行这个操作"),
                                  L10n.t("url.error.registryWrite", "写注册表失败，仓库未移除：%@", [error.localizedDescription]))
                    return
                }
                repos = registry.repos
                rebuildOverviews()
            rebuildOverviews()
                coordinator?.apply(repos: registry.repos)
                notifyExtensionConfigChanged()
            }
        case .refresh:
            refresh()
        case .settings:
            // 从某个仓库的右键菜单进来就开该仓库的设置（能读能写仓库级配置），
            // 否则开全局设置。
            if let target = link.root ?? link.paths.first {
                openDialog(verb: .settings, root: resolveRepoRoot(for: target))
            } else {
                MainWindowPolicy.shared.noteDialogURL()
                DialogRouter.shared.openGlobalSettings()
            }
        case .terminal:
            if let root = link.root ?? link.paths.first { openTerminal(at: root) }
        case .clone:
            MainWindowPolicy.shared.noteDialogURL()
            DialogRouter.shared.openClone()
        case .initRepo:
            MainWindowPolicy.shared.noteDialogURL()
            DialogRouter.shared.openInit(directory: link.root ?? link.paths.first)
        case .about:
            openDialog(verb: .about, root: link.root ?? demoDirectory)
        case .help:
            openDialog(verb: .help, root: link.root ?? demoDirectory)
        case .compareWithWorktree:
            // 这个动作必须知道"和哪个提交比"，URL 里没有提交信息，只能从界面里发起
            append(L10n.t("app.log.compareNeedsCommit",
                          "「与工作区比较」需要指定提交，请在日志窗口、版本图或仓库浏览器的文件列表里使用。"),
                   error: true)
        default:
            // 其余动词一律落到对应的 TortoiseGit 式对话框
            guard let target = link.root ?? link.paths.first else {
                append(L10n.t("app.log.noRepoPath", "「%@」没有指定仓库路径", [FeatureNaming.display(link.verb)]), error: true)
                DispatchJournal.append("失败：\(link.verb.rawValue) 没有仓库路径", in: channel, source: "APP")
                notifyFailure(L10n.t("url.error.title", "TortoiseGit 无法执行这个操作"),
                              L10n.t("url.error.noRepo", "「%@」没有指定仓库路径", [FeatureNaming.display(link.verb)]))
                return
            }
            let repoRoot = resolveRepoRoot(for: target)
            append(L10n.t("app.log.opening", "打开「%@」：%@", [FeatureNaming.display(link.verb), repoRoot.path]), error: false)
            DispatchJournal.append("打开窗口 \(link.verb.rawValue) → \(repoRoot.path)", in: channel, source: "APP")
            openDialog(verb: link.verb, root: repoRoot, paths: link.paths)
        }
    }

    /// 打开对话框前先告诉窗口策略：这次唤起是「为了看对话框」，
    /// 启动时顺带创建的控制面板不该留在屏幕上。
    private func openDialog(verb: TGVerb, root: URL, paths: [URL] = []) {
        MainWindowPolicy.shared.noteDialogURL()
        DialogRouter.shared.open(verb: verb, root: root, paths: paths)
    }

    /// 右键菜单传来的可能是仓库内的子目录或某个文件，统一归到仓库根。
    private func resolveRepoRoot(for url: URL) -> URL {
        var candidate = url.standardizedFileURL
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
           !isDirectory.boolValue {
            candidate = candidate.deletingLastPathComponent()
        }
        // 向上找 .git，最多 12 层，避免在 / 上死循环
        var cursor = candidate
        for _ in 0..<12 {
            if FileManager.default.fileExists(atPath: cursor.appendingPathComponent(".git").path) {
                return cursor
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }
        return candidate
    }

    private func openTerminal(at url: URL) {
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open([url], withApplicationAt: terminal,
                                configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: - 自检

    func runSelfCheck() {
        append(L10n.t("selfcheck.start", "—— 自检开始 ——"), error: false)
        append(L10n.t("selfcheck.channel", "通道 tier = %@，扩展可见 = %@",
                          [channel.tier.rawValue,
                           extensionVisible ? L10n.t("common.yes", "是") : L10n.t("common.no", "否")]),
               error: !extensionVisible)
        append(L10n.t("selfcheck.writable", "通道可写 = %@",
                          [channelWritable ? L10n.t("common.yes", "是") : L10n.t("common.no", "否")]),
               error: !channelWritable)

        let keyOK = channel.readData(channel.linkKeyFile)?.count == 32
        append(L10n.t("selfcheck.key", "签名密钥 = %@",
                          [keyOK ? L10n.t("selfcheck.keyPresent", "存在")
                                 : L10n.t("selfcheck.keyMissing", "缺失")]),
               error: !keyOK)

        let registry = channel.readRegistry()
        append(L10n.t("selfcheck.repos", "注册仓库 = %d 个", [registry.repos.count]), error: registry.repos.isEmpty)

        append(L10n.t("selfcheck.extension", "Finder 扩展 = %@",
                          [FIFinderSyncController.isExtensionEnabled
                           ? L10n.t("common.enabled", "已启用")
                           : L10n.t("common.disabled", "未启用")]),
               error: !FIFinderSyncController.isExtensionEnabled)

        refreshHeartbeat()

        if let executor = gitExecutor {
            Task { @MainActor in
                do {
                    let result = try await executor.status(in: self.demoDirectory, includeIgnored: false)
                    self.append(L10n.t("selfcheck.gitStatus", "git status 退出码 %d，耗时 %dms，输出 %d 字节",
                                [result.exitCode, Int(result.duration * 1000), result.stdout.count]),
                            error: result.exitCode != 0)
                } catch {
                    self.append(L10n.t("selfcheck.gitFailed", "git status 失败：%@", [String(describing: error)]), error: true)
                }
            }
        }
        append(L10n.t("selfcheck.end", "—— 自检结束 ——"), error: false)
    }

    func append(_ text: String, error: Bool) {
        logs.append(text, error: error)
    }

    /// 右键动作失败时让用户看见：这类失败没有窗口可承载，只写日志等于「点了没反应」。
    private func notifyFailure(_ title: String, _ body: String) {
        append(body, error: true)
        LongTaskNotifier.shared.failure(title: title, body: body)
    }
}
