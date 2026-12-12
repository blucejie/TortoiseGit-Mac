import AppKit
import Foundation
import TGitCore
import TGitKit

/// 一个仓库窗口的视图模型。
///
/// 生命周期与窗口一致：窗口关掉即释放。它不做缓存、不管多窗口共享——
/// TortoiseGit 每个对话框也是独立进程快照，语义一致。
@MainActor
final class RepoSession: ObservableObject {

    enum Phase: Equatable {
        case idle
        case loading
        case running(String)

        var isBusy: Bool { self != .idle }
        var label: String {
            switch self {
            case .idle: return ""
            case .loading: return L10n.t("commit.loading", "读取中…")
            case .running(let text): return text
            }
        }
    }

    struct Notice: Identifiable, Equatable {
        enum Level { case info, success, warning, failure }
        let id = UUID()
        let level: Level
        let text: String
        let detail: String?
    }

    let root: URL
    let repository: GitRepository

    @Published private(set) var snapshot: StatusSnapshot?
    /// 勾选的条目（绝对路径）。提交窗口用它决定 stage 哪些。
    @Published var checked: Set<String> = []
    /// 当前选中的条目（绝对路径），用于右侧 diff 预览
    @Published var selection: Set<String> = []
    @Published private(set) var preview: UnifiedDiff = .empty
    @Published private(set) var previewTitle = ""
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var notice: Notice?
    @Published var includeIgnored = true

    private var previewTask: Task<Void, Never>?

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
    }

    var displayName: String { root.lastPathComponent }

    var entries: [StatusEntry] { snapshot?.entries ?? [] }

    /// 分组：已暂存 / 未暂存 / 未跟踪 / 已忽略 / 冲突
    struct Group: Identifiable {
        let id: String
        let title: String
        let hint: String
        let entries: [StatusEntry]
    }

    var groups: [Group] {
        guard let snapshot else { return [] }
        var result: [Group] = []

        if !snapshot.conflicted.isEmpty {
            result.append(Group(id: "conflict", title: L10n.t("commit.group.conflicted", "冲突"),
                                hint: L10n.t("commit.group.conflictedHint", "需先解决冲突才能提交"),
                                entries: snapshot.conflicted))
        }
        // 同时有暂存区与工作区改动的条目（MD 之类）放在"未暂存"组里更符合直觉：
        // 用户此刻能操作的是工作区那部分。
        let stagedOnly = snapshot.entries.filter {
            $0.hasIndexChange && !$0.hasWorktreeChange && !$0.isConflicted
        }
        let workingOnly = snapshot.entries.filter {
            ($0.hasWorktreeChange || $0.kind == .untracked) && !$0.hasIndexChange && !$0.isConflicted
        }
        let both = snapshot.entries.filter {
            $0.hasIndexChange && $0.hasWorktreeChange && !$0.isConflicted
        }

        if !stagedOnly.isEmpty {
            result.append(Group(id: "staged", title: L10n.t("commit.group.staged", "已暂存的更改"),
                                hint: L10n.t("commit.group.stagedHint", "这些内容会进入本次提交"),
                                entries: stagedOnly))
        }
        if !workingOnly.isEmpty {
            result.append(Group(id: "unstaged", title: L10n.t("commit.group.unstaged", "未暂存的更改"),
                                hint: L10n.t("commit.group.unstagedHint", "勾选后提交时会自动加入暂存区"),
                                entries: workingOnly))
        }
        if !both.isEmpty {
            result.append(Group(id: "both", title: L10n.t("commit.group.both", "暂存区与工作区均有改动"),
                                hint: L10n.t("commit.group.bothHint", "工作区的部分需要再次暂存"),
                                entries: both))
        }
        if includeIgnored, !(snapshot.ignored.isEmpty) {
            result.append(Group(id: "ignored", title: L10n.t("commit.group.ignored", "已忽略"),
                                hint: L10n.t("commit.group.ignoredHint", "不会进入提交"),
                                entries: snapshot.ignored))
        }
        return result
    }

    // MARK: - 读取

    func reload(selectFirst: Bool = false) async {
        phase = .loading
        do {
            let snapshot = try await repository.status(includeIgnored: includeIgnored)
            self.snapshot = snapshot
            // 新出现的条目默认勾选（TortoiseGit 的默认行为：全选可提交项）
            let committable = Set(snapshot.committable.map(\.absolutePath))
            if checked.isEmpty {
                checked = committable
            } else {
                checked.formIntersection(committable)
                let missing = committable.subtracting(checked)
                // 仅自动勾选新增的条目，不覆盖用户的手工取消
                if !missing.isEmpty && !hasUserUnchecked { checked.formUnion(missing) }
            }
            if selectFirst, selection.isEmpty {
                // 优先选一个真实文件：选中未跟踪目录时右侧永远显示"没有逐行差异"，
                // 打开窗口的第一眼就让人以为预览坏了。
                let preferred = snapshot.entries.first {
                    $0.kind != .ignored && !$0.isConflicted && !isDirectory($0.absolutePath)
                } ?? snapshot.entries.first { $0.kind != .ignored }
                if let entry = preferred { await select(entry: entry) }
            }
            phase = .idle
        } catch {
            phase = .idle
            notify(.failure, L10n.t("commit.error.loadStatus", "读取状态失败"), String(describing: error))
        }
    }

    /// 用户主动取消过勾选后，就不再自动勾选新条目（否则"取消"这个动作会被抢回）
    private var hasUserUnchecked = false

    func setChecked(_ isOn: Bool, for entry: StatusEntry) {
        if isOn { checked.insert(entry.absolutePath) }
        else { checked.remove(entry.absolutePath); hasUserUnchecked = true }
    }

    func checkAll(_ isOn: Bool) {
        if isOn {
            checked = Set(entries.filter { $0.kind != .ignored && !$0.isConflicted }.map(\.absolutePath))
            hasUserUnchecked = false
        } else {
            checked.removeAll()
            hasUserUnchecked = true
        }
    }

    var checkedEntries: [StatusEntry] {
        entries.filter { checked.contains($0.absolutePath) }
    }

    // MARK: - 预览

    let mergeState = DiffMergeState()
    private var lastSelectedEntry: StatusEntry?
    private var lastGitArguments: [String] = []

    func select(entry: StatusEntry) async {
        selection = [entry.absolutePath]
        lastSelectedEntry = entry
        previewTask?.cancel()
        previewTitle = entry.path
        preview = .empty

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let diff: UnifiedDiff
                switch entry.kind {
                case .untracked:
                    diff = try await repository.diffForUntracked(path: entry.path,
                                                                 options: mergeState.options,
                                                                 contextLines: GitRepository.fullContextLines)
                case .ignored:
                    diff = .empty
                case .tracked:
                    // 已暂存且工作区无改动 → 看暂存区；否则看工作区 vs HEAD
                    if entry.hasIndexChange && !entry.hasWorktreeChange {
                        diff = try await repository.diff(mode: .indexVsHead, path: entry.path,
                                                         options: mergeState.options,
                                                         contextLines: GitRepository.fullContextLines)
                    } else {
                        diff = try await repository.diff(mode: .worktreeVsHead, path: entry.path,
                                                         options: mergeState.options,
                                                         contextLines: GitRepository.fullContextLines)
                    }
                case .unmerged:
                    diff = try await repository.diff(mode: .worktreeVsHead, path: entry.path,
                                                     options: mergeState.options,
                                                     contextLines: GitRepository.fullContextLines)
                }
                guard !Task.isCancelled else { return }
                preview = diff
                // 二进制文件按同一对版本逐字节比较
                if entry.kind == .untracked {
                    mergeState.binaryContext = .untracked
                } else {
                    mergeState.binaryContext = .diffMode(entry.hasIndexChange && !entry.hasWorktreeChange
                        ? .indexVsHead : .worktreeVsHead)
                }
                mergeState.bindAndKeep(diff)
                lastGitArguments = mergeState.options.gitArguments
            } catch {
                guard !Task.isCancelled else { return }
                preview = .empty
                mergeState.bindAndKeep(.empty)
                notify(.failure, L10n.t("commit.error.loadDiff", "读取差异失败"), String(describing: error))
            }
        }
        previewTask = task
    }

    /// 工具栏选项变化：git 参数变了就重新加载当前条目，否则只重算词级高亮。
    func optionsChanged(_ options: DiffOptions) {
        if options.gitArguments != lastGitArguments, let entry = lastSelectedEntry {
            Task { await select(entry: entry) }
        } else {
            mergeState.rebindInline()
        }
    }

    func clearPreview() {
        previewTask?.cancel()
        preview = .empty
        previewTitle = ""
        selection = []
    }

    // MARK: - 操作

    func stageSelected() async {
        let targets = checkedEntries.filter { $0.kind == .untracked || $0.hasWorktreeChange }
        guard !targets.isEmpty else { return }
        await run(L10n.t("commit.progress.stage", "暂存 %d 个文件", [targets.count])) {
            _ = try await self.repository.stage(paths: targets.map(\.path))
        }
    }

    func unstageSelected() async {
        let targets = checkedEntries.filter { $0.hasIndexChange }
        guard !targets.isEmpty else { return }
        await run(L10n.t("commit.progress.unstage", "取消暂存 %d 个文件", [targets.count])) {
            _ = try await self.repository.unstage(paths: targets.map(\.path))
        }
    }

    func discardSelected() async {
        let targets = checkedEntries.filter { $0.kind != .ignored && $0.kind != .unmerged }
        guard !targets.isEmpty else { return }
        await run(L10n.t("commit.progress.revert", "还原 %d 个文件", [targets.count])) {
            let messages = try await self.repository.discard(entries: targets)
            if !messages.isEmpty {
                throw GitError.nonZeroExit(-1, messages.joined(separator: "\n"))
            }
        }
    }

    // MARK: - 忽略

    /// 冲突中的条目不能忽略；已忽略的再忽略没意义
    func canIgnore(_ entry: StatusEntry) -> Bool {
        entry.kind == .untracked || entry.kind == .tracked
    }

    /// 同扩展名通配规则（如 `*.log`）；无扩展名或 `.DS_Store` 这类整名即扩展名的不提供
    func ignoreWildcard(for entry: StatusEntry) -> String? {
        let name = (entry.path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, name != "." + ext else { return nil }
        return "*." + ext
    }

    /// 打开「忽略」规则面板，预先勾选给定条目
    func openIgnoreDialog(for entries: [StatusEntry]) {
        DialogRouter.shared.open(verb: .ignore, root: root,
                                 paths: entries.map { URL(fileURLWithPath: $0.absolutePath) })
    }

    /// 把条目写进 `.gitignore`。`pattern` 为 nil 时按条目路径逐条生成规则；
    /// 已跟踪的文件会同时从索引移除（磁盘文件保留），规则才会生效。
    func ignore(_ entries: [StatusEntry], pattern: String? = nil) async {
        let targets = entries.filter { $0.kind == .untracked || $0.kind == .tracked }
        guard !targets.isEmpty else {
            notify(.warning,
                   L10n.t("commit.notice.nothingToIgnore", "没有可忽略的条目"),
                   L10n.t("commit.notice.conflictsFirst", "冲突中的文件需要先解决冲突"))
            return
        }
        let rules = pattern.map { [$0] } ?? targets.map { "/" + $0.path }
        let ok = await run(L10n.t("commit.progress.ignore", "忽略 %d 个文件", [targets.count])) {
            let messages = try await self.repository.ignore(entries: targets, pattern: pattern)
            if !messages.isEmpty {
                throw GitError.nonZeroExit(-1, messages.joined(separator: "\n"))
            }
        }
        guard ok else { return }
        // 被忽略的条目不再参与提交：从勾选与预览里摘掉
        let ignored = Set(targets.map(\.absolutePath))
        checked.subtract(ignored)
        if !selection.isDisjoint(with: ignored) { clearPreview() }
        notify(.success, L10n.t("commit.notice.ignoredAdded", "已添加到忽略列表"), rules.joined(separator: "\n"))
    }

    func commit(message: String, amend: Bool, signOff: Bool) async -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            notify(.warning,
                   L10n.t("commit.error.emptyMessage", "提交信息不能为空"),
                   L10n.t("commit.error.emptyMessageDetail", "TortoiseGit 也要求填写摘要行"))
            return false
        }

        let staged = checkedEntries.filter { $0.hasIndexChange }
        let toStage = checkedEntries.filter { $0.kind == .untracked || ($0.hasWorktreeChange && !$0.hasIndexChange) }

        guard !staged.isEmpty || !toStage.isEmpty || amend else {
            notify(.warning,
                   L10n.t("commit.error.nothingToCommit", "没有可提交的内容"),
                   L10n.t("commit.error.nothingToCommitDetail", "勾选至少一个文件，或使用「修补上次提交」"))
            return false
        }

        var options = GitRepository.CommitOptions(message: trimmed)
        options.amend = amend
        options.signOff = signOff
        options.stageFirst = toStage.map(\.path)

        var succeeded = false
        await run(L10n.t("commit.progress.committing", "提交中…")) {
            let result = try await self.repository.commit(options)
            if result.exitCode != 0 {
                throw GitError.nonZeroExit(result.exitCode, result.stderr)
            }
            succeeded = true
        }
        if succeeded {
            checked.removeAll()
            hasUserUnchecked = false
            notify(.success, L10n.t("commit.notice.success", "提交成功"),
                   trimmed.components(separatedBy: .newlines).first)
        }
        return succeeded
    }

    // MARK: - 执行包装

    @discardableResult
    private func run(_ label: String,
                     _ work: @escaping () async throws -> Void) async -> Bool {
        guard !phase.isBusy else { return false }
        phase = .running(label)
        do {
            try await work()
            await reload()
            phase = .idle
            return true
        } catch {
            phase = .idle
            notify(.failure, L10n.t("action.failed", "%@失败", [label]), String(describing: error))
            await reload()
            return false
        }
    }

    func notify(_ level: Notice.Level, _ text: String, _ detail: String? = nil) {
        notice = Notice(level: level, text: text, detail: detail)
    }

    func dismissNotice() { notice = nil }

    // MARK: - 辅助

    func revealInFinder(_ entry: StatusEntry) {
        NSWorkspace.shared.selectFile(entry.absolutePath, inFileViewerRootedAtPath: root.path)
    }

    private func isDirectory(_ path: String) -> Bool {
        var flag: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &flag) else { return false }
        return flag.boolValue
    }

    func openInEditor(_ entry: StatusEntry) {
        NSWorkspace.shared.open(URL(fileURLWithPath: entry.absolutePath))
    }

    /// 条目的图标（尽量用 Finder 的真实图标，保持与系统一致）
    func icon(for entry: StatusEntry) -> NSImage {
        NSWorkspace.shared.icon(forFile: entry.absolutePath)
    }
}
