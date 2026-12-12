import SwiftUI
import TGitCore

struct SectionCard<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: systemImage)
                .font(.headline)
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        )
    }
}

struct InfoRow<Content: View>: View {
    let label: String
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
    }
}

struct StatusPill: View {
    let text: String
    let ok: Bool

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                Capsule().fill((ok ? Color.green : Color.orange).opacity(0.18))
            )
            .foregroundStyle(ok ? Color.green : Color.orange)
    }
}

/// 主窗口：工作台（日常） + 诊断（排障）。
///
/// 工作台是默认页——用户打开 App 想知道的是"哪个仓库有改动、点哪个按钮提交"；
/// 通道 / 心跳 / 日志这些排障信息收进诊断页，需要时再切过去。
struct ContentView: View {
    @ObservedObject var model = AppModel.shared
    @State private var mode: Mode = .workbench
    /// 字号档位变化的计数器。
    ///
    /// `TGType.font` 在视图求值时读静态偏好，改档位不会让已渲染的视图失效。
    /// 这里是唯一持有「整棵主界面」的地方，用 `.id` 换掉整棵子树即可重排，
    /// 比让每个视图各自订阅通知省事得多。
    @State private var typeRevision = 0

    enum Mode: String, CaseIterable, Identifiable {
        case workbench, diagnostics

        var id: String { rawValue }

        var title: String {
            switch self {
            case .workbench: return L10n.t("main.tab.workbench", "工作台")
            case .diagnostics: return L10n.t("main.tab.diagnostics", "诊断")
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            Group {
                switch mode {
                case .workbench:
                    WorkbenchView()
                case .diagnostics:
                    DiagnosticsBoard()
                }
            }
            .id(typeRevision)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 900, minHeight: 600)
        .background(Color(nsColor: .windowBackgroundColor))
        .background(DashboardWindowProbe())
        .onReceive(NotificationCenter.default.publisher(for: .tgTextSizeChanged)) { _ in
            typeRevision += 1
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "tortoise.fill")
                .font(TGType.font(15))
                .foregroundStyle(Color.accentColor)
            Text("TortoiseGit Mac")
                .font(TGType.font(12, weight: .semibold))

            Picker("", selection: $mode) {
                ForEach(Mode.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Spacer()

            if mode == .diagnostics {
                Button {
                    model.runSelfCheck()
                } label: {
                    Label(L10n.t("main.selfCheck", "自检"), systemImage: "stethoscope")
                }
                .controlSize(.small)
            }

            Button {
                model.refresh()
            } label: {
                Label(L10n.t("common.refresh", "刷新"), systemImage: "arrow.clockwise")
            }
            .controlSize(.small)

            Button {
                DialogRouter.shared.openGlobalSettings()
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help(L10n.t("main.settingsTooltip", "设置"))
            .accessibilityLabel(L10n.t("main.settingsTooltip", "设置"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.bar)
    }
}

// MARK: - 诊断面板

/// 通道 / 扩展 / 运行时 / 日志：出问题时才需要看的东西。
struct DiagnosticsBoard: View {
    @ObservedObject var model = AppModel.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                channelSection
                extensionSection
                repoSection
                gitSection
                logSection
            }
            .padding(16)
        }
    }

    // MARK: 共享通道

    private var channelSection: some View {
        SectionCard(title: L10n.t("diag.channel.title", "共享通道（主 App → Finder 扩展）"),
                    systemImage: "arrow.left.arrow.right") {
            InfoRow(label: L10n.t("diag.channel.tier", "落点")) {
                HStack(spacing: 8) {
                    Text(model.channelTier.rawValue)
                        .font(.callout.monospaced())
                    StatusPill(text: model.channelWritable
                               ? L10n.t("diag.channel.writable", "可写")
                               : L10n.t("diag.channel.readonly", "只读/不可写"),
                               ok: model.channelWritable)
                    StatusPill(text: model.extensionVisible
                               ? L10n.t("diag.channel.visible", "扩展可见")
                               : L10n.t("diag.channel.invisible", "扩展不可见"),
                               ok: model.extensionVisible)
                }
            }
            InfoRow(label: L10n.t("diag.channel.path", "容器路径")) {
                Text(model.channelRootPath)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            InfoRow(label: L10n.t("diag.channel.hintLabel", "说明")) {
                Text(channelHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var channelHint: String {
        switch model.channelTier {
        case .appGroup:
            return L10n.t("diag.channel.appGroup",
                          "使用 App Group 容器（Team ID 前缀，无需 provisioning profile）。这是首选通道。")
        case .applicationScripts:
            return L10n.t("diag.channel.applicationScripts",
                          "App Group 不可用，已降级到 Application Scripts：非沙盒 App 可写、沙盒扩展只读。")
        case .appSupport:
            return L10n.t("diag.channel.appSupport",
                          "已降级到私有目录。Finder 扩展读不到这里，角标不会工作——仅保证 App 本身功能完整。")
        case .none:
            return L10n.t("diag.channel.none", "没有可用通道。")
        }
    }

    // MARK: Finder 扩展

    private var extensionSection: some View {
        SectionCard(title: L10n.t("settings.tab.extension", "Finder 扩展"),
                    systemImage: "folder.badge.gearshape") {
            InfoRow(label: L10n.t("common.status", "状态")) {
                StatusPill(text: model.extensionEnabled
                           ? L10n.t("common.enabled", "已启用")
                           : L10n.t("common.disabled", "未启用"),
                           ok: model.extensionEnabled)
            }
            InfoRow(label: L10n.t("diag.ext.heartbeat", "心跳")) {
                if let beat = model.heartbeat {
                    HStack(spacing: 8) {
                        StatusPill(text: beat.isFresh()
                                   ? L10n.t("diag.ext.alive", "存活")
                                   : L10n.t("diag.ext.stale", "已过期"),
                                   ok: beat.isFresh())
                        Text(L10n.t("diag.ext.age", "%.0f 秒前 · pid %d · 通道 %@",
                                    [beat.age(), beat.pid, beat.tier]))
                            .font(.caption.monospaced())
                        Text(L10n.t("diag.ext.counts", "仓库 %d · 角标 %d · 密钥 %@ · 自检 %d 次",
                                    [beat.repoCount, beat.badgeCount,
                                     beat.hasSigningKey ? L10n.t("common.present", "有")
                                                        : L10n.t("common.absent", "无"),
                                     beat.selfCheckCount]))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(L10n.t("diag.ext.never", "从未写入 —— 扩展进程还没被 Finder 启动过"))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            InfoRow(label: L10n.t("common.actions", "操作")) {
                HStack(spacing: 8) {
                    Button(L10n.t("diag.ext.manage", "打开扩展管理界面")) { model.openExtensionManagement() }
                    Button(L10n.t("diag.ext.systemSettings", "打开系统设置")) { model.openExtensionSystemSettings() }
                    Button(L10n.t("diag.ext.redetect", "重新检测")) { model.refreshExtensionState() }
                    Button(L10n.t("diag.ext.readHeartbeat", "读心跳")) { model.refreshHeartbeat() }
                }
                .controlSize(.small)
            }
            InfoRow(label: L10n.t("common.hint", "提示")) {
                Text(L10n.t("diag.ext.hint",
                            "「心跳」能写出来，就等于证明沙盒扩展既被 Finder 加载了、也能读写 App Group。右侧两项若显示为 0，说明扩展读不到共享通道。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: 仓库

    private var repoSection: some View {
        SectionCard(title: L10n.t("diag.repo.title", "监控仓库（决定 Finder 里哪些目录有角标）"),
                    systemImage: "externaldrive.badge.checkmark") {
            if model.repos.isEmpty {
                Text(L10n.t("diag.repo.empty", "还没有注册任何仓库。Finder 只会对已注册仓库显示角标和右键菜单。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(model.repos) { repo in
                        HStack(spacing: 8) {
                            Image(systemName: repo.isFileProvider ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(repo.isFileProvider ? Color.orange : Color.green)
                            Text(repo.root)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            if let summary = model.statusSummaries[repo.root] {
                                Text(summary)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                            Button(L10n.t("common.remove", "移除")) { model.removeRepo(repo) }
                                .buttonStyle(.link)
                                .font(.caption)
                        }
                    }
                }
            }
            HStack(spacing: 8) {
                Button {
                    model.prepareDemo()
                } label: {
                    Label(L10n.t("diag.repo.prepareDemo", "准备演示目录"), systemImage: "wand.and.stars")
                }
                Button {
                    model.addRepository()
                } label: {
                    Label(L10n.t("onboarding.step2.button", "添加目录…"), systemImage: "plus")
                }
                Button {
                    NSWorkspace.shared.open(model.demoDirectory)
                } label: {
                    Label(L10n.t("diag.repo.revealDemo", "在 Finder 中打开演示目录"), systemImage: "finder")
                }
                .disabled(!FileManager.default.fileExists(atPath: model.demoDirectory.path))
            }
            .controlSize(.small)
        }
    }

    // MARK: git

    private var gitSection: some View {
        SectionCard(title: L10n.t("diag.git.title", "git 运行时"), systemImage: "terminal") {
            InfoRow(label: L10n.t("diag.git.executable", "可执行文件")) {
                Text(model.gitSummary)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
        }
    }

    // MARK: 日志

    /// 日志单独成视图：每条日志只重绘这一块，诊断页其余部分不受影响。
    private var logSection: some View {
        LogSection()
    }
}

private struct LogSection: View {
    @ObservedObject var logs = AppModel.shared.logs

    var body: some View {
        SectionCard(title: L10n.t("diag.log.title", "事件日志"), systemImage: "list.bullet.rectangle") {
            if logs.lines.isEmpty {
                Text(L10n.t("diag.log.empty", "暂无事件"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(logs.lines.prefix(60)) { line in
                        HStack(alignment: .top, spacing: 8) {
                            Text(line.stamp)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                            Text(line.text)
                                .font(.caption.monospaced())
                                .foregroundStyle(line.isError ? Color.orange : Color.primary)
                                .textSelection(.enabled)
                            Spacer(minLength: 0)
                        }
                    }
                }
                .frame(maxHeight: 240, alignment: .top)
            }
        }
    }
}

// MARK: - 窗口探针

/// 把承载 ContentView 的 NSWindow 报告给 `MainWindowPolicy`。
///
/// SwiftUI 的 `WindowGroup` 不给窗口起标识，而从 Finder 右键唤起时又要能认出
/// 「这个窗口是启动副作用」，所以插一个零尺寸的探针视图，在挂到窗口上的一瞬间登记。
struct DashboardWindowProbe: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ProbeView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class ProbeView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            MainActor.assumeIsolated {
                MainWindowPolicy.shared.attachDashboard(window)
            }
        }
    }
}
