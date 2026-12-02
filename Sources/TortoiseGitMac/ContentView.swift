import SwiftUI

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

struct ContentView: View {
    @ObservedObject var model = AppModel.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                channelSection
                extensionSection
                repoSection
                gitSection
                logSection
            }
            .padding(20)
        }
        .frame(minWidth: 760, minHeight: 640)
        .background(Color(nsColor: .windowBackgroundColor))
        .background(DashboardWindowProbe())
    }

    // MARK: - 头部

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "tortoise.fill")
                .font(.system(size: 30))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("TortoiseGit Mac")
                    .font(.title2.weight(.semibold))
                Text("Phase 0 · 技术原型自检面板")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                model.refresh()
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            Button {
                model.runSelfCheck()
            } label: {
                Label("自检", systemImage: "stethoscope")
            }
            .buttonStyle(.borderedProminent)
        }
    }

    // MARK: - 共享通道

    private var channelSection: some View {
        SectionCard(title: "共享通道（主 App → Finder 扩展）", systemImage: "arrow.left.arrow.right") {
            InfoRow(label: "落点") {
                HStack(spacing: 8) {
                    Text(model.channelTier.rawValue)
                        .font(.callout.monospaced())
                    StatusPill(text: model.channelWritable ? "可写" : "只读/不可写",
                               ok: model.channelWritable)
                    StatusPill(text: model.extensionVisible ? "扩展可见" : "扩展不可见",
                               ok: model.extensionVisible)
                }
            }
            InfoRow(label: "容器路径") {
                Text(model.channelRootPath)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            InfoRow(label: "说明") {
                Text(channelHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var channelHint: String {
        switch model.channelTier {
        case .appGroup:
            return "使用 App Group 容器（Team ID 前缀，无需 provisioning profile）。这是首选通道。"
        case .applicationScripts:
            return "App Group 不可用，已降级到 Application Scripts：非沙盒 App 可写、沙盒扩展只读。"
        case .appSupport:
            return "已降级到私有目录。Finder 扩展读不到这里，角标不会工作——仅保证 App 本身功能完整。"
        case .none:
            return "没有可用通道。"
        }
    }

    // MARK: - Finder 扩展

    private var extensionSection: some View {
        SectionCard(title: "Finder 扩展", systemImage: "folder.badge.gearshape") {
            InfoRow(label: "状态") {
                StatusPill(text: model.extensionEnabled ? "已启用" : "未启用", ok: model.extensionEnabled)
            }
            InfoRow(label: "心跳") {
                if let beat = model.heartbeat {
                    HStack(spacing: 8) {
                        StatusPill(text: beat.isFresh() ? "存活" : "已过期", ok: beat.isFresh())
                        Text("\(String(format: "%.0f", beat.age())) 秒前 · pid \(beat.pid) · 通道 \(beat.tier)")
                            .font(.caption.monospaced())
                        Text("仓库 \(beat.repoCount) · 角标 \(beat.badgeCount) · 密钥 \(beat.hasSigningKey ? "有" : "无") · 自检 \(beat.selfCheckCount) 次")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("从未写入 —— 扩展进程还没被 Finder 启动过")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            InfoRow(label: "操作") {
                HStack(spacing: 8) {
                    Button("打开扩展管理界面") { model.openExtensionManagement() }
                    Button("打开系统设置") { model.openExtensionSystemSettings() }
                    Button("重新检测") { model.refreshExtensionState() }
                    Button("读心跳") { model.refreshHeartbeat() }
                }
                .controlSize(.small)
            }
            InfoRow(label: "提示") {
                Text("「心跳」能写出来，就等于证明沙盒扩展既被 Finder 加载了、也能读写 App Group。右侧两项若显示为 0，说明扩展读不到共享通道。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 仓库

    private var repoSection: some View {
        SectionCard(title: "监控仓库（决定 Finder 里哪些目录有角标）", systemImage: "externaldrive.badge.checkmark") {
            if model.repos.isEmpty {
                Text("还没有注册任何仓库。Finder 只会对已注册仓库显示角标和右键菜单。")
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
                            Button("移除") { model.removeRepo(repo) }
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
                    Label("准备演示目录", systemImage: "wand.and.stars")
                }
                Button {
                    model.addRepository()
                } label: {
                    Label("添加目录…", systemImage: "plus")
                }
                Button {
                    NSWorkspace.shared.open(model.demoDirectory)
                } label: {
                    Label("在 Finder 中打开演示目录", systemImage: "finder")
                }
                .disabled(!FileManager.default.fileExists(atPath: model.demoDirectory.path))
            }
            .controlSize(.small)
        }
    }

    // MARK: - git

    private var gitSection: some View {
        SectionCard(title: "git 运行时", systemImage: "terminal") {
            InfoRow(label: "可执行文件") {
                Text(model.gitSummary)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
        }
    }

    // MARK: - 日志

    private var logSection: some View {
        SectionCard(title: "事件日志", systemImage: "list.bullet.rectangle") {
            if model.log.isEmpty {
                Text("暂无事件")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(model.log) { line in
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
                .frame(maxHeight: 220, alignment: .top)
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
