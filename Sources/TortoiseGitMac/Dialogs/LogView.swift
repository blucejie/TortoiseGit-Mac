import SwiftUI
import TGitCore
import TGitKit

/// 日志窗口的视图模型：分页拉取提交、选中后取文件列表与补丁。
@MainActor
final class LogSession: ObservableObject {
    let root: URL
    private let repository: GitRepository

    @Published private(set) var commits: [CommitEntry] = []
    @Published private(set) var hasMore = false
    @Published var selectedHash: String?
    @Published private(set) var changes: [CommitFileChange] = []
    @Published var selectedPath: String?
    @Published private(set) var diff: UnifiedDiff = .empty
    @Published private(set) var isLoading = false
    @Published private(set) var errorText: String?
    /// 拣选 / 反转 / 合并 / 变基停在中间时不为 nil（值为「拣选」「变基」这类中文名）
    @Published private(set) var interruptedOperation: String?
    @Published var filter = ""
    @Published var pathFilter: String?
    let mergeState = DiffMergeState()
    private var lastGitArguments: [String] = []
    private var lastSelectedFile: CommitFileChange?

    // MARK: 对比模式（对齐 TortoiseGit 的 Compare revisions）

    /// 对比副选；nil = 非对比模式。主选仍是 selectedHash。
    @Published private(set) var comparisonHash: String?
    /// 对比区间的全量 diff（文件列表来源，选中文件时从内存切片）
    @Published private(set) var compareDiff: UnifiedDiff = .empty

    var isComparing: Bool { comparisonHash != nil }

    /// 对比区间：日志列表从新到旧，索引大的为 older
    var comparisonRange: (older: String, newer: String)? {
        guard let a = selectedHash, let b = comparisonHash,
              let ia = commits.firstIndex(where: { $0.hash == a }),
              let ib = commits.firstIndex(where: { $0.hash == b }) else { return nil }
        return ia > ib ? (a, b) : (b, a)
    }

    // MARK: 操作反馈（对齐 TortoiseGit 的 reset/revert/checkout）

    typealias Notice = RepoSession.Notice
    let actions = ActionSession()
    @Published var notice: Notice?

    private var pageSize: Int { AppPreferences.logPageSize }
    private var loadTask: Task<Void, Never>?

    /// `operationInProgress()` 返回的是 TGitKit 的中文代号（合并/拣选/还原提交/变基），
    /// 比对仍用原值；显示时映射成本地化名。
    static func displayName(forOperation operation: String) -> String {
        switch operation {
        case "拣选": return L10n.t("log.operation.cherryPick", "拣选")
        case "还原提交": return L10n.t("log.operation.revert", "还原提交")
        case "合并": return L10n.t("log.operation.merge", "合并")
        case "变基": return L10n.t("log.operation.rebase", "变基")
        default: return operation
        }
    }

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
        // 二进制文件要另外读两侧原始内容（见 `DiffMergeState.reloadBinary`）
        mergeState.binaryRepository = repository
    }

    var visibleCommits: [CommitEntry] {
        let keyword = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !keyword.isEmpty else { return commits }
        return commits.filter {
            $0.subject.lowercased().contains(keyword)
                || $0.authorName.lowercased().contains(keyword)
                || $0.hash.hasPrefix(keyword)
                || $0.refs.contains { $0.lowercased().contains(keyword) }
        }
    }

    var selectedCommit: CommitEntry? {
        commits.first { $0.hash == selectedHash }
    }

    func reload() async {
        isLoading = true
        errorText = nil
        do {
            let page = try await repository.log(limit: pageSize, skip: 0, path: pathFilter)
            commits = page.commits
            hasMore = page.hasMore
            if let first = commits.first, selectedHash == nil, comparisonHash == nil {
                await select(commit: first)
            }
        } catch {
            errorText = String(describing: error)
        }
        // 拣选 / 反转冲突后会停在 CHERRY_PICK_HEAD / REVERT_HEAD，必须让用户知道
        // 当前操作没结束，否则下一次提交会把别人的改动一起卷进来。
        interruptedOperation = await repository.operationInProgress()
        isLoading = false
    }

    /// 解决冲突后继续被打断的拣选 / 反转
    func continueInterruptedOperation() async -> Bool {
        guard let operation = interruptedOperation else { return false }
        let ok = await actions.run(L10n.t("log.action.continue", "继续%@", [Self.displayName(forOperation: operation)])) {
            let r = try await self.continueCommand(for: operation)
            guard r.exitCode == 0 else { throw GitError.nonZeroExit(r.exitCode, r.stderr) }
            return r.stdoutText + r.stderr
        }
        if ok {
            notice = Notice(level: .success, text: L10n.t("log.notice.continueDone", "已继续并完成%@", [Self.displayName(forOperation: operation)]), detail: nil)
            await reload()
        } else {
            let conflicts = await repository.unmergedPaths()
            notice = Notice(level: conflicts.isEmpty ? .failure : .warning,
                            text: conflicts.isEmpty ? L10n.t("log.notice.continueFailed", "继续%@失败", [Self.displayName(forOperation: operation)]) : L10n.t("log.notice.conflictsRemain", "还有文件没解决冲突"),
                            detail: conflicts.isEmpty ? actions.errorText
                                   : conflicts.joined(separator: "\n"))
        }
        return ok
    }

    /// 放弃被打断的拣选 / 反转，回到操作前的状态
    func abortInterruptedOperation() async -> Bool {
        guard let operation = interruptedOperation else { return false }
        let ok = await actions.run(L10n.t("log.action.abort", "中止%@", [Self.displayName(forOperation: operation)])) {
            let r = try await self.abortCommand(for: operation)
            guard r.exitCode == 0 else { throw GitError.nonZeroExit(r.exitCode, r.stderr) }
            return r.stdoutText + r.stderr
        }
        if ok {
            notice = Notice(level: .info, text: L10n.t("log.notice.abortDone", "已中止%@", [Self.displayName(forOperation: operation)]), detail: L10n.t("log.notice.abortDetail", "工作区回到操作前的状态。"))
            await reload()
        } else {
            notice = Notice(level: .failure, text: L10n.t("log.notice.abortFailed", "中止%@失败", [Self.displayName(forOperation: operation)]), detail: actions.errorText)
        }
        return ok
    }

    private func continueCommand(for operation: String) async throws -> GitResult {
        switch operation {
        case "拣选": return try await repository.cherryPickContinue()
        case "还原提交": return try await repository.revertContinue()
        default: throw GitError.launchFailed("日志窗口不支持继续\(operation)，请到对应窗口处理")
        }
    }

    private func abortCommand(for operation: String) async throws -> GitResult {
        switch operation {
        case "拣选": return try await repository.cherryPickAbort()
        case "还原提交": return try await repository.revertAbort()
        default: throw GitError.launchFailed("日志窗口不支持中止\(operation)，请到对应窗口处理")
        }
    }

    func loadMoreIfNeeded(current: CommitEntry) async {
        guard hasMore, !isLoading else { return }
        // 距离末尾 20 条时预取下一页
        guard let index = commits.firstIndex(where: { $0.hash == current.hash }),
              index >= commits.count - 20 else { return }
        isLoading = true
        do {
            let page = try await repository.log(limit: pageSize, skip: commits.count, path: pathFilter)
            let known = Set(commits.map(\.hash))
            commits.append(contentsOf: page.commits.filter { !known.contains($0.hash) })
            hasMore = page.hasMore
        } catch {
            errorText = String(describing: error)
        }
        isLoading = false
    }

    func select(commit: CommitEntry) async {
        // 对比模式下普通点击只换主选（对比区间随之更新），不退出对比；
        // 退出对比只能通过：⌘ 再点副选 / 对比横幅的退出按钮 / 右键菜单。
        // （部分鼠标合成事件会绕过 CmdClickMonitor 直达 SwiftUI tap，
        //   如果在这里退出对比，⌘ 点击会被普通选中覆盖掉。）
        guard selectedHash != commit.hash else { return }
        selectedHash = commit.hash
        changes = []
        diff = .empty
        selectedPath = nil
        if isComparing {
            // 点到对比副选自己 → 等价于退出对比并选中它
            if commit.hash == comparisonHash {
                await exitComparison()
                return
            }
            await loadComparison()
            return
        }
        do {
            let files = try await repository.files(inCommit: commit.hash)
            changes = files
            if let first = files.first {
                await select(file: first, in: commit.hash)
            }
        } catch {
            errorText = String(describing: error)
        }
    }

    // MARK: - 对比模式

    /// ⌘ 点击（或右键菜单）：进入/切换/退出对比
    func toggleComparison(with commit: CommitEntry) async {
        let plan = CommitComparison.plan(comparisonHash: comparisonHash,
                                         selectedHash: selectedHash,
                                         target: commit.hash)
        ClickDiag.write("toggleComparison target=\(commit.hash.prefix(8)) selected=\(selectedHash?.prefix(8) ?? "nil") comparison=\(comparisonHash?.prefix(8) ?? "nil") plan=\(plan)")
        switch plan {
        case .exit:
            await exitComparison()
        case .alreadyPrimary:
            notice = Notice(level: .info,
                            text: "当前提交是对比的基准版本",
                            detail: "按住 ⌘ 点击另一个提交开始对比。")
        case .becomePrimary:
            // 此刻 comparisonHash == nil，select 不会误触 exitComparison
            await select(commit: commit)
            notice = Notice(level: .info,
                            text: "已选 \(commit.shortHash) 为对比基准",
                            detail: "再按住 ⌘ 点击另一个提交开始对比。")
        case .becomeSecondary:
            comparisonHash = commit.hash
            selectedPath = nil
            diff = .empty
            await loadComparison()
        }
    }

    func exitComparison() async {
        comparisonHash = nil
        compareDiff = .empty
        // 恢复单提交视图
        if let hash = selectedHash {
            if let file = lastSelectedFile {
                await select(file: file, in: hash)
            } else {
                diff = .empty
                mergeState.bindAndKeep(.empty)
            }
        }
    }

    private func loadComparison() async {
        guard let range = comparisonRange else { return }
        do {
            let result = try await repository.diff(mode: .range(range.older, range.newer),
                                                   options: mergeState.options,
                                                   contextLines: GitRepository.fullContextLines)
            compareDiff = result
            // 二进制文件按同一对提交逐字节比较
            mergeState.binaryContext = .diffMode(.range(range.older, range.newer))
            lastGitArguments = mergeState.options.gitArguments
        } catch {
            errorText = String(describing: error)
        }
    }

    /// 对比模式下选中文件：从 compareDiff 内存切片绑定，零二次 git 调用
    func selectComparedFile(_ file: FileDiff) {
        selectedPath = file.displayPath
        let single = UnifiedDiff(files: [file], rawText: "", duration: compareDiff.duration)
        diff = single
        if let range = comparisonRange {
            mergeState.binaryContext = .diffMode(.range(range.older, range.newer))
        }
        mergeState.bindAndKeep(single)
    }

    func select(file: CommitFileChange, in hash: String) async {
        selectedPath = file.path
        lastSelectedFile = file
        loadTask?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await repository.diff(mode: .commitFile(hash, file.path),
                                                       options: mergeState.options,
                                                       contextLines: GitRepository.fullContextLines)
                guard !Task.isCancelled else { return }
                diff = result
                mergeState.binaryContext = .diffMode(.commitFile(hash, file.path))
                mergeState.bindAndKeep(result)
                lastGitArguments = mergeState.options.gitArguments
            } catch {
                guard !Task.isCancelled else { return }
                diff = .empty
                mergeState.bindAndKeep(.empty)
                errorText = String(describing: error)
            }
        }
        loadTask = task
    }

    /// 工具栏选项变化：git 参数变了就重新加载，否则只重算词级高亮。
    func optionsChanged(_ options: DiffOptions) {
        guard options.gitArguments != lastGitArguments else {
            mergeState.rebindInline()
            return
        }
        if isComparing {
            Task { await loadComparison() }
        } else if let hash = selectedHash, let file = lastSelectedFile {
            Task { await select(file: file, in: hash) }
        }
    }

    // MARK: - 操作（重置 / 反转 / 检出 / 恢复文件）

    /// 重置分支到某提交（对齐 TortoiseGit "Reset to this revision"）
    func resetBranch(to commit: CommitEntry, mode: GitRepository.GitResetMode) async -> Bool {
        let ok = await actions.run(L10n.t("log.action.reset", "重置到 %@（%@）", [commit.shortHash, mode.label])) {
            let r = try await self.repository.reset(reference: commit.hash, mode: mode)
            guard r.exitCode == 0 else { throw GitError.nonZeroExit(r.exitCode, r.stderr) }
            return r.stdoutText + r.stderr
        }
        if ok {
            notice = Notice(level: .success, text: L10n.t("log.notice.resetDone", "已重置到 %@", [commit.shortHash]), detail: nil)
            await reload()
            await clearStaleSelection()
        } else {
            notice = Notice(level: .failure, text: L10n.t("log.notice.resetFailed", "重置失败"), detail: actions.errorText)
        }
        return ok
    }

    /// 反转提交：git revert --no-commit，反向改动进暂存区不自动提交
    /// （对齐 TortoiseGit "Revert changes by this commit"）
    func revertCommit(_ commit: CommitEntry) async -> Bool {
        let ok = await actions.run(L10n.t("log.action.revert", "反转提交 %@", [commit.shortHash])) {
            let r = try await self.repository.revertCommitNoCommit(hash: commit.hash)
            guard r.exitCode == 0 else { throw GitError.nonZeroExit(r.exitCode, r.stderr) }
            return r.stdoutText + r.stderr
        }
        if ok {
            notice = Notice(level: .success, text: L10n.t("log.notice.revertDone", "反向改动已应用到暂存区"),
                            detail: L10n.t("log.notice.revertDoneDetail", "请到提交窗口确认并提交。"))
        } else {
            let conflicts = await repository.unmergedPaths()
            if !conflicts.isEmpty {
                notice = Notice(level: .warning,
                                text: L10n.t("log.notice.revertConflict", "反转提交有冲突，反向改动已部分应用"),
                                detail: conflicts.joined(separator: "\n")
                                    + "\n" + L10n.t("log.notice.revertConflictDetail", "解决冲突后到提交窗口确认；要取消可执行 git revert --abort"))
            } else {
                notice = Notice(level: .failure, text: L10n.t("log.notice.revertFailed", "反转提交失败"), detail: actions.errorText)
            }
        }
        return ok
    }

    /// 检出某提交（分离 HEAD）
    func checkoutCommit(_ commit: CommitEntry) async -> Bool {
        let ok = await actions.run(L10n.t("log.action.checkout", "检出 %@", [commit.shortHash])) {
            let r = try await self.repository.checkout(reference: commit.hash)
            guard r.exitCode == 0 else { throw GitError.nonZeroExit(r.exitCode, r.stderr) }
            return r.stdoutText + r.stderr
        }
        if ok {
            notice = Notice(level: .info, text: L10n.t("log.notice.checkoutDone", "已检出 %@（分离 HEAD）", [commit.shortHash]),
                            detail: L10n.t("log.notice.detachedDetail", "之后提交不会移动任何分支。"))
            await reload()
        } else {
            notice = Notice(level: .failure, text: L10n.t("log.notice.checkoutFailed", "检出失败"), detail: actions.errorText)
        }
        return ok
    }

    /// 拣选提交到当前分支：`git cherry-pick` 成功即产生一个新提交，
    /// 提交信息沿用原提交（与 TortoiseGit 的 Cherry-pick this commit 一致）。
    func cherryPick(_ commit: CommitEntry) async -> Bool {
        let ok = await actions.run(L10n.t("log.action.cherryPick", "拣选 %@ 到当前分支", [commit.shortHash])) {
            let r = try await self.repository.cherryPick(commit.hash)
            guard r.exitCode == 0 else { throw GitError.nonZeroExit(r.exitCode, r.stderr) }
            return r.stdoutText + r.stderr
        }
        if ok {
            notice = Notice(level: .success, text: L10n.t("log.notice.cherryPickDone", "已把 %@ 拣选到当前分支", [commit.shortHash]),
                            detail: commit.subject)
            await reload()
        } else {
            // 冲突时 git 留在 CHERRY_PICK_HEAD 状态：必须告诉用户怎么收尾，
            // 否则下一次提交会把别人的改动一起卷进来。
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

    /// 在某个提交上创建分支（可选创建后切换过去）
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
            await reload()
        } else {
            notice = Notice(level: .failure, text: L10n.t("log.notice.branchFailed", "创建分支失败"), detail: actions.errorText)
        }
        return ok
    }

    /// 在某个提交上打标签；`message` 为空时创建轻量标签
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
            await reload()
        } else {
            notice = Notice(level: .failure, text: L10n.t("log.notice.tagFailed", "创建标签失败"), detail: actions.errorText)
        }
        return ok
    }

    /// 改写某条提交的信息。
    ///
    /// 最新提交走 amend（不动其它提交）；历史提交只能 rebase，
    /// 会重写它之后所有提交的提交号——这一点必须在确认框里说清楚。
    func editMessage(of commit: CommitEntry, to message: String) async -> Bool {
        let ok = await actions.run(L10n.t("log.action.reword", "改写 %@ 的提交信息", [commit.shortHash])) {
            let r = try await self.repository.rewordCommit(hash: commit.hash, message: message)
            guard r.exitCode == 0 else { throw GitError.nonZeroExit(r.exitCode, r.stderr) }
            return r.stdoutText + r.stderr
        }
        if ok {
            notice = Notice(level: .success, text: L10n.t("log.notice.rewordDone", "已改写提交信息"),
                            detail: L10n.t("log.notice.rewordDoneDetail", "提交号已变化；如果这条提交已经推送过，需要强推才能覆盖远程。"))
            await reload()
        } else {
            notice = Notice(level: .failure, text: L10n.t("log.notice.rewordFailed", "改写提交信息失败"), detail: actions.errorText)
        }
        return ok
    }

    /// 把文件恢复到某个提交的版本（同时更新暂存区与工作区）
    func restoreFile(_ path: String, from hash: String) async -> Bool {
        let name = (path as NSString).lastPathComponent
        let ok = await actions.run(L10n.t("log.action.restore", "恢复 %@ 到 %@", [name, String(hash.prefix(8))])) {
            let r = try await self.repository.restoreFile(path: path, from: hash)
            guard r.exitCode == 0 else { throw GitError.nonZeroExit(r.exitCode, r.stderr) }
            return r.stdoutText + r.stderr
        }
        if ok {
            notice = Notice(level: .success,
                            text: L10n.t("log.notice.restoreDone", "已把 %@ 恢复到 %@ 的版本", [name, String(hash.prefix(8))]),
                            detail: L10n.t("log.notice.restoreDoneDetail", "已暂存，可在提交窗口确认。"))
        } else {
            notice = Notice(level: .failure, text: L10n.t("log.notice.restoreFailed", "恢复文件失败"), detail: actions.errorText)
        }
        return ok
    }

    /// 检出前的 dirty 判定
    func isWorktreeDirty() async -> Bool {
        guard let snapshot = try? await repository.status(includeIgnored: false) else { return true }
        return !snapshot.entries.isEmpty
    }

    /// reset 后旧 selectedHash 可能已不可达，清理选择
    private func clearStaleSelection() async {
        guard let hash = selectedHash, !commits.contains(where: { $0.hash == hash }) else { return }
        selectedHash = nil
        changes = []
        diff = .empty
        selectedPath = nil
        lastSelectedFile = nil
        mergeState.bindAndKeep(.empty)
    }
}

struct LogView: View {
    @ObservedObject var session: LogSession

    @State private var pendingReset: (CommitEntry, GitRepository.GitResetMode)?
    @State private var pendingRevert: CommitEntry?
    @State private var pendingCherryPick: CommitEntry?
    @State private var pendingCheckout: CheckoutRequest?
    @State private var pendingRestore: (path: String, hash: String)?
    @State private var cmdMonitor = CmdClickMonitor()

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let notice = session.notice {
                DialogNoticeBar(level: notice.level, text: notice.text, detail: notice.detail,
                                onDismiss: { session.notice = nil })
            }
            if let operation = session.interruptedOperation {
                interruptedBanner(operation)
            }
            if session.isComparing {
                comparisonBanner
            }
            HSplitView {
                commitList
                    .frame(minWidth: 320, idealWidth: 400)
                detailPane
                    .frame(minWidth: 420)
            }
        }
        .background {
            CmdClickWindowProbe(monitor: cmdMonitor)
        }
        .onAppear {
            cmdMonitor.onCmdClick = { hash in
                ClickDiag.write("LogView onCmdClick hash=\(hash.prefix(8))")
                guard let commit = session.visibleCommits.first(where: { $0.hash == hash }) else {
                    ClickDiag.write("LogView onCmdClick hash 不在 visibleCommits 中")
                    return
                }
                Task { await session.toggleComparison(with: commit) }
            }
        }
        .frame(minWidth: 980, minHeight: 600)
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await session.reload() }
        .alert(L10n.t("log.alert.resetTitle", "重置分支？"), isPresented: Binding(
            get: { pendingReset != nil },
            set: { if !$0 { pendingReset = nil } }
        ), presenting: pendingReset) { commit, mode in
            Button(L10n.t("common.cancel", "取消"), role: .cancel) { pendingReset = nil }
            Button(L10n.t("log.alert.resetButton", "重置"), role: .destructive) {
                pendingReset = nil
                Task { _ = await session.resetBranch(to: commit, mode: mode) }
            }
        } message: { commit, mode in
            Text(mode == .hard
                 ? L10n.t("log.alert.resetHard", "把当前分支重置到 %@ 并永久丢弃所有未提交改动（含暂存区）。\n丢弃的改动内容无法通过引用日志找回。建议先备份到新分支。", [commit.shortHash])
                 : L10n.t("log.alert.resetSoft", "把当前分支重置到 %@（%@）。\n这一步可以用引用日志撤销，但工作区的改动可能丢失。", [commit.shortHash, mode.label]))
        }
        .alert(L10n.t("log.alert.revertTitle", "反转此提交？"), isPresented: Binding(
            get: { pendingRevert != nil },
            set: { if !$0 { pendingRevert = nil } }
        ), presenting: pendingRevert) { commit in
            Button(L10n.t("common.cancel", "取消"), role: .cancel) { pendingRevert = nil }
            Button(L10n.t("log.alert.revertButton", "反转"), role: .destructive) {
                pendingRevert = nil
                Task { _ = await session.revertCommit(commit) }
            }
        } message: { commit in
            Text(L10n.t("log.alert.revertMessage", "把 %@（%@）的反向改动应用到暂存区和工作区，不会自动提交。\n之后请在提交窗口确认。若有冲突会在日志窗口提示。", [commit.shortHash, commit.subject]))
        }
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
            Text(L10n.t("log.alert.cherryPickMessage", "把 %@（%@）的改动应用到当前分支，并立即产生一个新提交。\n有冲突时会停下来，需要先解决冲突；要放弃可以再拣选一次失败后用 git cherry-pick --abort。", [commit.shortHash, commit.subject]))
        }
        .alert(L10n.t("log.alert.checkoutTitle", "检出此版本？"), isPresented: Binding(
            get: { pendingCheckout != nil },
            set: { if !$0 { pendingCheckout = nil } }
        ), presenting: pendingCheckout) { request in            Button(L10n.t("common.cancel", "取消"), role: .cancel) { pendingCheckout = nil }
            Button(L10n.t("log.alert.checkoutButton", "检出"), role: .destructive) {
                pendingCheckout = nil
                Task { _ = await session.checkoutCommit(request.commit) }
            }
        } message: { request in
            Text(request.isDirty
                 ? L10n.t("log.alert.checkoutDirty", "工作区有未提交改动。切换到 %@（分离 HEAD）会尝试携带改动，失败则拒绝切换。建议先提交或储藏。", [request.commit.shortHash])
                 : L10n.t("log.alert.checkoutClean", "将切换到 %@ 的分离 HEAD。之后提交不会移动任何分支。", [request.commit.shortHash]))
        }
        .alert(L10n.t("log.alert.restoreTitle", "恢复文件？"), isPresented: Binding(
            get: { pendingRestore != nil },
            set: { if !$0 { pendingRestore = nil } }
        ), presenting: pendingRestore) { target in
            Button(L10n.t("common.cancel", "取消"), role: .cancel) { pendingRestore = nil }
            Button(L10n.t("log.alert.restoreButton", "恢复"), role: .destructive) {
                pendingRestore = nil
                Task { _ = await session.restoreFile(target.path, from: target.hash) }
            }
        } message: { target in
            Text(L10n.t("log.alert.restoreMessage", "「%@」将被覆盖为 %@ 的版本（同时更新暂存区与工作区），\n当前对该文件的未提交改动会丢失。", [target.path, String(target.hash.prefix(8))]))
        }
    }

    /// 拣选 / 反转停在冲突里时的收尾横幅。
    /// 只对日志窗口自己发起的两种操作给按钮；合并、变基有各自的窗口。
    @ViewBuilder
    private func interruptedBanner(_ operation: String) -> some View {
        let handled = operation == "拣选" || operation == "还原提交"
        let shown = LogSession.displayName(forOperation: operation)
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(TGType.font(11))
                .foregroundStyle(.orange)
            Text(L10n.t("log.banner.interrupted", "%@ 还没完成", [shown]))
                .font(TGType.font(11, weight: .semibold))
            if handled {
                Text(L10n.t("log.banner.interruptedHint", "冲突解决后点「继续」，或「中止」回到操作前的状态"))
                    .font(TGType.font(10))
                    .foregroundStyle(.secondary)
            } else {
                Text(L10n.t("log.banner.gotoWindow", "请到对应的窗口处理"))
                    .font(TGType.font(10))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if handled {
                Button(L10n.t("log.banner.continueButton", "继续")) {
                    Task { _ = await session.continueInterruptedOperation() }
                }
                .disabled(session.actions.busy)
                Button(L10n.t("log.banner.abortButton", "中止")) {
                    Task { _ = await session.abortInterruptedOperation() }
                }
                .disabled(session.actions.busy)
                if session.actions.busy { ProgressView().controlSize(.small) }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color.orange.opacity(0.12))
    }

    /// 检出前先查 dirty 状态，用于确认文案
    private func requestCheckout(_ commit: CommitEntry) async {
        let dirty = await session.isWorktreeDirty()
        pendingCheckout = CheckoutRequest(commit: commit, isDirty: dirty)
    }

    /// 对比模式横幅：明确的模式标识 + 退出方式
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

    /// 提交行右键菜单（对齐 TortoiseGit 日志右键）
    @ViewBuilder
    private func commitContextMenu(_ commit: CommitEntry) -> some View {
        Button(L10n.t("log.menu.copyHash", "复制提交号")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(commit.hash, forType: .string)
        }
        Button(L10n.t("log.menu.copySubject", "复制提交信息")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(commit.subject, forType: .string)
        }
        Divider()
        // 对齐 TortoiseGit 日志右键的「Compare with working tree」：
        // 在提交行上是整份提交 ↔ 工作区（多文件窗口），在文件行上是单个文件。
        Button(L10n.t("log.menu.compareWorktreeCommit", "与工作区比较（此提交的所有文件）")) {
            DialogRouter.shared.openCompareWithWorktree(root: session.root,
                                                        relativePath: "",
                                                        commit: commit.hash)
        }
        Divider()
        if session.isComparing {
            // 对比态：点击的对象不是副选时可换副选 / 退出
            if session.comparisonHash != commit.hash {
                Button(L10n.t("log.menu.switchCompare", "切换对比对象")) {
                    Task { await session.toggleComparison(with: commit) }
                }
                .disabled(session.selectedHash == commit.hash)
            }
            Button(L10n.t("log.menu.exitCompare", "退出对比模式")) {
                Task { await session.exitComparison() }
            }
        } else {
            Button(L10n.t("log.menu.compareWith", "与所选版本对比")) {
                Task { await session.toggleComparison(with: commit) }
            }
            .disabled(session.selectedHash == commit.hash)
        }
        Divider()
        Button(L10n.t("log.menu.branchHere", "在此提交上创建分支…")) {
            createBranch(at: commit)
        }
        Button(L10n.t("log.menu.tagHere", "在此提交上打标签…")) {
            createTag(at: commit)
        }
        Button(L10n.t("log.menu.editMessage", "编辑提交信息…")) {
            editMessage(of: commit)
        }
        if !commit.isMerge {
            Button(L10n.t("log.menu.cherryPickHere", "拣选此提交到当前分支…")) {
                pendingCherryPick = commit
            }
        }
        Button(L10n.t("log.menu.exportHere", "导出此版本…")) {
            DialogRouter.shared.open(verb: .export, root: session.root, revision: commit.hash)
        }
        Divider()
        ForEach(GitRepository.GitResetMode.allCases, id: \.self) { mode in
            Button(L10n.t("log.menu.resetHere", "重置分支到此版本（%@）", [mode.label])) {
                pendingReset = (commit, mode)
            }
        }
        Divider()
        if !commit.isMerge {
            Button(L10n.t("log.menu.revertHere", "反转此提交（应用反向改动到工作区）")) {
                pendingRevert = commit
            }
        }
        Button(L10n.t("log.menu.checkoutHere", "检出此版本（分离 HEAD）")) {
            Task { await requestCheckout(commit) }
        }
    }

    private func createBranch(at commit: CommitEntry) {
        CommitPrompt.createBranch(at: commit) { name, checkout in
            Task { _ = await session.createBranch(named: name, at: commit, checkout: checkout) }
        }
    }

    private func createTag(at commit: CommitEntry) {
        CommitPrompt.createTag(at: commit) { name, message in
            Task { _ = await session.createTag(named: name, message: message, at: commit) }
        }
    }

    /// 改写提交信息：最新提交直接改；历史提交先确认会重写后续提交号
    private func editMessage(of commit: CommitEntry) {
        let initial = commit.body.isEmpty ? commit.subject : commit.subject + "\n\n" + commit.body
        guard let message = InputPrompt.multiline(
            title: L10n.t("log.prompt.rewordTitle", "改写 %@ 的提交信息", [commit.shortHash]),
            message: L10n.t("log.prompt.rewordMessage", "第一行是标题，之后空一行写正文。"),
            initial: initial,
            confirm: L10n.t("common.save", "保存")
        ) else { return }

        let isHead = session.commits.first?.hash == commit.hash
        if !isHead {
            let behind = session.commits.prefix { $0.hash != commit.hash }.count
            let alert = NSAlert()
            alert.messageText = L10n.t("log.alert.rewordHistoryTitle", "改写历史提交？")
            alert.informativeText = L10n.t("log.alert.rewordHistoryMessage", "这条提交不是最新提交，改写信息会把包括它在内的 %d 条提交重写成新的提交号。已经推送过的分支需要强推才能覆盖远程。", [behind + 1])
            alert.addButton(withTitle: L10n.t("log.alert.rewordButton", "改写"))
            alert.addButton(withTitle: L10n.t("common.cancel", "取消"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }

        Task { _ = await session.editMessage(of: commit, to: message) }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Button {
                Task { await session.reload() }
            } label: {
                Label(L10n.t("common.refresh", "刷新"), systemImage: "arrow.clockwise")
            }
            .disabled(session.isLoading)

            TextField(L10n.t("log.filter.placeholder", "过滤提交信息 / 作者 / 哈希"), text: $session.filter)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 260)

            if let pathFilter = session.pathFilter {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal.decrease.circle.fill")
                        .font(TGType.font(10))
                    Text((pathFilter as NSString).lastPathComponent)
                        .font(TGType.font(10.5))
                    Button {
                        session.pathFilter = nil
                        Task { await session.reload() }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(TGType.font(9))
                    }
                    .buttonStyle(.borderless)
                    .help(L10n.t("log.filter.clearPath", "清除路径过滤"))
                    .accessibilityLabel(L10n.t("log.filter.clearPath", "清除路径过滤"))
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.accentColor.opacity(0.14)))
            }

            Spacer()

            if session.isLoading {
                ProgressView().controlSize(.small)
            }
            Text(L10n.t("log.count.commits", "%d 个提交", [session.commits.count]))
                .font(TGType.font(10.5))
                .foregroundStyle(.secondary)
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private var commitList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if let errorText = session.errorText, session.commits.isEmpty {
                    EmptyStateView(text: L10n.t("log.error.loadFailed", "读取日志失败"),
                                   systemImage: "exclamationmark.triangle",
                                   detail: errorText)
                        .frame(height: 200)
                }
                ForEach(session.visibleCommits) { commit in
                    CommitRow(commit: commit,
                              isSelected: session.selectedHash == commit.hash,
                              isComparisonSelected: session.comparisonHash == commit.hash,
                              isMergeChild: commit.isMerge)
                        .contentShape(Rectangle())
                        // ⌘ 点击由 CmdClickMonitor 在事件分发前截获（SwiftUI 手势层
                        // 会吞掉带修饰键的 tap，行内 NSViewRepresentable 收不到）。
                        // 普通点击走 onTapGesture。
                        .onTapGesture {
                            Task { await session.select(commit: commit) }
                        }
                        .contextMenu {
                            commitContextMenu(commit)
                        }
                        .background {
                            CmdClickFrameReader(hash: commit.hash, monitor: cmdMonitor)
                        }
                        .task {
                            await session.loadMoreIfNeeded(current: commit)
                        }
                    Divider().opacity(0.4)
                }
                if session.hasMore {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(L10n.t("log.loading.more", "载入更多…")).font(TGType.font(10.5)).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 10)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var detailPane: some View {
        VSplitView {
            commitInfo
                .frame(minHeight: 110, idealHeight: 150)
            HSplitView {
                changedFiles
                    .frame(minWidth: 200, idealWidth: 240)
                EmbeddedMergeDiffView(state: session.mergeState,
                                      emptyText: session.selectedPath == nil ? L10n.t("log.empty.selectFile", "选择文件查看补丁") : L10n.t("log.empty.noDiff", "没有可显示的差异"),
                                      onChange: { session.optionsChanged($0) })
                    .frame(minWidth: 280)
            }
        }
    }

    @ViewBuilder
    private var commitInfo: some View {
        if let commit = session.selectedCommit {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: commit.isMerge ? "arrow.triangle.merge" : "circle.fill")
                        .font(TGType.font(commit.isMerge ? 11 : 7))
                        .foregroundStyle(commit.isMerge ? Palette.mergedText : .secondary)
                        .padding(.top, 3)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(commit.subject)
                            .font(TGType.font(13, weight: .semibold))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)

                        if !commit.body.isEmpty {
                            Text(commit.body)
                                .font(TGType.font(11))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .lineLimit(6)
                        }
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: 10) {
                    Label(commit.authorName, systemImage: "person")
                    Label(DateFormat.absolute(commit.authorDate), systemImage: "clock")
                    Label(commit.displayHash, systemImage: "number")
                    if commit.parents.count > 1 {
                        Label(L10n.t("log.info.mergeParents", "合并 %d 个父提交", [commit.parents.count]), systemImage: "arrow.triangle.branch")
                    }
                    Spacer()
                }
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
                .labelStyle(.titleAndIcon)

                if !commit.refs.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(commit.refs, id: \.self) { ref in
                            Text(ref)
                                .font(TGType.font(9.5, weight: .medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(refColor(ref).opacity(0.16)))
                                .foregroundStyle(refColor(ref))
                        }
                        Spacer()
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .windowBackgroundColor))
        } else {
            EmptyStateView(text: L10n.t("log.empty.noCommit", "未选择提交"), systemImage: "clock")
        }
    }

    private var changedFiles: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                Text(session.isComparing ? L10n.t("log.files.comparing", "对比变更") : L10n.t("log.files.changed", "变更文件"))
                    .font(TGType.font(10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                if session.isComparing {
                    if let range = session.comparisonRange {
                        Text("\(String(range.older.prefix(8))) ↔ \(String(range.newer.prefix(8)))")
                            .font(TGType.font(9.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                    Text("(\(session.compareDiff.files.count))")
                        .font(TGType.font(10))
                        .foregroundStyle(.tertiary)
                } else {
                    Text("(\(session.changes.count))")
                        .font(TGType.font(10))
                        .foregroundStyle(.tertiary)
                }
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            Divider()

            ScrollView {
                LazyVStack(spacing: 0) {
                    if session.isComparing {
                        ForEach(session.compareDiff.files) { file in
                            comparedFileRow(file)
                        }
                    } else {
                        ForEach(session.changes) { change in
                            changedFileRow(change)
                        }
                    }
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
    }

    /// 单提交模式的文件行
    private func changedFileRow(_ change: CommitFileChange) -> some View {
        HStack(spacing: 6) {
            Text(badgeLetter(change.change))
                .font(TGType.font(9.5, weight: .bold, design: .monospaced))
                .foregroundStyle(badgeColor(change.change))
                .frame(width: 12)
            Text((change.path as NSString).lastPathComponent)
                .font(TGType.font(11))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(session.selectedPath == change.path
                    ? Color.accentColor.opacity(0.16) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            if let hash = session.selectedHash {
                Task { await session.select(file: change, in: hash) }
            }
        }
        .help(change.path)
        .contextMenu {
            if let hash = session.selectedHash {
                Button(L10n.t("log.menu.compareWorktree", "与工作区比较")) {
                    DialogRouter.shared.openCompareWithWorktree(root: session.root,
                                                                relativePath: change.path,
                                                                commit: hash)
                }
                .disabled(change.change == .deleted)
                Button(L10n.t("log.menu.restoreFile", "把此文件恢复到选中提交的版本")) {
                    pendingRestore = (change.path, hash)
                }
            }
            Button(L10n.t("workbench.copyPath", "拷贝路径")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(change.path, forType: .string)
            }
        }
    }

    /// 对比模式的文件行：状态徽标 + 文件名 + +N/−N
    private func comparedFileRow(_ file: FileDiff) -> some View {
        HStack(spacing: 6) {
            Text(badgeLetter(for: file))
                .font(TGType.font(9.5, weight: .bold, design: .monospaced))
                .foregroundStyle(badgeColor(for: file))
                .frame(width: 12)
            Text((file.displayPath as NSString).lastPathComponent)
                .font(TGType.font(11))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if file.addedCount > 0 {
                Text("+\(file.addedCount)")
                    .font(TGType.font(9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Palette.addedText)
            }
            if file.deletedCount > 0 {
                Text("-\(file.deletedCount)")
                    .font(TGType.font(9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Palette.deletedText)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(session.selectedPath == file.displayPath
                    ? Color.accentColor.opacity(0.16) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            session.selectComparedFile(file)
        }
        .help(file.displayPath)
        .contextMenu {
            if let range = session.comparisonRange {
                Button(L10n.t("log.menu.restoreFromOlder", "把此文件恢复到较早提交（%@）的版本", [String(range.older.prefix(8))])) {
                    pendingRestore = (file.displayPath, range.older)
                }
            }
            Button("复制路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(file.displayPath, forType: .string)
            }
        }
    }

    /// FileDiff → 状态字母（对比模式没有 --name-status，从 FileDiff 元信息派生）
    private func badgeLetter(for file: FileDiff) -> String {
        if file.isNew { return "A" }
        if file.isDeleted { return "D" }
        if file.isRename { return "R" }
        return "M"
    }

    private func badgeColor(for file: FileDiff) -> Color {
        switch badgeLetter(for: file) {
        case "A": return Palette.addedText
        case "D": return Palette.deletedText
        case "R": return Palette.renamedText
        default: return Palette.modifiedText
        }
    }

    private func badgeLetter(_ change: CommitFileChange.Change) -> String {
        switch change {
        case .added: return "A"
        case .modified: return "M"
        case .deleted: return "D"
        case .renamed: return "R"
        case .copied: return "C"
        case .typeChanged: return "T"
        }
    }

    private func badgeColor(_ change: CommitFileChange.Change) -> Color {
        switch change {
        case .added: return Palette.addedText
        case .deleted: return Palette.deletedText
        case .renamed, .copied: return Palette.renamedText
        default: return Palette.modifiedText
        }
    }

    private func refColor(_ ref: String) -> Color {
        if ref.hasPrefix("HEAD") { return Palette.deletedText }
        if ref.hasPrefix("tag:") { return Palette.modifiedText }
        if ref.contains("/") { return Palette.renamedText }
        return Palette.addedText
    }
}

private struct CheckoutRequest {
    let commit: CommitEntry
    let isDirty: Bool
}

private struct CommitRow: View {
    let commit: CommitEntry
    let isSelected: Bool
    var isComparisonSelected = false
    let isMergeChild: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            VStack(spacing: 0) {
                Image(systemName: isMergeChild ? "arrow.triangle.merge" : "circle.fill")
                    .font(TGType.font(isMergeChild ? 10 : 6))
                    .foregroundStyle(isMergeChild
                                     ? Palette.mergedText
                                     : Color.secondary.opacity(0.6))
                    .frame(height: 14)
                Rectangle()
                    .fill(Color.secondary.opacity(0.16))
                    .frame(width: 1)
                    .frame(maxHeight: .infinity)
            }
            .frame(width: 12)
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    ForEach(commit.refs.prefix(3), id: \.self) { ref in
                        Text(ref)
                            .font(TGType.font(9, weight: .semibold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(refColor(ref).opacity(0.18)))
                            .foregroundStyle(refColor(ref))
                            .lineLimit(1)
                    }
                    Text(commit.subject)
                        .font(TGType.font(11.5, weight: isSelected ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(spacing: 6) {
                    Text(commit.displayHash)
                        .font(TGType.font(9.5, design: .monospaced))
                    Text(commit.authorName)
                        .font(TGType.font(9.5))
                        .lineLimit(1)
                    Text(DateFormat.relative(commit.authorDate))
                        .font(TGType.font(9.5))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowBackground)
    }

    private var rowBackground: Color {
        if isSelected { return Color.accentColor.opacity(0.15) }
        if isComparisonSelected { return Color.orange.opacity(0.15) }
        return .clear
    }

    private func refColor(_ ref: String) -> Color {
        if ref.hasPrefix("HEAD") { return Palette.deletedText }
        if ref.hasPrefix("tag:") { return Palette.modifiedText }
        if ref.contains("/") { return Palette.renamedText }
        return Palette.addedText
    }
}

enum DateFormat {
    static func relative(_ date: Date) -> String {
        let interval = Date().timeIntervalSince(date)
        if interval < 60 { return L10n.t("time.justNow", "刚刚") }
        if interval < 3600 { return L10n.t("time.minutesAgo", "%d 分钟前", [Int(interval / 60)]) }
        if interval < 86_400 { return L10n.t("time.hoursAgo", "%d 小时前", [Int(interval / 3600)]) }
        if interval < 86_400 * 30 { return L10n.t("time.daysAgo", "%d 天前", [Int(interval / 86_400)]) }
        return absolute(date)
    }

    private static let absoluteFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    static func absolute(_ date: Date) -> String {
        absoluteFormatter.string(from: date)
    }
}
