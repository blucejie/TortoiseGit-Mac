import AppKit
import SwiftUI
import TGitCore
import TGitKit

/// 工作台的变更分组。顺序即列表顺序：冲突永远在最上面。
enum ChangeGroup: String, CaseIterable, Identifiable {
    case conflicted
    case modified
    case added
    case deleted
    case unversioned
    case ignored

    var id: String { rawValue }

    var title: String {
        switch self {
        case .conflicted: return L10n.t("workbench.group.conflicted", "冲突")
        case .modified: return L10n.t("workbench.group.modified", "已修改")
        case .added: return L10n.t("workbench.group.added", "新增")
        case .deleted: return L10n.t("workbench.group.deleted", "已删除")
        case .unversioned: return L10n.t("workbench.group.unversioned", "未跟踪")
        case .ignored: return L10n.t("workbench.group.ignored", "已忽略")
        }
    }

    static func group(for state: OverlayState) -> ChangeGroup {
        switch state {
        case .conflicted: return .conflicted
        case .added: return .added
        case .deleted: return .deleted
        case .unversioned: return .unversioned
        case .ignored: return .ignored
        case .modified, .external, .readOnly, .normal: return .modified
        }
    }
}

/// 一个仓库在列表里的一行数据。侧栏、菜单栏、工作台头部都用它，避免三处各算一遍。
/// 计数在构造时算好：列表每重绘一次都要读它，不能现算。
struct RepoOverview: Identifiable {
    let root: String
    let name: String
    let isFileProvider: Bool
    let status: RepoStatus?
    /// 需要提交的改动数（不含忽略）
    let changes: Int
    let conflicts: Int

    var id: String { root }

    init(root: String, name: String, isFileProvider: Bool, status: RepoStatus?) {
        self.root = root
        self.name = name
        self.isFileProvider = isFileProvider
        self.status = status
        var changes = 0
        var conflicts = 0
        for state in status?.fileStates.values ?? [:].values {
            if state == .ignored { continue }
            changes += 1
            if state == .conflicted { conflicts += 1 }
        }
        self.changes = changes
        self.conflicts = conflicts
    }

    var branch: String { status?.branch ?? "—" }

    var badgeCount: Int { changes }
}

@MainActor
final class WorkbenchModel: ObservableObject {
    @Published var selection: String?
    @Published var showsIgnored = false

    static let shared = WorkbenchModel()

    /// 侧栏条目：仓库注册表 + 最近一次扫描结果，缺数据的仓库也要出现（否则用户以为没加上）。
    func overviews(repos: [RepoRef], statuses: [String: RepoStatus]) -> [RepoOverview] {
        repos.map { repo in
            RepoOverview(root: repo.root,
                         name: (repo.root as NSString).lastPathComponent,
                         isFileProvider: repo.isFileProvider,
                         status: statuses[repo.root])
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

// MARK: - 工作台

struct WorkbenchView: View {
    @ObservedObject var model = AppModel.shared
    @ObservedObject var workbench = WorkbenchModel.shared

    private var overviews: [RepoOverview] { model.overviews }

    private var current: RepoOverview? {
        if let selection = workbench.selection,
           let match = overviews.first(where: { $0.root == selection }) {
            return match
        }
        return overviews.first
    }

    var body: some View {
        HSplitView {
            sidebar
                .frame(minWidth: 210, idealWidth: 240, maxWidth: 320)
            detail
                .frame(minWidth: 520)
        }
        .onAppear(perform: ensureSelection)
        .onChange(of: model.repos) { _, _ in ensureSelection() }
    }

    private func ensureSelection() {
        if let selection = workbench.selection,
           model.repos.contains(where: { $0.root == selection }) { return }
        workbench.selection = overviews.first?.root
    }

    // MARK: 侧栏

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(L10n.t("workbench.sidebar.title", "仓库"))
                    .font(TGType.font(11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("\(overviews.count)")
                    .font(TGType.font(10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button {
                    model.addRepository()
                } label: {
                    Image(systemName: "plus")
                        .font(TGType.font(10, weight: .semibold))
                }
                .buttonStyle(.borderless)
                .help(L10n.t("workbench.sidebar.add", "添加要显示角标的仓库目录"))
                .accessibilityLabel(L10n.t("workbench.sidebar.add", "添加要显示角标的仓库目录"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider()

            if overviews.isEmpty {
                EmptyHint(icon: "tray",
                          text: L10n.t("workbench.empty.title", "还没有仓库"),
                          detail: L10n.t("workbench.empty.detail", "添加一个 Git 仓库，Finder 里就会出现角标和右键菜单"))
                    .padding(.bottom, 12)
            } else {
                List(selection: $workbench.selection) {
                    ForEach(overviews) { repo in
                        sidebarRow(repo)
                            .tag(repo.root)
                    }
                }
                .listStyle(.sidebar)
            }

            Divider()

            HStack(spacing: 6) {
                Button {
                    model.prepareDemo()
                } label: {
                    Image(systemName: "wand.and.stars")
                }
                .help(L10n.t("workbench.sidebar.demo", "生成一个包含九种状态的演示仓库"))
                .accessibilityLabel(L10n.t("workbench.sidebar.demo", "生成一个包含九种状态的演示仓库"))
                Button {
                    DialogRouter.shared.openGlobalSettings()
                } label: {
                    Image(systemName: "gearshape")
                }
                .help(L10n.t("workbench.sidebar.settings", "设置"))
                .accessibilityLabel(L10n.t("workbench.sidebar.settings", "设置"))
                Spacer()
                Button {
                    model.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help(L10n.t("workbench.sidebar.rescan", "重新扫描全部仓库"))
                .accessibilityLabel(L10n.t("workbench.sidebar.rescan", "重新扫描全部仓库"))
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.bar)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    private func sidebarRow(_ repo: RepoOverview) -> some View {
        // 文字颜色交给系统：List 的选中底色在「窗口是否 key」时不一样（强调蓝 / 浅灰），
        // 手写白色会在窗口失焦时变成白底白字。只有计数胶囊自己着色——它有自己的底。
        HStack(spacing: 8) {
            Image(systemName: repo.isFileProvider ? "exclamationmark.icloud.fill" : "folder.fill")
                .font(TGType.font(11))
                .foregroundStyle(repo.isFileProvider ? Color.orange : Color.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(repo.name)
                        .font(TGType.font(12, weight: .medium))
                        .lineLimit(1)
                    if repo.conflicts > 0 {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(TGType.font(9))
                            .foregroundStyle(.red)
                    }
                }
                Text(repo.branch)
                    .font(TGType.font(9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
            }
            Spacer(minLength: 4)
            if repo.changes > 0 {
                Text("\(repo.changes)")
                    .font(TGType.font(9.5, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.orange.opacity(0.18)))
                    .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 2)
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

    // MARK: 详情

    @ViewBuilder
    private var detail: some View {
        if let repo = current {
            RepoDetailView(repo: repo,
                           status: repo.status,
                           showsIgnored: $workbench.showsIgnored)
                .id(repo.root)
        } else {
            OnboardingView()
                .background(Color(nsColor: .windowBackgroundColor))
        }
    }
}

// MARK: - 仓库详情

struct RepoDetailView: View {
    let repo: RepoOverview
    let status: RepoStatus?
    @Binding var showsIgnored: Bool

    @State private var selectedPath: String?
    /// 变更分组结果。只在扫描结果或「忽略项」开关变化时重算，选中行变化时直接读。
    @State private var sections: [ChangeSection] = []
    /// 过滤框内容（按相对路径匹配，不区分大小写）
    @State private var filter = ""

    private var rootURL: URL { URL(fileURLWithPath: repo.root, isDirectory: true) }

    /// 应用过滤后的分组；过滤条件为空时直接返回缓存
    private var visibleSections: [ChangeSection] {
        let keyword = filter.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return sections }
        return sections.compactMap { section in
            let items = section.items.filter { $0.relativePath.localizedCaseInsensitiveContains(keyword) }
            return items.isEmpty ? nil : ChangeSection(group: section.group, items: items)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            actionBar
            Divider()
            if let status {
                changeList(status)
            } else {
                EmptyHint(icon: "clock.arrow.circlepath",
                          text: L10n.t("workbench.scanning.title", "正在扫描…"),
                          detail: L10n.t("workbench.scanning.detail", "首次打开仓库需要跑一次 git status"))
            }
            Divider()
            statusBar
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: status, initial: true) { _, new in rebuildSections(new) }
        .onChange(of: showsIgnored) { _, _ in rebuildSections(status) }
    }

    private func rebuildSections(_ status: RepoStatus?) {
        sections = status.map(groupedEntries) ?? []
    }

    // MARK: 头部

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(repo.name)
                    .font(TGType.font(15, weight: .semibold))
                    .lineLimit(1)
                if repo.isFileProvider {
                    pill(L10n.t("workbench.badge.unsupported", "不支持角标"), color: .orange)
                }
                Spacer()
                if let status {
                    if let upstream = status.upstream {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.up")
                                .font(TGType.font(8, weight: .bold))
                            Text("\(status.ahead)")
                            Image(systemName: "arrow.down")
                                .font(TGType.font(8, weight: .bold))
                            Text("\(status.behind)")
                        }
                        .font(TGType.font(9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .help(L10n.t("workbench.aheadbehind.help", "相对 %@ 的领先 / 落后提交数", [upstream]))
                    }
                    pill(status.branch ?? L10n.t("workbench.detached", "分离头指针"),
                         color: status.branch == nil ? .orange : .accentColor,
                         icon: "arrow.triangle.branch")
                }
            }

            Text(repo.root)
                .font(TGType.font(9.5, design: .monospaced))
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.head)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    private func pill(_ text: String, color: Color, icon: String? = nil) -> some View {
        HStack(spacing: 3) {
            if let icon {
                Image(systemName: icon).font(TGType.font(8.5, weight: .semibold))
            }
            Text(text).font(TGType.font(9.5, weight: .medium))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .background(Capsule().fill(color.opacity(0.14)))
        .foregroundStyle(color)
    }

    // MARK: 操作条

    private var actionBar: some View {
        HStack(spacing: 8) {
            Button {
                openDialog(.commit)
            } label: {
                Label(L10n.t("workbench.action.commit", "提交…"), systemImage: "checkmark.circle")
            }
            .buttonStyle(.borderedProminent)
            .disabled(repo.changes == 0)

            Button {
                openDialog(.sync)
            } label: {
                Label(L10n.t("workbench.action.sync", "同步…"), systemImage: "arrow.triangle.2.circlepath")
            }

            Button {
                openDialog(.log)
            } label: {
                Label(L10n.t("workbench.action.log", "日志"), systemImage: "list.bullet.rectangle")
            }

            Button {
                openDialog(.revisionGraph)
            } label: {
                Label(L10n.t("workbench.action.graph", "版本图"), systemImage: "point.topleft.down.curvedto.point.bottomright.up")
            }

            Spacer()

            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField(L10n.t("workbench.filter.placeholder", "过滤改动"), text: $filter)
                    .textFieldStyle(.plain)
                    .frame(width: 150)
                    .accessibilityLabel(L10n.t("workbench.filter.placeholder", "过滤改动"))
                if !filter.isEmpty {
                    Button {
                        filter = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t("workbench.filter.clear", "清除过滤"))
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
            )

            Toggle(isOn: $showsIgnored) {
                Text(L10n.t("workbench.ignored.toggle", "忽略项"))
                    .font(TGType.font(10.5))
            }
            .toggleStyle(.checkbox)
            .help(L10n.t("workbench.ignored.help", "显示 .gitignore 命中的文件"))

            Button {
                openFolderInFinder(repo.root)
            } label: {
                Label(L10n.t("workbench.action.reveal", "在 Finder 中打开"), systemImage: "finder")
            }
            .help(L10n.t("workbench.action.reveal", "在 Finder 中打开"))
            .accessibilityLabel(L10n.t("workbench.action.reveal", "在 Finder 中打开"))

            Button {
                AppModel.shared.refreshRepo(at: rootURL)
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help(L10n.t("workbench.action.rescan", "重新扫描这个仓库"))
            .accessibilityLabel(L10n.t("workbench.action.rescan", "重新扫描这个仓库"))
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func openDialog(_ verb: TGVerb) {
        DialogRouter.shared.open(verb: verb, root: rootURL)
    }

    // MARK: 变更列表

    private func changeList(_ status: RepoStatus) -> some View {
        let groups = visibleSections
        return Group {
            if groups.isEmpty {
                if !sections.isEmpty {
                    // 有改动但都被过滤掉了
                    VStack(spacing: 6) {
                        Text(L10n.t("workbench.filter.empty", "没有匹配的改动"))
                            .font(TGType.font(11))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(TGType.font(30))
                            .foregroundStyle(Color.green.opacity(0.75))
                        Text(L10n.t("workbench.clean.title", "工作区干净"))
                            .font(TGType.font(13, weight: .medium))
                        Text(L10n.t("workbench.clean.detail", "没有需要提交的改动。改完文件回到这里会自动刷新。"))
                            .font(TGType.font(10.5))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                List(selection: $selectedPath) {
                    ForEach(groups, id: \.group) { section in
                        Section {
                            ForEach(section.items, id: \.path) { item in
                                row(item)
                                    .tag(item.path)
                                    .contextMenu {
                                        Button(L10n.t("workbench.row.diff", "显示差异")) { openDiff(item.path) }
                                        Button("Blame") {
                                            DialogRouter.shared.open(verb: .blame, root: rootURL,
                                                                     paths: [URL(fileURLWithPath: item.path)])
                                        }
                                        Divider()
                                        Button(L10n.t("workbench.reveal.context", "在 Finder 中显示")) {
                                            revealInFinder(item.path)
                                        }
                                    }
                            }
                        } header: {
                            HStack(spacing: 5) {
                                Text(section.group.title)
                                Text("\(section.items.count)")
                                    .foregroundStyle(.tertiary)
                            }
                            .font(TGType.font(10.5, weight: .semibold))
                        }
                    }
                }
                .listStyle(.inset)
                .focusable()
                // 回车 / 空格打开选中项的差异：之前只有双击一条路
                .onKeyPress(.return) {
                    guard let selectedPath else { return .ignored }
                    openDiff(selectedPath)
                    return .handled
                }
                .onKeyPress(.space) {
                    guard let selectedPath else { return .ignored }
                    openDiff(selectedPath)
                    return .handled
                }
            }
        }
    }

    private func row(_ item: ChangeItem) -> some View {
        HStack(spacing: 7) {
            Image(systemName: item.state.symbolName)
                .font(TGType.font(10, weight: .semibold))
                .foregroundStyle(item.state.color)
                .frame(width: 13)
            Text(item.relativePath)
                .font(TGType.font(11.5))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            Text(item.state.shortLabel)
                .font(TGType.font(9.5))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 1)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { openDiff(item.path) }
        // 行内是「图标 + 路径 + 状态字」三段，VoiceOver 逐段念会拆成三句；
        // 合成一句「修改，abc/def.swift」更有用。
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.state.shortLabel)，\(item.relativePath)")
        .accessibilityHint(L10n.t("workbench.row.hint", "双击或按回车显示差异"))
    }

    private func openDiff(_ path: String) {
        DialogRouter.shared.open(verb: .diff, root: rootURL,
                                 paths: [URL(fileURLWithPath: path)])
    }

    // MARK: 状态栏

    private var statusBar: some View {
        HStack(spacing: 8) {
            if let status {
                Text(L10n.t("workbench.status.summary", "%d 处改动 · 分支 %@", [repo.changes, status.branch ?? "—"]))
                    .font(TGType.font(9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                // 两段都是等宽小字，挨在一起会读成一句话（「分支 xxx 扫描 0 秒前」）
                Text("·")
                    .font(TGType.font(9.5, design: .monospaced))
                    .foregroundStyle(.quaternary)
                ScanAgeText(status: status)
                    .font(TGType.font(9.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
            } else {
                Text(L10n.t("workbench.status.never", "尚未扫描"))
                    .font(TGType.font(9.5))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            if let selectedPath {
                Button(L10n.t("workbench.status.selectedDiff", "选中项的差异")) { openDiff(selectedPath) }
                    .buttonStyle(.link)
                    .font(TGType.font(10))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(.bar)
    }

    // MARK: 分组

    struct ChangeItem {
        let path: String
        let relativePath: String
        let state: OverlayState
    }

    struct ChangeSection {
        let group: ChangeGroup
        let items: [ChangeItem]
    }

    private func groupedEntries(_ status: RepoStatus) -> [ChangeSection] {
        let prefix = repo.root.hasSuffix("/") ? repo.root : repo.root + "/"
        let items = status.fileStates.compactMap { path, state -> ChangeItem? in
            if state == .ignored && !showsIgnored { return nil }
            if state == .normal { return nil }
            let relative = path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
            return ChangeItem(path: path, relativePath: relative, state: state)
        }

        return ChangeGroup.allCases.compactMap { group in
            let bucket = items
                .filter { ChangeGroup.group(for: $0.state) == group }
                .sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
            return bucket.isEmpty ? nil : ChangeSection(group: group, items: bucket)
        }
    }
}

// MARK: - 扫描时间

/// 「扫描 N 秒前」。用 TimelineView 每秒重绘一次，否则这个数字要等下一次界面刷新才会变。
private struct ScanAgeText: View {
    let status: RepoStatus

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            Text(text(now: context.date))
        }
    }

    private func text(now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(status.generatedAt)))
        let age: String
        if seconds < 60 {
            age = L10n.t("workbench.scan.age.seconds", "扫描 %d 秒前", [seconds])
        } else {
            age = L10n.t("workbench.scan.age.minutes", "扫描 %d 分钟前", [seconds / 60])
        }
        let mode = status.isIncremental
            ? L10n.t("workbench.scan.incremental", "增量")
            : L10n.t("workbench.scan.full", "全量")
        return "\(age) · \(mode) git \(Int(status.duration * 1000))ms"
    }
}

// MARK: - 状态图标

extension OverlayState {
    var symbolName: String {
        switch self {
        case .conflicted: return "exclamationmark.triangle.fill"
        case .modified: return "pencil.circle.fill"
        case .added: return "plus.circle.fill"
        case .deleted: return "minus.circle.fill"
        case .unversioned: return "questionmark.circle.fill"
        case .ignored: return "eye.slash.circle.fill"
        case .readOnly: return "lock.circle.fill"
        case .external: return "arrow.triangle.branch"
        case .normal: return "checkmark.circle"
        }
    }

    var color: Color {
        switch self {
        case .conflicted: return .red
        case .modified: return .orange
        case .added: return .green
        case .deleted: return Palette.deletedText
        case .unversioned: return Palette.renamedText
        case .ignored: return .secondary
        case .readOnly: return .secondary
        case .external: return Palette.mergedText
        case .normal: return .secondary
        }
    }

    var shortLabel: String {
        switch self {
        case .conflicted: return L10n.t("workbench.group.conflicted", "冲突")
        case .modified: return L10n.t("workbench.state.modified", "修改")
        case .added: return L10n.t("workbench.group.added", "新增")
        case .deleted: return L10n.t("workbench.state.deleted", "删除")
        case .unversioned: return L10n.t("workbench.group.unversioned", "未跟踪")
        case .ignored: return L10n.t("workbench.state.ignored", "忽略")
        case .readOnly: return L10n.t("workbench.state.readonly", "只读")
        case .external: return L10n.t("workbench.state.submodule", "子模块")
        case .normal: return L10n.t("workbench.state.normal", "正常")
        }
    }
}
