import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class GraphSession: ObservableObject {
    let root: URL
    private let repository: GitRepository

    @Published private(set) var rows: [GraphRow] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorText: String?
    @Published private(set) var detail: UnifiedDiff = .empty
    @Published private(set) var detailLoading = false
    @Published var selected: CommitEntry?
    @Published var filter = ""
    @Published private(set) var hasMore = false
    @Published private(set) var selectedFiles: [CommitFileChange] = []
    let mergeState = DiffMergeState()

    // MARK: 对比模式（对齐 TortoiseGit 的 Compare revisions，⌘ 点击第二个提交）

    @Published private(set) var comparisonHash: String?
    @Published private(set) var compareDiff: UnifiedDiff = .empty

    var isComparing: Bool { comparisonHash != nil }

    /// 对比区间：rows 从新到旧，索引大的为 older
    var comparisonRange: (older: String, newer: String)? {
        guard let a = selected?.hash, let b = comparisonHash,
              let ia = rows.firstIndex(where: { $0.commit.hash == a }),
              let ib = rows.firstIndex(where: { $0.commit.hash == b }) else { return nil }
        return ia > ib ? (a, b) : (b, a)
    }

    private var loadTask: Task<Void, Never>?

    /// 提交级操作（拣选 / 建分支 / 打标签）的反馈。
    /// 以前拣选是 `try?` 静默丢弃的：失败时界面毫无反应，用户只会以为没点上。
    typealias Notice = RepoSession.Notice
    let actions = ActionSession()
    @Published var notice: Notice?

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
        // 二进制文件要另外读两侧原始内容（见 `DiffMergeState.reloadBinary`）
        mergeState.binaryRepository = repository
    }

    var width: CGFloat {
        CGFloat(max(rows.map(\.laneCount).max() ?? 1, 1)) * 12 + 10
    }

    var filteredRows: [GraphRow] {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return rows }
        return rows.filter {
            $0.commit.subject.lowercased().contains(needle)
                || $0.commit.authorName.lowercased().contains(needle)
                || $0.commit.shortHash.hasPrefix(needle)
        }
    }

    func load() async {
        isLoading = true
        errorText = nil
        do {
            let page = try await repository.log(limit: 400)
            rows = CommitGraph.build(page.commits)
            hasMore = page.hasMore
            if selected == nil, let first = page.commits.first {
                select(first)
            }
        } catch {
            errorText = (error as? GitError)?.description ?? String(describing: error)
        }
        isLoading = false
    }

    /// 拣选提交到当前分支（成功后产生新提交，提交信息沿用原提交）
    func cherryPick(_ commit: CommitEntry) async -> Bool {
        let ok = await actions.run(L10n.t("log.action.cherryPick", "拣选 %@ 到当前分支", [commit.shortHash])) {
            let r = try await self.repository.cherryPick(commit.hash)
            guard r.exitCode == 0 else { throw GitError.nonZeroExit(r.exitCode, r.stderr) }
            return r.stdoutText + r.stderr
        }
        if ok {
            notice = Notice(level: .success, text: L10n.t("log.notice.cherryPickDone", "已把 %@ 拣选到当前分支", [commit.shortHash]),
                            detail: commit.subject)
            await load()
        } else {
            let conflicts = await repository.unmergedPaths()
            if !conflicts.isEmpty {
                notice = Notice(level: .warning,
                                text: L10n.t("log.notice.cherryPickConflict", "拣选有冲突，需要先解决"),
                                detail: conflicts.joined(separator: "\n")
                                    + "\n" + L10n.t("log.notice.cherryPickConflictDetail", "解决冲突后到提交窗口确认，再执行 git cherry-pick --continue；\n要放弃这次拣选请执行 git cherry-pick --abort。"))
            } else {
                notice = Notice(level: .failure, text: L10n.t("log.notice.cherryPickFailed", "拣选失败"), detail: actions.errorText)
            }
        }
        return ok
    }

    func createBranch(named name: String, at commit: CommitEntry, checkout: Bool) async -> Bool {
        let ok = await actions.run(L10n.t("log.action.createBranch", "创建分支 %@（起点 %@）", [name, commit.shortHash])) {
            let r = try await self.repository.createBranch(name, at: commit.hash, checkout: checkout)
            guard r.exitCode == 0 else { throw GitError.nonZeroExit(r.exitCode, r.stderr) }
            return r.stdoutText + r.stderr
        }
        if ok {
            notice = Notice(level: .success,
                            text: checkout ? L10n.t("log.notice.branchCreatedCheckout", "已创建并切换到分支 %@", [name]) : L10n.t("log.notice.branchCreated", "已创建分支 %@", [name]),
                            detail: L10n.t("log.notice.branchDetail", "起点 %@（%@）", [commit.shortHash, commit.subject]))
            await load()
        } else {
            notice = Notice(level: .failure, text: L10n.t("log.notice.branchFailed", "创建分支失败"), detail: actions.errorText)
        }
        return ok
    }

    func createTag(named name: String, message: String?, at commit: CommitEntry) async -> Bool {
        let annotated = !(message ?? "").isEmpty
        let ok = await actions.run(L10n.t("log.action.createTag", "在 %@ 上打%@标签 %@",
                                          [commit.shortHash,
                                           annotated ? L10n.t("log.tag.annotated", "附注") : L10n.t("log.tag.lightweight", "轻量"),
                                           name])) {
            let r = try await self.repository.createTag(name, message: message, at: commit.hash)
            guard r.exitCode == 0 else { throw GitError.nonZeroExit(r.exitCode, r.stderr) }
            return r.stdoutText + r.stderr
        }
        if ok {
            notice = Notice(level: .success, text: L10n.t("log.notice.tagCreated", "已创建标签 %@", [name]),
                            detail: L10n.t("log.notice.tagDetail", "指向 %@；要发布到远程还需单独推送标签。", [commit.shortHash]))
            await load()
        } else {
            notice = Notice(level: .failure, text: L10n.t("log.notice.tagFailed", "创建标签失败"), detail: actions.errorText)
        }
        return ok
    }

    func select(_ commit: CommitEntry) {
        // 对比模式下普通点击只换主选（不退出对比，防合成事件覆盖对比状态）；
        // 点到对比副选自己 → 退出对比并选中它。
        if isComparing && commit.hash == comparisonHash {
            selected = commit
            Task { await exitComparison() }
            return
        }
        selected = commit
        if isComparing {
            Task { await loadComparison() }
            return
        }
        detailLoading = true
        detail = .empty
        selectedFiles = []
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            async let diff = try? self.repository.diff(mode: .commit(commit.hash),
                                                       options: self.mergeState.options,
                                                       contextLines: GitRepository.fullContextLines)
            async let files = try? self.repository.files(inCommit: commit.hash)
            let (d, f) = await (diff, files)
            guard !Task.isCancelled else { return }
            self.detail = d ?? .empty
            self.mergeState.binaryContext = .diffMode(.commit(commit.hash))
            self.mergeState.bindAndKeep(d ?? .empty)
            self.selectedFiles = f ?? []
            self.detailLoading = false
        }
    }

    // MARK: - 对比模式

    /// ⌘ 点击（或右键菜单）：进入/切换/退出对比
    func toggleComparison(with commit: CommitEntry) async {
        switch CommitComparison.plan(comparisonHash: comparisonHash,
                                     selectedHash: selected?.hash,
                                     target: commit.hash) {
        case .exit:
            await exitComparison()
        case .alreadyPrimary:
            break // 版本图没有 notice 通道，点主选静默返回
        case .becomePrimary:
            select(commit) // 此刻 comparisonHash == nil，select 不会误触 exitComparison
        case .becomeSecondary:
            comparisonHash = commit.hash
            detailLoading = true
            await loadComparison()
        }
    }

    func exitComparison() async {
        comparisonHash = nil
        compareDiff = .empty
        // 恢复单提交视图
        if let commit = selected {
            let diff = try? await repository.diff(mode: .commit(commit.hash),
                                                  options: mergeState.options,
                                                  contextLines: GitRepository.fullContextLines)
            detail = diff ?? .empty
            mergeState.binaryContext = .diffMode(.commit(commit.hash))
            mergeState.bindAndKeep(diff ?? .empty)
            detailLoading = false
        }
    }

    private func loadComparison() async {
        guard let range = comparisonRange else { detailLoading = false; return }
        let diff = try? await repository.diff(mode: .range(range.older, range.newer),
                                              options: mergeState.options,
                                              contextLines: GitRepository.fullContextLines)
        compareDiff = diff ?? .empty
        mergeState.binaryContext = .diffMode(.range(range.older, range.newer))
        mergeState.bindAndKeep(compareDiff)
        detailLoading = false
    }

    /// 工具栏选项变化：git 参数变了就重新加载，否则只重算词级高亮。
    func optionsChanged(_ options: DiffOptions) {
        if isComparing {
            Task {
                detailLoading = true
                await loadComparison()
            }
        } else if let commit = selected {
            Task {
                detailLoading = true
                let diff = try? await repository.diff(mode: .commit(commit.hash), options: options,
                                                      contextLines: GitRepository.fullContextLines)
                detail = diff ?? .empty
                mergeState.binaryContext = .diffMode(.commit(commit.hash))
                mergeState.bindAndKeep(diff ?? .empty)
                detailLoading = false
            }
        }
    }

    /// 把 `%D` 的装饰串拆成可点的徽标（HEAD -> main, tag: v1.0, origin/main）。
    func decorations(_ commit: CommitEntry) -> [(text: String, isHead: Bool)] {
        guard !commit.refsRaw.isEmpty else { return [] }
        return commit.refsRaw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { raw in
                var text = raw
                var isHead = false
                if text.hasPrefix("HEAD -> ") {
                    text = String(text.dropFirst("HEAD -> ".count))
                    isHead = true
                } else if text == "HEAD" {
                    isHead = true
                }
                if text.hasPrefix("tag: ") { text = String(text.dropFirst(5)) }
                return (text, isHead)
            }
    }
}

struct GraphView: View {
    @ObservedObject var session: GraphSession
    @State private var cmdMonitor = CmdClickMonitor()
    @State private var pendingCherryPick: CommitEntry?

    var body: some View {
        DialogScaffold(icon: "point.topleft.down.curvedto.point.bottomright.up",
                       title: L10n.t("graph.title", "版本图 — %@", [session.root.lastPathComponent]),
                       subtitle: session.rows.isEmpty ? L10n.t("graph.loading", "读取中…") : L10n.t("log.count.commits", "%d 个提交", [session.rows.count])) {
            VStack(spacing: 0) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.level, text: notice.text, detail: notice.detail,
                                    onDismiss: { session.notice = nil })
                }
                if session.isComparing {
                    comparisonBanner
                }
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        searchBar
                        Divider()
                        if let error = session.errorText {
                            EmptyHint(icon: "exclamationmark.triangle", text: L10n.t("graph.error.loadFailed", "读取历史失败"), detail: error)
                        } else {
                            commitList
                        }
                    }
                    .frame(width: 470)

                    Divider()

                    detailPane
                }
            }
            .background {
                CmdClickWindowProbe(monitor: cmdMonitor)
            }
            .onAppear {
                cmdMonitor.onCmdClick = { hash in
                    guard let row = session.rows.first(where: { $0.commit.hash == hash }) else { return }
                    Task { await session.toggleComparison(with: row.commit) }
                }
            }
        } footer: {
            if session.hasMore {
                Text(L10n.t("graph.footer.limit", "仅显示最近 %d 个提交", [400]))
                    .font(TGType.font(10))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if session.isLoading { ProgressView().controlSize(.small) }
            Button(L10n.t("common.close", "关闭")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 1060, minHeight: 640)
        .task { await session.load() }
        .alert(L10n.t("log.alert.cherryPickTitle", "拣选此提交？"), isPresented: Binding(
            get: { pendingCherryPick != nil },
            set: { if !$0 { pendingCherryPick = nil } }
        ), presenting: pendingCherryPick) { commit in
            Button(L10n.t("common.cancel", "取消"), role: .cancel) { pendingCherryPick = nil }
            Button(L10n.t("log.alert.cherryPickButton", "拣选")) {
                pendingCherryPick = nil
                Task { _ = await session.cherryPick(commit) }
            }
        } message: { commit in
            Text(L10n.t("graph.alert.cherryPickMessage", "把 %@（%@）的改动应用到当前分支，并立即产生一个新提交。\n有冲突时会停下来，需要先解决冲突。", [commit.shortHash, commit.subject]))
        }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
            TextField(L10n.t("graph.filter.placeholder", "搜索提交信息、作者或哈希"), text: $session.filter)
                .textFieldStyle(.plain)
                .font(TGType.font(11))
            if !session.filter.isEmpty {
                Button {
                    session.filter = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").font(TGType.font(10))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
                .help(L10n.t("graph.filter.clear", "清除搜索"))
                .accessibilityLabel(L10n.t("graph.filter.clear", "清除搜索"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var commitList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(session.filteredRows) { row in
                    commitRow(row)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func commitRow(_ row: GraphRow) -> some View {
        let isSelected = session.selected?.hash == row.commit.hash
        let isComparisonSelected = session.comparisonHash == row.commit.hash
        return HStack(spacing: 6) {
            GraphCell(row: row)
                .frame(width: session.width, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(row.commit.subject)
                        .font(TGType.font(11.5, weight: isSelected ? .semibold : .regular))
                        .lineLimit(1)
                    ForEach(Array(session.decorations(row.commit).enumerated()), id: \.offset) { _, tag in
                        Text(tag.text)
                            .font(TGType.font(8.5, weight: .medium))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(tag.isHead ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 3))
                            .foregroundStyle(tag.isHead ? Color.accentColor : Color.secondary)
                    }
                    Spacer(minLength: 0)
                }
                Text("\(row.commit.authorName) · \(row.commit.shortHash) · \(BlameView.relative(row.commit.committerDate))")
                    .font(TGType.font(9.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
        .frame(height: 34)
        .background(rowBackground(isSelected: isSelected,
                                  isComparisonSelected: isComparisonSelected))
        .contentShape(Rectangle())
        // 普通点击只做主选；⌘ 点击由 CmdClickMonitor 在事件分发前截获
        .onTapGesture { session.select(row.commit) }
        .background {
            CmdClickFrameReader(hash: row.commit.hash, monitor: cmdMonitor)
        }
        .contextMenu {
            Button(L10n.t("log.menu.copyHash", "复制提交号")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.commit.hash, forType: .string)
            }
            Button(L10n.t("log.menu.copySubject", "复制提交信息")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.commit.subject, forType: .string)
            }
            Divider()
            if session.isComparing {
                if session.comparisonHash != row.commit.hash {
                    Button(L10n.t("log.menu.switchCompare", "切换对比对象")) {
                        Task { await session.toggleComparison(with: row.commit) }
                    }
                    .disabled(session.selected?.hash == row.commit.hash)
                }
                Button(L10n.t("log.menu.exitCompare", "退出对比模式")) {
                    Task { await session.exitComparison() }
                }
            } else {
                Button(L10n.t("log.menu.compareWith", "与所选版本对比")) {
                    Task { await session.toggleComparison(with: row.commit) }
                }
                .disabled(session.selected?.hash == row.commit.hash)
            }
            Divider()
            Button(L10n.t("graph.menu.showLog", "查看该提交的日志")) {
                DialogRouter.shared.open(verb: .log, root: session.root)
            }
            Button(L10n.t("log.menu.branchHere", "在此提交上创建分支…")) {
                CommitPrompt.createBranch(at: row.commit) { name, checkout in
                    Task { _ = await session.createBranch(named: name, at: row.commit, checkout: checkout) }
                }
            }
            Button(L10n.t("log.menu.tagHere", "在此提交上打标签…")) {
                CommitPrompt.createTag(at: row.commit) { name, message in
                    Task { _ = await session.createTag(named: name, message: message, at: row.commit) }
                }
            }
            if !row.commit.isMerge {
                Button(L10n.t("log.menu.cherryPickHere", "拣选此提交到当前分支…")) {
                    pendingCherryPick = row.commit
                }
            }
            Button(L10n.t("log.menu.exportHere", "导出此版本…")) {
                DialogRouter.shared.open(verb: .export, root: session.root, revision: row.commit.hash)
            }
        }
    }

    /// 主选蓝色 / 对比副选橙色
    private func rowBackground(isSelected: Bool, isComparisonSelected: Bool) -> Color {
        if isSelected { return Color.accentColor.opacity(0.12) }
        if isComparisonSelected { return Color.orange.opacity(0.15) }
        return .clear
    }

    /// 对比模式横幅
    private var comparisonBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.left.arrow.right.circle.fill")
                .foregroundStyle(Color.accentColor)
                .font(TGType.font(11))
            Text(L10n.t("log.compare.mode", "对比模式"))
                .font(TGType.font(10.5, weight: .semibold))
            if let range = session.comparisonRange {
                Text("\(String(range.older.prefix(8))) ↔ \(String(range.newer.prefix(8)))")
                    .font(TGType.font(10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            if !session.compareDiff.isEmpty {
                Text(L10n.t("log.compare.summary", "%d 个文件 · +%d −%d", [session.compareDiff.files.count, session.compareDiff.totalAdded, session.compareDiff.totalDeleted]))
                    .font(TGType.font(10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Text(L10n.t("log.compare.hint", "⌘ 点击其他提交可更换对比对象"))
                .font(TGType.font(10))
                .foregroundStyle(.tertiary)
            Spacer()
            Button {
                Task { await session.exitComparison() }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "xmark.circle.fill")
                    Text(L10n.t("log.compare.exit", "退出对比"))
                }
                .font(TGType.font(10))
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.10))
    }

    private var detailPane: some View {
        VStack(spacing: 0) {
            if let commit = session.selected {
                VStack(alignment: .leading, spacing: 4) {
                    Text(commit.subject)
                        .font(TGType.font(12, weight: .semibold))
                        .lineLimit(2)
                    Text("\(commit.authorName) <\(commit.authorEmail)>")
                        .font(TGType.font(10))
                        .foregroundStyle(.secondary)
                    Text("\(commit.shortHash) · \(Self.dateText(commit.committerDate))"
                         + (commit.parents.count > 1 ? " · " + L10n.t("graph.detail.mergeParents", "合并提交（%d 个父提交）", [commit.parents.count]) : ""))
                        .font(TGType.font(9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    if !commit.body.isEmpty {
                        Text(commit.body)
                            .font(TGType.font(10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(6)
                            .textSelection(.enabled)
                    }
                    if !session.selectedFiles.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                ForEach(session.selectedFiles) { file in
                                    Text("\(file.change.rawValue) \(file.path)")
                                        .font(TGType.font(9, design: .monospaced))
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Color.secondary.opacity(0.10),
                                                    in: RoundedRectangle(cornerRadius: 3))
                                        .contentShape(Rectangle())
                                        .help(file.path)
                                        .contextMenu {
                                            if let commit = session.selected {
                                                Button(L10n.t("log.menu.compareWorktree", "与工作区比较")) {
                                                    DialogRouter.shared.openCompareWithWorktree(
                                                        root: session.root,
                                                        relativePath: file.path,
                                                        commit: commit.hash)
                                                }
                                                .disabled(file.change == .deleted)
                                            }
                                            Button(L10n.t("graph.menu.copyPath", "复制路径")) {
                                                NSPasteboard.general.clearContents()
                                                NSPasteboard.general.setString(file.path, forType: .string)
                                            }
                                        }
                                }
                            }
                        }
                        .frame(height: 16)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                Divider()
            }

            if session.detailLoading {
                VStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(L10n.t("graph.detail.loading", "读取差异…")).font(TGType.font(10)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                MultiFileMergeDiffView(state: session.mergeState,
                                       emptyText: session.selected == nil ? L10n.t("graph.empty.selectCommit", "选择左侧的提交") : L10n.t("graph.empty.noDiff", "该提交没有可显示的差异"),
                                       onChange: { session.optionsChanged($0) })
            }
        }
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    static func dateText(_ date: Date) -> String {
        dateFormatter.string(from: date)
    }
}

/// 泳道图形单元格。
///
/// 用 Canvas 而不是嵌套 ForEach 叠矩形：一屏能画几百行，
/// 每行 3~5 条竖线用 SwiftUI 视图拼会明显拖慢滚动。
struct GraphCell: View {
    let row: GraphRow

    var body: some View {
        Canvas { context, size in
            let laneWidth: CGFloat = 12
            let midY = size.height / 2
            let x: (Int) -> CGFloat = { CGFloat($0) * laneWidth + laneWidth / 2 + 2 }

            func color(_ lane: Int) -> Color {
                let c = CommitGraph.color(for: lane)
                return Palette.lane(c.r, c.g, c.b)
            }

            // 上半段：本行之前存在的泳道
            for lane in row.lanesBefore.indices {
                let continues = lane < row.lanesAfter.count && row.lanesAfter[lane] == row.lanesBefore[lane]
                var path = Path()
                path.move(to: CGPoint(x: x(lane), y: 0))
                path.addLine(to: CGPoint(x: x(lane), y: continues ? size.height : midY))
                context.stroke(path, with: .color(color(lane)), lineWidth: 1.6)
            }

            // 下半段：本行之后继续的泳道
            for lane in row.lanesAfter.indices {
                let continues = lane < row.lanesBefore.count && row.lanesBefore[lane] == row.lanesAfter[lane]
                guard !continues else { continue }
                var path = Path()
                path.move(to: CGPoint(x: x(lane), y: midY))
                path.addLine(to: CGPoint(x: x(lane), y: size.height))
                context.stroke(path, with: .color(color(lane)), lineWidth: 1.6)
            }

            // 分叉线：点 → 各父提交所在泳道
            for parentLane in row.parentLanes where parentLane != row.lane {
                var path = Path()
                path.move(to: CGPoint(x: x(row.lane), y: midY))
                path.addCurve(to: CGPoint(x: x(parentLane), y: size.height),
                              control1: CGPoint(x: x(row.lane), y: midY + 8),
                              control2: CGPoint(x: x(parentLane), y: size.height - 8))
                context.stroke(path, with: .color(color(parentLane)), lineWidth: 1.4)
            }

            // 提交点
            let dot = CGRect(x: x(row.lane) - 3, y: midY - 3, width: 6, height: 6)
            context.fill(Path(ellipseIn: dot), with: .color(color(row.lane)))
            context.stroke(Path(ellipseIn: dot.insetBy(dx: -1.2, dy: -1.2)),
                           with: .color(Color(nsColor: .textBackgroundColor)), lineWidth: 1.2)
        }
    }
}
