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
    @Published private(set) var gitPath = L10n.t("settings.git.notFound", "未找到")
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
            let version = result?.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) ?? L10n.t("settings.git.unknown", "未知")
            gitPath = path
            gitVersion = "\(version)  ·  \(path)"
        } else {
            gitPath = L10n.t("settings.git.notFound", "未找到")
            gitVersion = L10n.t("settings.git.noGit", "未找到 git，仓库操作不可用")
        }

        guard let repository else { return }
        let config = (try? await repository.configList()) ?? [:]
        // 用户已经在编辑时不要覆盖输入
        if userName.isEmpty { userName = config["user.name"] ?? "" }
        if userEmail.isEmpty { userEmail = config["user.email"] ?? "" }
    }

    func saveIdentity() async {
        guard let repository else {
            savedMessage = L10n.t("settings.identity.noRepoBound", "当前窗口没有绑定仓库，无法写入配置")
            return
        }
        do {
            _ = try await repository.setConfig(key: "user.name", value: userName,
                                               global: configScopeIsGlobal)
            _ = try await repository.setConfig(key: "user.email", value: userEmail,
                                               global: configScopeIsGlobal)
            savedMessage = configScopeIsGlobal
                ? L10n.t("settings.identity.savedGlobal", "已保存到全局配置")
                : L10n.t("settings.identity.savedRepo", "已保存到本仓库配置")
        } catch {
            savedMessage = L10n.t("settings.identity.saveFailed", "保存失败：%@", [String(describing: error)])
        }
    }

    func addRepository() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.t("settings.repos.panelPrompt", "加入")
        panel.message = L10n.t("settings.repos.panelMessage", "选择要显示 Git 角标的仓库目录")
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

    /// 单个仓库的角标开关。写注册表而不是 UserDefaults：
    /// 主 App 的扫描器与 Finder 扩展都只认注册表这一份真相。
    func setBadge(_ repo: RepoRef, enabled: Bool) {
        var registry = channel.readRegistry()
        guard let index = registry.repos.firstIndex(where: { $0.root == repo.root }) else { return }
        registry.repos[index].badge = enabled
        do {
            try channel.writeRegistry(registry)
        } catch {
            savedMessage = L10n.t("settings.repos.registryWriteFailed", "写入注册表失败：%@", [error.localizedDescription])
            return
        }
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

    // MARK: - 诊断

    @Published private(set) var journalLines: [String] = []
    @Published var diagnosticsNote: String?

    var journalPath: String { DispatchJournal.url(in: channel).path }

    /// 日志行是否算「失败」：派发日志由 Finder 扩展写入，仍是中文。
    static func journalLineFailed(_ line: String) -> Bool {
        line.contains("失败") || line.contains("抛错")   // l10n:ignore —— 匹配扩展写的中文调度日志
    }

    func refreshJournal() {
        journalLines = DispatchJournal.tail(60, in: channel)
    }

    func clearJournal() {
        DispatchJournal.clear(in: channel)
        refreshJournal()
        diagnosticsNote = L10n.t("settings.diag.cleared", "日志已清空。")
    }

    func revealJournalInFinder() {
        let url = DispatchJournal.url(in: channel)
        guard FileManager.default.fileExists(atPath: url.path) else {
            diagnosticsNote = L10n.t("settings.diag.noJournalFile", "还没有日志文件：说明扩展从未被拉起、也从未有过菜单点击。")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// 菜单自检：写一个标志文件，扩展的轮询（1.5 秒）会看到它并跑一遍真实链路。
    ///
    /// 为什么不直接调扩展：扩展是独立进程，宿主 App 没有它的引用。
    /// 标志文件走的是我们已经验证过的 App Group 通道，比 distributed notification 可靠。
    func requestMenuSelfTest() {
        refreshJournal()
        let flag = channel.badgeCacheDirectory.appendingPathComponent("menu-selftest.flag")
        do {
            try Data().write(to: flag, options: .atomic)
        } catch {
            diagnosticsNote = L10n.t("settings.diag.writeFlagFailed", "写标志文件失败：%@", [error.localizedDescription])
            return
        }
        diagnosticsNote = L10n.t("settings.diag.requested", "已请求自检，最多等 4 秒。若日志里没有新增记录，说明扩展没在运行（去「Finder 扩展」页确认状态）。")
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard let self else { return }
            self.refreshJournal()
            let fresh = self.journalLines.suffix(4).contains { $0.contains("自检") }   // l10n:ignore —— 匹配扩展写的中文调度日志
            if fresh {
                self.diagnosticsNote = L10n.t("settings.diag.done", "自检已完成：链路正常，末尾可在日志里看到派发与打开窗口的记录。")
            } else {
                self.diagnosticsNote = L10n.t("settings.diag.timeout", "4 秒内没有自检记录：扩展可能没在运行，请打开一个已注册仓库的访达窗口后再试。")
            }
        }
    }
}

struct SettingsView: View {
    @ObservedObject var session: SettingsSession
    @Environment(\.dismiss) private var dismiss
    @State private var tab = Tab.general

    enum Tab: String, CaseIterable, Identifiable {
        case identity
        case general
        case repos
        case diff
        case extensionState
        case diagnostics
        case about
        var id: String { rawValue }

        var title: String {
            switch self {
            case .identity: return L10n.t("settings.tab.identity", "身份")
            case .general: return L10n.t("settings.tab.general", "通用")
            case .repos: return L10n.t("settings.tab.repos", "仓库")
            case .diff: return L10n.t("settings.tab.diff", "差异")
            case .extensionState: return L10n.t("settings.tab.extension", "Finder 扩展")
            case .diagnostics: return L10n.t("settings.tab.diagnostics", "诊断")
            case .about: return L10n.t("settings.tab.about", "关于")
            }
        }
        var symbol: String {
            switch self {
            case .identity: return "person.crop.circle"
            case .general: return "slider.horizontal.3"
            case .repos: return "folder"
            case .diff: return "rectangle.split.2x1"
            case .extensionState: return "puzzlepiece.extension"
            case .diagnostics: return "stethoscope"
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
                Button(L10n.t("common.close", "关闭")) { dismiss() }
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
                            .font(TGType.font(11))
                            .frame(width: 14)
                        Text(item.title)
                            .font(TGType.font(11.5))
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
        case .general: generalPane
        case .repos: reposPane
        case .diff: diffPane
        case .extensionState: extensionPane
        case .diagnostics: diagnosticsPane
        case .about: aboutPane
        }
    }

    // MARK: - 通用

    @ObservedObject private var notifier = LongTaskNotifier.shared

    // 偏好直接读写 AppPreferences，不走 @State 镜像：
    // 语言切换会让视图树整棵重建，@State 会被重置成开窗时捕获的初始值，
    // 直连绑定则永远显示当前偏好，重建后不会跳回旧值。
    private var appearanceBinding: Binding<AppPreferences.Appearance> {
        Binding(get: { AppPreferences.appearance }, set: { AppPreferences.appearance = $0 })
    }
    private var languageBinding: Binding<AppPreferences.Language> {
        Binding(get: { AppPreferences.language }, set: { AppPreferences.language = $0 })
    }
    private var textSizeBinding: Binding<TGType.TextSize> {
        Binding(get: { TGType.textSize }, set: { TGType.textSize = $0 })
    }
    private var scanDebounceBinding: Binding<Double> {
        Binding(get: { AppPreferences.scanDebounce }, set: { AppPreferences.scanDebounce = $0 })
    }
    private var logPageSizeBinding: Binding<Int> {
        Binding(get: { AppPreferences.logPageSize }, set: { AppPreferences.logPageSize = $0 })
    }
    private var notifyLongTasksBinding: Binding<Bool> {
        Binding(get: { AppPreferences.notifyLongTasks },
                set: {
                    AppPreferences.notifyLongTasks = $0
                    // 打开开关就顺手把授权问掉，别等任务跑完才弹框（那时人可能已经离开了）
                    if $0 { LongTaskNotifier.shared.prepare() }
                })
    }

    private var generalPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(L10n.t("settings.general.title", "常规"))
                    .font(TGType.font(13, weight: .semibold))

                VStack(alignment: .leading, spacing: 6) {
                    Picker(L10n.t("settings.appearance", "外观"), selection: appearanceBinding) {
                        ForEach(AppPreferences.Appearance.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 300)
                    Text(L10n.t("settings.appearance.hint", "切换后立刻对所有窗口生效（含已打开的差异、日志窗口）。"))
                        .font(TGType.font(10.5))
                        .foregroundStyle(.secondary)
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Picker(L10n.t("settings.language", "界面语言"), selection: languageBinding) {
                        ForEach(AppPreferences.Language.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 300)
                    Text(L10n.t("settings.language.instantHint", "切换后立即生效，已打开的窗口会同步换文案。"))
                        .font(TGType.font(10.5))
                        .foregroundStyle(.secondary)
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Picker(L10n.t("settings.textSize", "文字大小"), selection: textSizeBinding) {
                        ForEach(TGType.TextSize.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 300)
                    Text(L10n.t("settings.textSize.hint", "影响界面文字。主窗口立即生效，已打开的独立对话框在下次打开时套用；差异窗口的代码字号仍在「差异」页单独设置。"))
                        .font(TGType.font(10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text(L10n.t("settings.scanDebounce", "扫描节流"))
                            .font(TGType.font(11.5))
                        Picker("", selection: scanDebounceBinding) {
                            ForEach(AppPreferences.scanDebounceChoices, id: \.self) { value in
                                Text(String(format: L10n.t("settings.seconds", "%.1f 秒"), value)).tag(value)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 120)
                    }
                    Text(L10n.t("settings.scanDebounce.hint", "文件变动后等这么久再跑 git status。仓库很大（十万文件以上）时调到 1 秒左右能明显减少磁盘占用；小仓库保持 0.3 秒最跟手。"))
                        .font(TGType.font(10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text(L10n.t("settings.logPageSize", "日志每页条数"))
                            .font(TGType.font(11.5))
                        Picker("", selection: logPageSizeBinding) {
                            ForEach(AppPreferences.logPageSizeChoices, id: \.self) { value in
                                Text(L10n.t("settings.itemsCount", "%d 条", [value])).tag(value)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 120)
                    }
                    Text(L10n.t("settings.logPageSize.hint", "日志窗口与版本图首次加载的提交数量，滚动到底部会继续加载。"))
                        .font(TGType.font(10.5))
                        .foregroundStyle(.secondary)
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Toggle(L10n.t("settings.notifyLongTasks", "长任务完成时发系统通知"), isOn: notifyLongTasksBinding)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    Text(L10n.t("settings.notifyLongTasks.hint", "克隆、推送、拉取这类超过 3 秒的操作结束时，如果窗口不在最前面，发一条通知。"))
                        .font(TGType.font(10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if AppPreferences.notifyLongTasks, notifier.status == .denied {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(TGType.font(9.5))
                                .foregroundStyle(Palette.modifiedText)
                            Text(L10n.t("settings.notifyDenied", "系统里把这个 App 的通知关掉了，所以一条都不会显示。"))
                                .font(TGType.font(10.5))
                                .foregroundStyle(Palette.modifiedText)
                            Button(L10n.t("settings.openSystemSettings", "打开系统设置")) { LongTaskNotifier.openSystemNotificationSettings() }
                                .buttonStyle(.link)
                                .font(TGType.font(10.5))
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("settings.prefsNote", "这些偏好存在本机 UserDefaults，跟随 TortoiseGit Mac，不影响仓库里的任何文件。"))
                        .font(TGType.font(10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await notifier.refreshStatus() }
    }

    // MARK: - 差异

    private func diffOption(_ keyPath: WritableKeyPath<DiffOptions, Bool>) -> Binding<Bool> {
        Binding(
            get: { DiffPreferences.load()[keyPath: keyPath] },
            set: {
                var options = DiffPreferences.load()
                options[keyPath: keyPath] = $0
                DiffPreferences.save(options)
            }
        )
    }

    private var diffFontSizeBinding: Binding<CGFloat> {
        Binding(get: { DiffPreferences.loadFontSize() },
                set: { DiffPreferences.saveTypography(fontSize: $0, tabWidth: DiffPreferences.loadTabWidth()) })
    }
    private var diffTabWidthBinding: Binding<Int> {
        Binding(get: { DiffPreferences.loadTabWidth() },
                set: { DiffPreferences.saveTypography(fontSize: DiffPreferences.loadFontSize(), tabWidth: $0) })
    }
    private var diffShowsWhitespaceBinding: Binding<Bool> {
        Binding(get: { DiffPreferences.loadShowWhitespace() },
                set: { DiffPreferences.saveShowWhitespace($0) })
    }
    private var diffBackupOriginalBinding: Binding<Bool> {
        Binding(get: { DiffPreferences.loadBackupOriginal() },
                set: { DiffPreferences.saveBackupOriginal($0) })
    }

    private var diffPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(L10n.t("settings.diff.title", "差异视图"))
                    .font(TGType.font(13, weight: .semibold))
                Text(L10n.t("settings.diff.intro", "差异窗口默认使用 TortoiseGitMerge 式双栏对照视图。以下选项对所有差异视图（差异窗口、提交预览、日志、版本图、储藏预览）通用，改动立即生效。"))
                    .font(TGType.font(10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 8) {
                    Toggle(L10n.t("settings.diff.ignoreWhitespace", "忽略空白更改"), isOn: diffOption(\.ignoreWhitespace))
                    Toggle(L10n.t("settings.diff.ignoreCRAtEOL", "忽略行尾更改（CRLF / LF）"), isOn: diffOption(\.ignoreCRAtEOL))
                    Toggle(L10n.t("settings.diff.ignoreCase", "忽略大小写更改"), isOn: diffOption(\.ignoreCase))
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.t("settings.diff.display", "显示"))
                        .font(TGType.font(12, weight: .medium))
                    HStack(spacing: 18) {
                        Picker(L10n.t("settings.diff.fontSize", "字号"), selection: diffFontSizeBinding) {
                            ForEach(DiffTextMetrics.availableFontSizes, id: \.self) { size in
                                Text(String(format: L10n.t("settings.diff.fontSizeFormat", "%.1f pt"), size)).tag(size)
                            }
                        }
                        .frame(width: 150)

                        Picker(L10n.t("settings.diff.tabWidth", "Tab 宽度"), selection: diffTabWidthBinding) {
                            ForEach(DiffTextMetrics.availableTabWidths, id: \.self) { width in
                                Text(L10n.t("settings.diff.tabWidthFormat", "%d 个空格", [width])).tag(width)
                            }
                        }
                        .frame(width: 170)
                    }
                    .pickerStyle(.menu)

                    Toggle(L10n.t("settings.diff.showWhitespace", "显示空白字符（空格画成 · 、制表符画成 →）"), isOn: diffShowsWhitespaceBinding)
                    Toggle(L10n.t("settings.diff.backup", "保存前把原文件备份为 .bak"), isOn: diffBackupOriginalBinding)
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("settings.diff.explainTitle", "说明"))
                        .font(TGType.font(12, weight: .medium))
                    Text(L10n.t("settings.diff.explain", "「忽略空白」与「忽略行尾」交给 git 处理，影响变更行的判定；「忽略大小写」只影响行内高亮的对比，不改变变更行。只有空白差异的行会在行号槽里标一个白色空心圆。开启「显示空白字符」期间，从差异视图复制的文本会带上 · 与 → 标记。"))
                        .font(TGType.font(10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }

    }

    private var identityPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(L10n.t("settings.identity.title", "提交时使用的身份"))
                    .font(TGType.font(13, weight: .semibold))
                Text(L10n.t("settings.identity.intro", "对应 git 配置 user.name 与 user.email。留空会回退到 git 自身的推断结果。"))
                    .font(TGType.font(10.5))
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 8) {
                    labeledField(L10n.t("settings.identity.name", "姓名"), text: $session.userName,
                         placeholder: L10n.t("settings.identity.namePlaceholder", "例如：张三"))
                    labeledField(L10n.t("settings.identity.email", "邮箱"), text: $session.userEmail, placeholder: "you@example.com")
                }

                Picker(L10n.t("settings.identity.scope", "写入范围"), selection: $session.configScopeIsGlobal) {
                    Text(L10n.t("settings.identity.scopeGlobal", "全局（所有仓库）")).tag(true)
                    Text(L10n.t("settings.identity.scopeRepo", "仅本仓库")).tag(false)
                }
                .pickerStyle(.radioGroup)

                HStack(spacing: 10) {
                    Button(L10n.t("common.save", "保存")) {
                        Task { await session.saveIdentity() }
                    }
                    .buttonStyle(.borderedProminent)
                    if let message = session.savedMessage {
                        Text(message)
                            .font(TGType.font(10.5))
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("settings.identity.gitBinary", "git 可执行文件"))
                        .font(TGType.font(10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(session.gitVersion)
                        .font(TGType.font(10.5, design: .monospaced))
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
                .font(TGType.font(11.5))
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
                    Text(L10n.t("settings.repos.title", "显示角标的仓库"))
                        .font(TGType.font(13, weight: .semibold))
                    Text(L10n.t("settings.repos.subtitle", "只有列表里的目录才会在 Finder 中显示 Git 状态角标"))
                        .font(TGType.font(10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    session.addRepository()
                } label: {
                    Label(L10n.t("settings.repos.add", "添加目录"), systemImage: "plus")
                }
            }
            .padding(16)

            Divider()

            if session.repos.isEmpty {
                EmptyStateView(text: L10n.t("settings.repos.empty", "还没有添加仓库"),
                               systemImage: "folder.badge.plus",
                               detail: L10n.t("settings.repos.emptyDetail", "添加后 Finder 里这些目录的文件会显示修改/新增/冲突角标"))
            } else {
                List {
                    ForEach(session.repos) { repo in
                        HStack(spacing: 8) {
                            Image(systemName: repo.isFileProvider ? "exclamationmark.icloud" : "folder.fill")
                                .foregroundStyle(repo.isFileProvider
                                                 ? Palette.modifiedText : .secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text((repo.root as NSString).lastPathComponent)
                                    .font(TGType.font(11.5))
                                Text(repo.root)
                                    .font(TGType.font(9.5, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }
                            Spacer()
                            if repo.isFileProvider {
                                Text(L10n.t("settings.repos.fileProvider", "iCloud 等位置不支持角标"))
                                    .font(TGType.font(9.5))
                                    .foregroundStyle(Palette.modifiedText)
                            }
                            Toggle("", isOn: Binding(
                                get: { repo.badge },
                                set: { session.setBadge(repo, enabled: $0) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .help(repo.badge ? L10n.t("settings.repos.badgeOnHelp", "已在该目录显示角标")
                                  : L10n.t("settings.repos.badgeOffHelp", "关闭后该目录不再显示角标（右键菜单仍在）"))
                            Button {
                                session.remove(repo)
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                        .accessibilityLabel(L10n.t("settings.repos.remove", "移除仓库"))
                        .help(L10n.t("settings.repos.removeHelp", "从监控列表移除（右键菜单与角标都会消失）"))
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
                Text(L10n.t("settings.tab.extension", "Finder 扩展"))
                    .font(TGType.font(13, weight: .semibold))

                row(L10n.t("settings.ext.status", "状态"),
                    session.extensionEnabled ? L10n.t("settings.ext.enabled", "已启用") : L10n.t("settings.ext.disabled", "未启用"),
                    color: session.extensionEnabled
                        ? Palette.addedText
                        : Palette.deletedText)

                if let beat = session.heartbeat {
                    row(L10n.t("settings.ext.heartbeat", "最近心跳"),
                        L10n.t("settings.ext.secondsAgo", "%d 秒前", [Int(beat.age())]), color: .secondary)
                    row(L10n.t("settings.ext.badgeKinds", "角标种类"),
                        L10n.t("settings.ext.badgeKindsFormat", "%d 种", [beat.badgeCount]), color: .secondary)
                    row(L10n.t("settings.ext.channel", "共享通道"), beat.tier, color: .secondary)
                } else {
                    row(L10n.t("settings.ext.heartbeat", "最近心跳"), L10n.t("settings.ext.neverLoaded", "从未加载过"), color: Palette.deletedText)
                }

                Text(L10n.t("settings.ext.manualEnable", "macOS 不允许程序自行启用 Finder 扩展，必须在系统设置里由你手动勾选。"))
                    .font(TGType.font(10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Button(L10n.t("menu.extensionManagement", "打开扩展管理界面")) {
                        session.openExtensionManagement()
                    }
                    Button(L10n.t("settings.ext.redetect", "重新检测")) {
                        Task { await session.load() }
                    }
                }
                .controlSize(.small)

                Divider()

                Text(L10n.t("settings.ext.limitations", "已知限制"))
                    .font(TGType.font(11, weight: .semibold))
                VStack(alignment: .leading, spacing: 5) {
                    limitation(L10n.t("settings.ext.limit1", "iCloud 云盘、Dropbox、OneDrive 等 File Provider 目录无法显示角标（系统级互斥）"))
                    limitation(L10n.t("settings.ext.limit2", "已从磁盘删除的文件在 Finder 中不再有图标，因此看不到「已删除」角标——父目录会显示聚合状态"))
                    limitation(L10n.t("settings.ext.limit3", "一个文件同时只能显示一个角标，复合状态会被优先级最高的那个覆盖"))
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
                .font(TGType.font(10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ label: String, _ value: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(TGType.font(11))
                .foregroundStyle(.secondary)
                .frame(width: 74, alignment: .leading)
            Text(value)
                .font(TGType.font(11))
                .foregroundStyle(color)
            Spacer()
        }
    }

    private var diagnosticsPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            diagnosticsTitle
            diagnosticsButtons
            diagnosticsNote
            Divider()
            diagnosticsJournalHeader
            diagnosticsJournal
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { session.refreshJournal() }
    }

    @ViewBuilder
    private var diagnosticsTitle: some View {
            Text(L10n.t("settings.diag.title", "右键菜单链路诊断"))
                .font(TGType.font(13, weight: .semibold))
            Text(L10n.t("settings.diag.intro", "右键菜单的点击发生在扩展进程里，窗口却开在主 App 里，中间隔着两道系统边界。任何一道断了，你看到的现象都一样：点了没反应。这里的日志把两端的每一步都记了下来。"))
                .font(TGType.font(10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

    }

    private var diagnosticsButtons: some View {
            HStack(spacing: 8) {
                Button(L10n.t("settings.diag.selfTest", "运行菜单自检")) { session.requestMenuSelfTest() }
                Button(L10n.t("common.refresh", "刷新")) { session.refreshJournal() }
                Button(L10n.t("settings.diag.clear", "清空")) { session.clearJournal() }
                Button(L10n.t("settings.diag.reveal", "在访达中显示")) { session.revealJournalInFinder() }
            }
            .controlSize(.small)
    }

    @ViewBuilder
    private var diagnosticsNote: some View {
            if let note = session.diagnosticsNote {
                Text(note)
                    .font(TGType.font(10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

    }

    private var diagnosticsJournalHeader: some View {
            HStack(spacing: 6) {
                Text(L10n.t("settings.diag.journal", "派发日志"))
                    .font(TGType.font(11, weight: .semibold))
                Text(session.journalPath)
                    .font(TGType.font(9.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer()
                Text(L10n.t("settings.itemsCount", "%d 条", [session.journalLines.count]))
                    .font(TGType.font(10))
                    .foregroundStyle(.tertiary)
            }

    }

    private var diagnosticsJournal: some View {
        ScrollView {
            diagnosticsJournalList
                .padding(6)
        }
        .frame(minHeight: 170)
        .background(RoundedRectangle(cornerRadius: 6)
            .fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 6)
            .stroke(Color(nsColor: .separatorColor), lineWidth: 1))
    }

    private var diagnosticsJournalList: some View {
        LazyVStack(alignment: .leading, spacing: 1) {
            ForEach(Array(session.journalLines.enumerated()), id: \.offset) { _, line in
                journalRow(line)
            }
            if session.journalLines.isEmpty {
                Text(L10n.t("settings.diag.noRecords", "（还没有记录）"))
                    .font(TGType.font(10))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func journalRow(_ line: String) -> some View {
        Text(line)
            .font(TGType.font(9.5, design: .monospaced))
            .foregroundStyle(SettingsSession.journalLineFailed(line) ? Palette.deletedText : Color.primary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var aboutPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("TortoiseGit Mac")
                    .font(TGType.font(16, weight: .semibold))
                Text(L10n.t("settings.about.tagline", "把 Windows TortoiseGit 的使用体验带到 macOS：Finder 状态角标 + 右键菜单 + 原生对话框。"))
                    .font(TGType.font(11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()

                row(L10n.t("settings.about.version", "版本"), Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—",
                    color: .secondary)
                row(L10n.t("settings.about.build", "构建"), Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—",
                    color: .secondary)
                row(L10n.t("settings.ext.channel", "共享通道"), session.channel.tier.rawValue, color: .secondary)
                row(L10n.t("settings.about.channelPath", "通道位置"), session.channel.root.path, color: .secondary)

                Divider()

                Text(L10n.t("settings.about.differences", "与 TortoiseGit 的差异"))
                    .font(TGType.font(11, weight: .semibold))
                Text(L10n.t("settings.about.differencesDetail", "本产品是独立实现，不复用 TortoiseGit 的 C++/MFC 代码，仅对齐其功能定义、菜单结构与状态语义。所有 git 操作通过系统 git 命令行完成，行为与命令行一致。"))
                    .font(TGType.font(10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
