import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class SubmoduleSession: DialogSession {
    let root: URL
    private let repository: GitRepository

    @Published private(set) var submodules: [SubmoduleEntry] = []
    @Published var selectedPath: String?
    @Published private(set) var isLoading = false

    // MARK: 差异详情
    @Published var baseRevision: BaseRevision = .index
    @Published private(set) var diff: SubmoduleDiff?
    @Published private(set) var isLoadingDiff = false

    @Published var newURL = ""
    @Published var newPath = ""
    @Published var newBranch = ""

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
    }

    var selected: SubmoduleEntry? { submodules.first { $0.path == selectedPath } }

    func load() async {
        isLoading = true
        do {
            submodules = try await repository.submodules()
        } catch {
            notice = Message(text: L10n.t("submodule.error.loadFailed", "读取子模块失败"), detail: (error as? GitError)?.description ?? "\(error)", isError: true)
        }
        isLoading = false
        if selectedPath == nil || !submodules.contains(where: { $0.path == selectedPath }) {
            selectedPath = submodules.first?.path
        }
        await loadDiff()
    }

    func updateAll() async {
        let ok = await perform(L10n.t("submodule.action.updateAll", "初始化并更新全部子模块")) {
            let result = try await self.repository.updateSubmodules()
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
            return output
        }
        if ok { succeed(L10n.t("submodule.notice.updated", "子模块已更新")) }
        await load()
    }

    func syncAll() async {
        let ok = await perform(L10n.t("submodule.action.sync", "同步子模块 URL")) {
            let result = try await self.repository.syncSubmodules()
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stderr
        }
        if ok { succeed(L10n.t("submodule.notice.synced", "URL 已同步")) }
    }

    func add() async {
        let url = newURL.trimmingCharacters(in: .whitespaces)
        var path = newPath.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else {
            notice = Message(text: L10n.t("submodule.error.urlRequired", "仓库地址不能为空"), isError: true)
            return
        }
        if path.isEmpty {
            // 与 git 一致：默认取仓库名去掉 .git
            path = (url as NSString).lastPathComponent.replacingOccurrences(of: ".git", with: "")
        }
        let ok = await perform(L10n.t("submodule.action.add", "添加子模块 %@", [path])) {
            let result = try await self.repository.addSubmodule(url: url, path: path,
                                                                 branch: self.newBranch.isEmpty ? nil : self.newBranch)
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
            return output
        }
        if ok {
            succeed(L10n.t("submodule.notice.added", "已添加子模块 %@", [path]))
            newURL = ""
            newPath = ""
            newBranch = ""
            await load()
        }
    }

    func deinitSubmodule(_ entry: SubmoduleEntry) async {
        let ok = await perform(L10n.t("submodule.action.deinit", "反初始化 %@", [entry.path])) {
            let result = try await self.repository.deinitSubmodule(path: entry.path)
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stderr
        }
        if ok { succeed(L10n.t("submodule.notice.deinit", "已反初始化（.gitmodules 里的记录保留，可随时重新初始化）")) }
        await load()
    }

    /// 在 Finder 里打开子模块目录（未初始化时提示先初始化）
    func reveal(_ entry: SubmoduleEntry) {
        let url = root.appendingPathComponent(entry.path)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            notice = Message(text: L10n.t("submodule.error.dirMissing", "子模块目录还不存在"),
                             detail: L10n.t("submodule.error.dirMissingDetail", "先点「更新全部」初始化它"),
                             isError: true)
        }
    }
}


// MARK: - 差异详情

extension SubmoduleSession {
    /// 基准一侧的来源。子模块的"差异"永远是「某个版本里记录的提交 ↔ 现在检出的提交」，
    /// 所以基准只有两种有意义的选法：索引（待提交的内容）与 HEAD（上次提交的内容）。
    enum BaseRevision: String, CaseIterable, Identifiable {
        case index
        case head

        var id: String { rawValue }
        var label: String { self == .index ? L10n.t("submodule.base.index", "索引") : "HEAD" }
        /// 直接交给 git 的版本说明：`:` 在 rev-parse 里就是索引
        var revision: String { self == .index ? ":" : "HEAD" }
    }
}

extension SubmoduleSession {
    func select(_ path: String) {
        guard selectedPath != path else { return }
        selectedPath = path
        Task { await loadDiff() }
    }

    /// 重新拉一次差异详情。期间用户切走或换了基准，结果直接丢弃，避免串行覆盖。
    func loadDiff() async {
        guard let path = selectedPath else {
            diff = nil
            return
        }
        isLoadingDiff = true
        defer { isLoadingDiff = false }
        let revision = baseRevision.revision
        let result = await repository.submoduleDiff(path: path, from: revision, to: nil)
        guard selectedPath == path, baseRevision.revision == revision else { return }
        diff = result
    }

    /// 把子模块检出到索引里记录的提交（等价于 `git submodule update -- <path>`）
    func updateToRecorded() async {
        guard let path = selectedPath else { return }
        let ok = await perform(L10n.t("submodule.action.updateToIndex", "把 %@ 更新到索引记录的提交", [path])) {
            let result = try await self.repository.runRawGit(
                ["submodule", "update", "--init", "--", path], timeout: 900)
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
            return output
        }
        if ok {
            succeed(L10n.t("submodule.notice.updatedToIndex", "已把 %@ 更新到索引记录的提交", [path]))
            await loadDiff()
        }
    }

    func copy(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        notice = Message(text: L10n.t("submodule.notice.copied", "已复制%@", [label]), detail: text)
    }
}

struct SubmoduleView: View {
    @ObservedObject var session: SubmoduleSession

    var body: some View {
        DialogScaffold(icon: "shippingbox",
                       title: L10n.t("submodule.title", "子模块 — %@", [session.root.lastPathComponent]),
                       subtitle: L10n.t("submodule.subtitle", "%d 个", [session.submodules.count])) {
            VStack(spacing: 0) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                addBar
                Divider()
                if session.submodules.isEmpty {
                    EmptyHint(icon: "shippingbox",
                              text: L10n.t("submodule.empty.none", "没有子模块"),
                              detail: L10n.t("submodule.empty.noneDetail",
                                             "子模块把一个 git 仓库嵌在另一个仓库的子目录里"))
                } else {
                    HSplitView {
                        list.frame(minWidth: 240, idealWidth: 300, maxWidth: 420)
                        detail.frame(minWidth: 420)
                    }
                }
                Divider()
                console
            }
        } footer: {
            if session.busy { ProgressView().controlSize(.small) }
            Spacer()
            Button(L10n.t("submodule.button.deinit", "反初始化")) {
                if let entry = session.selected { Task { await session.deinitSubmodule(entry) } }
            }
            .disabled(session.selected == nil)
            Button(L10n.t("submodule.button.sync", "同步 URL")) { Task { await session.syncAll() } }
                .disabled(session.submodules.isEmpty)
            Button(L10n.t("submodule.button.updateAll", "更新全部")) { Task { await session.updateAll() } }
                .disabled(session.submodules.isEmpty)
            Button(L10n.t("common.close", "关闭")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 900, minHeight: 600)
        .task {
            await session.load()
            if session.selectedPath == nil { session.select(session.submodules.first?.path ?? "") }
        }
        .onChange(of: session.baseRevision) { _, _ in
            Task { await session.loadDiff() }
        }
    }

    private var addBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle")
                    .font(TGType.font(11))
                    .foregroundStyle(.secondary)
                TextField(L10n.t("submodule.placeholder.url", "仓库地址（URL 或本地路径）"), text: $session.newURL)
                    .textFieldStyle(.roundedBorder)
                TextField(L10n.t("submodule.placeholder.path", "放到哪个子目录"), text: $session.newPath)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 140)
                TextField(L10n.t("submodule.placeholder.branch", "分支（可选）"), text: $session.newBranch)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
                Button(L10n.t("verb.add", "添加")) { Task { await session.add() } }
                    .disabled(session.newURL.trimmingCharacters(in: .whitespaces).isEmpty || session.busy)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(session.submodules) { entry in
                    row(entry)
                    Divider().opacity(0.3)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func row(_ entry: SubmoduleEntry) -> some View {
        let isSelected = session.selectedPath == entry.path
        let tint: Color = entry.state == " " ? .green : entry.state == "U" ? .red : .orange
        return HStack(spacing: 8) {
            Image(systemName: "shippingbox.fill")
                .font(TGType.font(10))
                .foregroundStyle(tint)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.path)
                    .font(TGType.font(11.5, weight: isSelected ? .semibold : .regular))
                HStack(spacing: 6) {
                    Text(entry.hash)
                        .font(TGType.font(9, design: .monospaced))
                    Text(entry.stateLabel)
                        .font(TGType.font(9))
                        .foregroundStyle(tint)
                    if !entry.describe.isEmpty {
                        Text(entry.describe).font(TGType.font(9))
                    }
                }
                .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { session.select(entry.path) }
        .onTapGesture(count: 2) { session.reveal(entry) }
        .contextMenu {
            Button(L10n.t("workbench.action.reveal", "在 Finder 中打开")) { session.reveal(entry) }
            Button(L10n.t("submodule.menu.copyPath", "复制路径")) {
                session.copy(entry.path, label: L10n.t("submodule.copyLabel.path", "路径"))
            }
            Button(L10n.t("submodule.menu.copyCommit", "复制提交")) {
                session.copy(entry.hash, label: L10n.t("submodule.copyLabel.commit", "提交 hash"))
            }
            Divider()
            Button(L10n.t("submodule.menu.deinit", "反初始化…")) { Task { await session.deinitSubmodule(entry) } }
        }
    }

    // MARK: - 差异详情面板

    private var detail: some View {
        VStack(alignment: .leading, spacing: 0) {
            detailHeader
            Divider()
            if session.selectedPath == nil {
                EmptyHint(icon: "arrow.left.arrow.right",
                          text: L10n.t("submodule.detail.empty", "选一个子模块"),
                          detail: L10n.t("submodule.detail.emptyDetail", "左边点一下子模块，这里显示它两侧提交的差异"))
            } else if let diff = session.diff {
                detailBody(diff)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var detailHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.left.arrow.right")
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
            Text(session.selectedPath ?? L10n.t("submodule.detail.header", "差异详情"))
                .font(TGType.font(11, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            if let diff = session.diff, diff.isDirty {
                Label(L10n.t("submodule.detail.dirty", "工作区有改动"), systemImage: "pencil.circle.fill")
                    .font(TGType.font(9))
                    .foregroundStyle(.orange)
                    .help(L10n.t("submodule.detail.dirtyHelp", "子模块自己的工作区里有未提交的改动，这部分差异不属于主仓库"))
            }
            Spacer()
            Picker("", selection: $session.baseRevision) {
                ForEach(SubmoduleSession.BaseRevision.allCases) { revision in
                    Text(L10n.t("submodule.baseFormat", "基准：%@", [revision.label])).tag(revision)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 150)
            .disabled(session.selectedPath == nil)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func detailBody(_ diff: SubmoduleDiff) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 8) {
                    commitCard(title: L10n.t("submodule.detail.baseTitle", "基准 · %@", [diff.fromLabel]),
                               commit: diff.from,
                               emptyText: L10n.t("submodule.detail.emptySide", "这一侧还没有子模块"),
                               tint: .orange)
                    Image(systemName: "arrow.right")
                        .font(TGType.font(11))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 40)
                    commitCard(title: L10n.t("submodule.detail.currentTitle", "当前 · %@", [diff.toLabel]),
                               commit: diff.to,
                               emptyText: L10n.t("submodule.detail.deleted", "子模块已删除"),
                               tint: .green)
                }

                HStack(spacing: 8) {
                    Text(diff.summary)
                        .font(TGType.font(10.5, weight: .semibold))
                        .foregroundStyle(changeTint(diff.kind))
                    if let from = diff.from, let to = diff.to, from.hash != to.hash {
                        Text("\(from.shortHash) → \(to.shortHash)")
                            .font(TGType.font(9.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                    }
                    Spacer()
                }

                HStack(spacing: 8) {
                    Button(L10n.t("submodule.button.copyBoth", "复制两侧 hash")) {
                        let none = L10n.t("submodule.detail.none", "（无）")
                        let text = "\(diff.from?.hash ?? none) \(diff.to?.hash ?? none)"
                        session.copy(text, label: L10n.t("submodule.copyLabel.both", "两侧 hash"))
                    }
                    .disabled(diff.from == nil && diff.to == nil)
                    Button(L10n.t("submodule.button.updateToIndex", "更新到索引记录的提交")) { Task { await session.updateToRecorded() } }
                        .disabled(session.busy || diff.kind == .sameCommit || diff.kind == .deletedSubmodule)
                        .help(L10n.t("submodule.help.update", "相当于 git submodule update -- 路径"))
                    if let entry = session.selected {
                        Button(L10n.t("workbench.action.reveal", "在 Finder 中打开")) { session.reveal(entry) }
                    }
                    Spacer()
                }
                .controlSize(.small)

                if !(diff.from?.isAvailable ?? true) || !(diff.to?.isAvailable ?? true) {
                    Text(L10n.t("submodule.detail.commitsMissing", "子模块里还没有这些提交，说明它没初始化或没同步。先点「更新全部」，再回来看具体提交信息。"))
                        .font(TGType.font(9.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
        }
    }

    private func commitCard(title: String,
                            commit: SubmoduleCommit?,
                            emptyText: String,
                            tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(TGType.font(9, weight: .semibold))
                .foregroundStyle(tint)
            if let commit {
                Text(commit.hash)
                    .font(TGType.font(9.5, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(commit.displayTitle)
                    .font(TGType.font(10))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    if !commit.author.isEmpty {
                        Text(commit.author).font(TGType.font(9))
                    }
                    if let date = commit.date {
                        Text(DateFormat.relative(date)).font(TGType.font(9))
                    }
                    if !commit.describeLabel.isEmpty {
                        Text(commit.describeLabel)
                            .font(TGType.font(9))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(tint.opacity(0.14)))
                    }
                }
                .foregroundStyle(.tertiary)
            } else {
                Text(emptyText)
                    .font(TGType.font(10))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.16)))
    }

    private func changeTint(_ kind: SubmoduleChangeKind) -> Color {
        switch kind {
        case .sameCommit: return .secondary
        case .fastForward, .newSubmodule, .newerCommit: return .green
        case .rewind, .olderCommit, .deletedSubmodule: return .orange
        case .diverged, .unknown: return .purple
        }
    }

    private var console: some View {
        Group {
            if session.output.isEmpty {
                EmptyView()
            } else {
                CommandConsole(lines: session.output, height: 96)
                    .padding(10)
            }
        }
    }
}
