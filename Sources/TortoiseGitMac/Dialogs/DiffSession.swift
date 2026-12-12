import AppKit
import Foundation
import SwiftUI
import TGitCore
import TGitKit

/// 独立差异窗口的会话模型。
///
/// 三种比较目标共用同一套双栏渲染，区别只在于"左侧是什么版本"：
/// - `.worktreeVsHead`：工作区/暂存区 vs HEAD（TortoiseGit 的 Diff）
/// - `.worktreeVsPrevious`：工作区 vs 该文件的上一版本（与上一版本比较）
/// - `.commitVsWorktree`：某提交里的文件 vs 当前工作区（Compare with working tree）
@MainActor
final class DiffSession: ObservableObject {
    enum Style {
        /// 双栏对照（默认）
        case merge
        /// 原始补丁（统一格式单列）
        case rawPatch
    }

    enum Target: Equatable {
        case worktreeVsHead
        case worktreeVsPrevious(path: String)
        case commitVsWorktree(commit: String)
        /// 两个文件互相比（对齐 TortoiseGit 里选中两个文件按 Diff 的行为）
        case fileVsFile(first: String, second: String)
    }

    enum Mode: String, CaseIterable, Identifiable {
        /// rawValue 只作身份（id / 持久化等），显示文案一律走 `title`
        case worktree
        case staged
        var id: String { rawValue }

        /// 选择器上的显示文案。rawValue 是 ASCII，不要拿它当文案用。
        var title: String {
            switch self {
            case .worktree: return L10n.t("diff.session.mode.worktree", "工作区 vs 上次提交")
            case .staged: return L10n.t("diff.session.mode.staged", "暂存区 vs 上次提交")
            }
        }
    }

    let root: URL
    let relativePaths: [String]
    let style: Style
    let target: Target

    @Published private(set) var diff: UnifiedDiff = .empty
    @Published private(set) var isLoading = false
    @Published private(set) var errorText: String?
    /// 不足以算错误、但必须告诉用户一句的提示（新增文件、工作区已删除、截断……）
    @Published private(set) var noticeText: String?
    /// 「上一版本比较」里解析出来的提交短哈希
    @Published private(set) var revisionLabel: String?
    @Published var mode: Mode = .worktree
    let mergeState = DiffMergeState()
    /// 冲突文件的三栏合并（下半部分），只在当前文件带冲突标记时有内容
    let mergePane = DiffMergePane()

    // MARK: 编辑状态

    /// 每个文件的编辑缓冲区（key = 工作树相对路径）。
    /// 按路径而不是"当前文件"存：多文件窗口里来回切换不会丢未保存的修改。
    @Published private(set) var documents: [String: EditableDocument] = [:]
    /// 已改但未保存的行：路径 → 行号(1-based) → 新文本。只影响渲染，不触发 git 重跑。
    @Published private(set) var lineOverrides: [String: [Int: String]] = [:]
    @Published private(set) var isEditingEnabled = false
    /// 当前文件最近一次比较用的 git 参数，导出补丁时复用它，
    /// 保证导出内容与界面上看到的完全一致（含忽略选项和上下文行数）
    private var lastDiffMode: GitRepository.DiffMode?
    private var lastDiffPath: String?
    private var lastContextLines = GitRepository.standardContextLines
    /// 已标记的变更块（块号）。用于批量采用（对应 TortoiseGitMerge 的 Ctrl+M）
    @Published private(set) var markedGroups: Set<Int> = []
    /// 正在编辑的行（1-based 工作树行号）
    @Published private(set) var editingLine: Int?
    /// 不能编辑的原因（二进制、编码、读取失败……）
    @Published private(set) var editingNotice: String?
    /// 阻断性错误（会被弹窗提示，比如保存失败）
    @Published var editingError: String?
    @Published private(set) var savingPath: String?
    /// 保存时发现文件被别的程序改过，等用户选"覆盖 / 重新加载"
    @Published var externalConflictPath: String?

    // MARK: 整文件编辑状态

    @Published private(set) var isWholeFileEditing = false
    @Published var wholeFileText: String = ""
    @Published private(set) var wholeFileBaselineLines: [String] = []
    @Published private(set) var wholeFileBaselineTitle: String = L10n.t("diff.session.baseline.title", "基线")
    @Published private(set) var isWholeFileLoading = false
    /// 「上一版本比较」解析出的左侧 tree-ish，整文件模式取基线用
    private(set) var baseTreeishForFile: String?

    /// SwiftUI 环境的撤销管理器（由窗口视图注入）
    weak var undoManager: UndoManager?
    /// 宿主窗口，用于"保存并关闭"
    weak var hostWindow: NSWindow?
    private var closeApproved = false

    private let repository: GitRepository
    /// 上次跑 git 时用的选项参数，用来判断选项变化要不要重跑 git
    private var lastGitArguments: [String] = []

    init(root: URL,
         repository: GitRepository,
         relativePaths: [String],
         style: Style = .merge,
         target: Target = .worktreeVsHead) {
        self.root = root
        self.repository = repository
        self.relativePaths = relativePaths
        self.style = style
        self.target = target
        // 二进制文件要另外读两侧原始内容（见 `DiffMergeState.reloadBinary`）
        mergeState.binaryRepository = repository
    }

    var title: String {
        // 空路径 = 在仓库根/空白处右键，比较整个仓库
        let base: String
        if relativePaths.isEmpty {
            if case .commitVsWorktree = target {
                base = L10n.t("diff.session.base.allFiles", "全部文件")
            } else {
                base = L10n.t("diff.session.base.wholeRepo", "整个仓库")
            }
        } else if relativePaths.count == 1 {
            base = relativePaths[0]
        } else if case .fileVsFile(let first, let second) = target {
            base = "\(first) ↔ \(second)"
        } else {
            base = L10n.t("diff.session.base.multiFiles", "%@（%d 个文件）",
                          [root.lastPathComponent, relativePaths.count])
        }
        switch target {
        case .worktreeVsHead:
            let side = mode == .worktree
                ? L10n.t("diff.session.mode.worktreeShort", "工作区")
                : L10n.t("diff.session.mode.stagedShort", "暂存区")
            return L10n.t("diff.session.title.worktreeVsHead", "%@（%@ ↔ HEAD）", [base, side])
        case .worktreeVsPrevious:
            let revision = revisionLabel.map { " " + $0 } ?? ""
            return L10n.t("diff.session.title.worktreeVsPrevious", "%@（工作区 ↔ 上一版本%@）",
                          [base, revision])
        case .commitVsWorktree(let commit):
            return L10n.t("diff.session.title.commitVsWorktree", "%@（%@ ↔ 工作区）",
                          [base, String(commit.prefix(7))])
        case .fileVsFile:
            return L10n.t("diff.session.title.fileVsFile", "%@（两个文件互相比）", [base])
        }
    }

    /// 模式选择器只对「工作区 vs HEAD」有意义；另外两种目标左侧是固定版本。
    var showsModePicker: Bool {
        if case .worktreeVsHead = target { return true }
        return false
    }

    /// 当前文件在工作树里的相对路径（已删除 / 不存在时为 nil）。
    var currentPath: String? {
        guard let file = mergeState.currentFile?.file, !file.isDeleted else { return nil }
        return file.newPath.isEmpty ? file.oldPath : file.newPath
    }

    // MARK: - 加载

    func load() async {
        isLoading = true
        errorText = nil
        noticeText = nil
        // 双栏视图要铺满整个文件；「原始补丁」只要改动行，保持 -U3 的原生形态
        let contextLines = style == .merge
            ? GitRepository.fullContextLines
            : GitRepository.standardContextLines
        lastContextLines = contextLines
        let previousSelection = mergeState.selectedFileID
        do {
            var merged: [FileDiff] = []
            var duration: TimeInterval = 0
            var notice: String?

            // 没有指定路径 = 整个仓库（右键点在仓库根或空白处）
            let targets: [String?] = relativePaths.isEmpty ? [nil] : relativePaths
            for path in targets {
                let (part, note) = try await loadOne(path: path, contextLines: contextLines)
                merged.append(contentsOf: part.files)
                duration += part.duration
                if notice == nil, let note { notice = note }
            }
            // 没有差异时，借用提示行说明"为什么是空的"
            if merged.isEmpty, notice == nil, targets.count == 1 {
                notice = emptyNotice(for: targets[0])
            }
            diff = UnifiedDiff(files: merged, rawText: "", duration: duration)
            noticeText = notice
            mergeState.bindAndKeep(diff, preservingFile: previousSelection)
            lastGitArguments = mergeState.options.gitArguments
        } catch {
            diff = .empty
            mergeState.bindAndKeep(.empty)
            errorText = String(describing: error)
        }
        isLoading = false
        await loadMergePane()
    }

    /// 冲突文件才有内容：读 :1:/:2:/:3: 三份，解析冲突块。
    /// 不是冲突文件时把面板清掉，避免上一个文件的块残留在窗口里。
    private func loadMergePane(force: Bool = false) async {
        guard style == .merge, allowsWorktreeEditing, let path = currentPath else {
            mergePane.reset()
            return
        }
        await mergePane.load(path: path, repository: repository, force: force)
    }

    /// `path` 为 nil 表示整个仓库。
    private func emptyNotice(for path: String?) -> String? {
        if case .worktreeVsHead = target {
            guard let path else {
                return mode == .worktree
                    ? L10n.t("diff.session.empty.worktree", "工作区没有未提交的改动。")
                    : L10n.t("diff.session.empty.staged", "暂存区没有待提交的改动。")
            }
            if mode == .worktree {
                let absolute = root.appendingPathComponent(path)
                if !FileManager.default.fileExists(atPath: absolute.path) {
                    return L10n.t("diff.session.notice.fileDeleted", "文件已从磁盘删除，无法显示逐行差异")
                }
            }
        }
        return nil
    }

    private func loadOne(path: String?, contextLines: Int) async throws -> (UnifiedDiff, String?) {
        switch target {
        case .worktreeVsHead:
            if let path, mode == .worktree {
                let absolute = root.appendingPathComponent(path)
                if !FileManager.default.fileExists(atPath: absolute.path) {
                    return (.empty, L10n.t("diff.session.notice.fileDeleted", "文件已从磁盘删除，无法显示逐行差异"))
                }
            }
            let gitMode: GitRepository.DiffMode = mode == .worktree ? .worktreeVsHead : .indexVsHead
            remember(mode: gitMode, path: path)
            let diff = try await repository.diff(mode: gitMode, path: path,
                                                 options: mergeState.options,
                                                 contextLines: contextLines)
            return (diff, nil)

        case .worktreeVsPrevious(let targetPath):
            let revision = try await repository.previousVersion(of: targetPath)
            revisionLabel = String(revision.commit.prefix(7))
            baseTreeishForFile = revision.baseTreeish
            remember(mode: .commitVsWorktree(revision.baseTreeish), path: targetPath)
            let diff = try await repository.diff(mode: .commitVsWorktree(revision.baseTreeish),
                                                 path: targetPath,
                                                 options: mergeState.options,
                                                 contextLines: contextLines)
            let note = revision.existsInBase
                ? nil
                : L10n.t("diff.session.notice.newSincePrevious", "该文件在上一版本中不存在（新增文件）。")
            return (diff, note)

        case .fileVsFile(let first, let second):
            let a = root.appendingPathComponent(first)
            let b = root.appendingPathComponent(second)
            mergeState.binaryContext = .filePair(a, b)
            let diff = try await repository.diffBetweenFiles(a, b,
                                                             options: mergeState.options,
                                                             contextLines: contextLines)
            return (diff, diff.files.isEmpty
                ? L10n.t("diff.session.notice.filesIdentical", "两个文件内容完全相同。")
                : nil)

        case .commitVsWorktree(let commit):
            guard let path else {
                // 整个提交 ↔ 工作区（日志窗口在提交行上右键）
                remember(mode: .commitVsWorktree(commit), path: nil)
                let diff = try await repository.diff(mode: .commitVsWorktree(commit),
                                                     path: nil,
                                                     options: mergeState.options,
                                                     contextLines: contextLines)
                return (diff, diff.files.isEmpty
                    ? L10n.t("diff.session.notice.commitSameAsWorktree", "该提交与工作区没有差异。")
                    : nil)
            }
            remember(mode: .commitVsWorktree(commit), path: path)
            let comparison = try await repository.compareCommitVsWorktree(
                commit: commit, path: path,
                options: mergeState.options, contextLines: contextLines)
            if comparison.bothMissing {
                return (.empty, L10n.t("diff.session.notice.missingBothSides", "该文件在提交与工作区都不存在。"))
            }
            if !comparison.pathInCommit {
                return (comparison.diff, L10n.t("diff.session.notice.notInCommit", "此文件在该提交中不存在（工作区新增）。"))
            }
            if !comparison.pathInWorktree {
                return (comparison.diff, L10n.t("diff.session.notice.deletedNotEditable", "该文件已从磁盘删除，无法编辑。"))
            }
            return (comparison.diff, nil)
        }
    }

    /// 窗口被重新唤起时刷新一次；有未保存修改时不覆盖缓冲区。
    func refreshIfClean() async {
        guard !hasUnsavedChanges else { return }
        await load()
    }

    /// 工具栏选项变化：git 参数变了就重跑 git，否则只重算词级高亮。
    func optionsChanged(_ options: DiffOptions) {
        if options.gitArguments != lastGitArguments {
            Task { await load() }
        } else {
            mergeState.rebindInline()
        }
    }

    // MARK: - 编辑

    /// 右栏内容是否就是磁盘上的工作树（暂存区视图右侧是索引，不能直接写文件）。
    var allowsWorktreeEditing: Bool {
        switch target {
        case .worktreeVsHead:
            return mode == .worktree
        case .worktreeVsPrevious, .commitVsWorktree:
            return true
        case .fileVsFile:
            // 右侧是另一个文件，写回去语义不清，保持只读
            return false
        }
    }

    var canEditCurrentFile: Bool {
        // 二进制文件没有「行」，不能行编辑（它有自己的逐字节对照视图）
        allowsWorktreeEditing && currentPath != nil && style == .merge
            && !mergeState.currentFileIsBinary
    }

    var hasUnsavedChanges: Bool {
        if isWholeFileEditing, let doc = currentDocument, wholeFileText != doc.text {
            return true
        }
        return documents.values.contains { $0.isDirty }
    }

    var currentDocument: EditableDocument? {
        currentPath.flatMap { documents[$0] }
    }

    /// 当前文件已改动但未保存的行
    var currentOverrides: [Int: String] {
        currentPath.flatMap { lineOverrides[$0] } ?? [:]
    }

    /// 右栏行内编辑的上下文。
    ///
    /// 只要文件能写回就提供，**不要求先勾「编辑」**：右键菜单里的「采用左栏这一块」
    /// 是差异窗口的主要用法，若必须先找到工具栏的复选框才能用，功能等于藏起来了。
    /// 「编辑」开关只控制双击进编辑（见 `lineEditingEnabled`）。
    var inlineEditContext: InlineEditContext? {
        guard canEditCurrentFile else { return nil }
        return InlineEditContext(isEnabled: true,
                                 lineEditingEnabled: isEditingEnabled,
                                 editingLine: editingLine,
                                 overrides: currentOverrides,
                                 markedGroups: markedGroups,
                                 onBegin: { [weak self] line, _ in
                                     self?.beginInlineEdit(line: line)
                                 },
                                 onCommit: { [weak self] line, text, move in
                                     self?.commitInlineEdit(line: line, text: text, move: move)
                                 },
                                 onCancel: { [weak self] in self?.editingLine = nil },
                                 onTakeBlock: { [weak self] group, take in
                                     self?.takeBlock(group: group, mode: take)
                                 },
                                 onToggleMark: { [weak self] group in
                                     self?.toggleMark(group: group)
                                 },
                                 onApplyMarked: { [weak self] in
                                     self?.applyMarkedBlocks()
                                 },
                                 onSelectBlock: { [weak self] group in
                                     self?.mergeState.select(group: group)
                                 },
                                 blockTitle: { [weak self] group in
                                     self?.mergeState.blockTitle(group) ?? ""
                                 })
    }

    func toggleEditing() {
        if isEditingEnabled {
            editingLine = nil
            isEditingEnabled = false
        } else {
            Task { await enableEditing() }
        }
    }

    /// 整文件编辑模式：右栏换成整块编辑器，可自由增删行。
    func toggleWholeFileEditing() {
        if isWholeFileEditing {
            exitWholeFileEditing(discard: false)
        } else {
            Task { await beginWholeFileEditing() }
        }
    }

    private func beginWholeFileEditing() async {
        guard isEditingEnabled, let path = currentPath else { return }
        isWholeFileEditing = true
        isWholeFileLoading = true
        editingLine = nil
        defer { isWholeFileLoading = false }

        guard await prepareDocument(for: path) else {
            isWholeFileEditing = false
            return
        }
        wholeFileText = documents[path]?.text ?? ""
        let baseline = await loadBaseline(for: path)
        wholeFileBaselineLines = WorktreeFileCodec.splitLines(baseline.text).lines
        wholeFileBaselineTitle = baseline.title
    }

    /// 左侧基线：单个完整 blob（不受差异视图 2 万行截断影响）。
    private func loadBaseline(for path: String) async -> (text: String, title: String) {
        let revision: String?
        let title: String
        switch target {
        case .worktreeVsHead:
            // 暂存区模式的右栏是索引，不能编辑，但基线仍然是 HEAD
            revision = "HEAD"
            title = L10n.t("diff.session.baseline.head", "HEAD（基线，只读）")
        case .worktreeVsPrevious:
            revision = baseTreeishForFile
            title = L10n.t("diff.session.baseline.previous", "上一版本 %@（基线，只读）",
                           [revisionLabel ?? ""])
        case .commitVsWorktree(let commit):
            revision = commit
            title = L10n.t("diff.session.baseline.commit", "%@（基线，只读）",
                           [String(commit.prefix(7))])
        case .fileVsFile:
            // 两文件互比没有「基线 blob」概念，整文件编辑也一并禁用
            return ("", L10n.t("diff.session.baseline.fileVsFileUnsupported", "两文件互比不支持整文件编辑"))
        }
        guard let revision,
              let data = try? await repository.file(at: revision, path: path) else {
            return ("", L10n.t("diff.session.baseline.unavailable", "基线不可用"))
        }
        return (WorktreeFileCodec.decodeText(data).text, title)
    }

    /// 保存整文件编辑内容，成功后回到差异视图。
    func saveWholeFile() async {
        guard let path = currentPath else { return }
        guard await prepareDocument(for: path), var doc = documents[path] else { return }
        doc.setText(wholeFileText)
        documents[path] = doc
        await saveCurrentFile()
        if externalConflictPath == nil, !hasUnsavedChanges {
            isWholeFileEditing = false
        }
    }

    /// 退出整文件编辑。`discard = true` 丢弃这段时间的改动（含行内编辑留下的）。
    func exitWholeFileEditing(discard: Bool) {
        if discard {
            if let path = currentPath {
                documents[path] = nil
                lineOverrides[path] = nil
            }
            Task {
                if let path = currentPath {
                    documents[path] = nil
                    await prepareDocument(for: path)
                }
            }
            undoManager?.removeAllActions(withTarget: self)
        } else if let path = currentPath, var doc = documents[path] {
            doc.setText(wholeFileText)
            documents[path] = doc
            rebuildOverrides(for: path)
        }
        isWholeFileEditing = false
    }

    private func enableEditing() async {
        guard allowsWorktreeEditing else { return }
        guard let path = currentPath else {
            editingError = L10n.t("diff.session.error.noEditableFile", "当前没有可以编辑的工作树文件。")
            return
        }
        editingNotice = nil
        guard await prepareDocument(for: path) else { return }
        isEditingEnabled = true
    }

    /// 读取并缓存缓冲区；失败时写 `editingError` 并返回 false。
    @discardableResult
    private func prepareDocument(for path: String) async -> Bool {
        if documents[path] != nil { return true }
        do {
            let file = try await repository.readWorktreeFile(path: path)
            guard file.isEditable else {
                editingError = file.isBinary
                    ? L10n.t("diff.session.error.binaryNotEditable", "这是二进制文件，无法进行行编辑。")
                    : L10n.t("diff.session.error.encodingUnsupported",
                             "该文件的文字编码无法安全还原（%@），已禁用编辑。",
                             [file.encoding.displayName])
                return false
            }
            documents[path] = EditableDocument(file: file)
            if file.mixedLineEndings {
                editingNotice = L10n.t("diff.session.notice.mixedLineEndings",
                                       "该文件混用了多种行尾，保存后会统一为 %@。",
                                       [file.lineEnding.displayName])
            }
            return true
        } catch let error as WorktreeFileError {
            editingError = error.description
            return false
        } catch {
            editingError = L10n.t("diff.session.error.readFailed",
                                  "无法读取该文件，已禁用编辑。（%@）",
                                  [error.localizedDescription])
            return false
        }
    }

    func beginInlineEdit(line: Int) {
        guard currentPath != nil else { return }
        // 编辑从第 1 列开始：横向滚动偏移若不归零，光标会落在视野外
        mergeState.horizontalOffset = 0
        guard isEditingEnabled else {
            // 没勾「编辑」就直接双击/右键进编辑：顺手把编辑态打开，别让人再去找开关
            Task {
                await enableEditing()
                guard isEditingEnabled else { return }
                editingLine = line
            }
            return
        }
        editingLine = line
    }

    /// 提交一行编辑：只改缓冲区与覆盖表，不逐键重跑 git（⌘S 时才落盘并重算差异）。
    func commitInlineEdit(line: Int, text: String, move: InlineLineEditor.Move) {
        guard let path = currentPath, var doc = documents[path] else {
            editingLine = nil
            return
        }
        let index = line - 1
        if let edit = doc.replaceLine(at: index, with: text) {
            documents[path] = doc
            rebuildOverrides(for: path)
            registerUndo(edit, path: path)
        }

        switch move {
        case .stay:
            editingLine = line
        case .next:
            editingLine = nextEditableLine(after: line)
        case .previous:
            editingLine = previousEditableLine(before: line)
        }
    }

    /// 当前文件里可以编辑的行号（升序，1-based）
    private var editableLines: [Int] {
        guard let file = mergeState.currentFile else { return [] }
        return file.rows.compactMap { row in
            guard row.kind == .context || row.kind == .changed,
                  let cell = row.right,
                  let line = cell.line.newLine,
                  cell.displayKind == .added || cell.displayKind == .context
            else { return nil }
            return line
        }
    }

    private func nextEditableLine(after line: Int) -> Int? {
        editableLines.first { $0 > line }
    }

    private func previousEditableLine(before line: Int) -> Int? {
        editableLines.last { $0 < line }
    }

    /// 覆盖表只记「和磁盘原文不同」的行，行号槽里的橙点据此显示。
    ///
    /// 不能只改被编辑的那一条：整文件编辑会插入/删除行，之后所有行号都会错位，
    /// 必须整表重建才能保证橙点落在真正改过的行上。
    private func rebuildOverrides(for path: String) {
        guard let doc = documents[path] else { return }
        var overrides: [Int: String] = [:]
        for (index, line) in doc.lines.enumerated() {
            let base = doc.file.lines.indices.contains(index) ? doc.file.lines[index] : nil
            if line != base { overrides[index + 1] = line }
        }
        lineOverrides[path] = overrides.isEmpty ? nil : overrides
    }

    // MARK: - 逐块采用 / 标记

    /// 标记/取消标记一个变更块（对应 TortoiseGitMerge 的 Ctrl+M）
    func toggleMark(group: Int) {
        if markedGroups.contains(group) {
            markedGroups.remove(group)
        } else {
            markedGroups.insert(group)
        }
    }

    /// 把某一块按 `mode` 写进工作树文档
    func takeBlock(group: Int, mode: BlockTake) {
        guard allowsWorktreeEditing, let path = currentPath,
              let file = mergeState.currentFile else {
            editingNotice = L10n.t("diff.session.notice.blockWriteUnsupported",
                                   "这个窗口不支持写回工作树，无法采用文本块。")
            return
        }
        guard var doc = documents[path] else {
            // 缓冲区还没建（没勾「编辑」）：先读一次文件再来，
            // 免得用户被一句「先开启编辑」挡住。
            Task {
                guard await prepareDocument(for: path) else { return }
                isEditingEnabled = true
                takeBlock(group: group, mode: mode)
            }
            return
        }
        let snapshot = doc.snapshot()
        guard DiffBlockApplier.apply(group: group, mode: mode, file: file, to: &doc) else {
            editingNotice = L10n.t("diff.session.notice.blockAlreadyMatches",
                                   "这一块已经和目标内容一致，没有可改的地方。")
            return
        }
        documents[path] = doc
        // 采用块就是开始改文件：把编辑态打开，右栏才会显示改后的内容与橙点
        isEditingEnabled = true
        rebuildOverrides(for: path)
        registerSnapshotUndo(snapshot, path: path)
        markedGroups.remove(group)
        editingNotice = Self.takenNotice(for: mode)
    }

    /// 「已采用…」提示。按块操作分开写：`BlockTake.label` 是祈使句（按钮文案），
    /// 直接拼在「已」后面英文读不通，所以这里各给一条完整文案。
    private static func takenNotice(for take: BlockTake) -> String {
        switch take {
        case .left:
            return L10n.t("diff.session.notice.blockTaken.left", "已采用左栏这一块（旧版本）")
        case .bothLeftFirst:
            return L10n.t("diff.session.notice.blockTaken.bothLeftFirst", "已两边都要（旧在前）")
        case .bothRightFirst:
            return L10n.t("diff.session.notice.blockTaken.bothRightFirst", "已两边都要（新在前）")
        }
    }

    /// 把所有标记块一次性改用旧版本内容（批量「采用左栏」）
    func applyMarkedBlocks() {
        guard allowsWorktreeEditing, let path = currentPath,
              let file = mergeState.currentFile,
              !markedGroups.isEmpty else { return }
        guard var doc = documents[path] else {
            // 同 takeBlock：没勾「编辑」时缓冲区还没建，先读一次
            Task {
                guard await prepareDocument(for: path) else { return }
                isEditingEnabled = true
                applyMarkedBlocks()
            }
            return
        }
        let count = markedGroups.count
        let snapshot = doc.snapshot()
        var changed = false
        // 从下往上应用：上面块的改动不会让下面块的行号失效
        for group in markedGroups.sorted(by: >) {
            changed = DiffBlockApplier.apply(group: group, mode: .left, file: file, to: &doc) || changed
        }
        guard changed else { return }
        documents[path] = doc
        isEditingEnabled = true
        rebuildOverrides(for: path)
        registerSnapshotUndo(snapshot, path: path)
        editingNotice = L10n.t("diff.session.notice.markedBlocksApplied",
                               "已把 %d 个标记块改用旧版本内容", [count])
        markedGroups = []
    }

    private func registerSnapshotUndo(_ snapshot: EditableDocument.Snapshot, path: String) {
        undoManager?.registerUndo(withTarget: self) { session in
            Task { @MainActor in
                session.restoreSnapshot(snapshot, path: path)
            }
        }
        undoManager?.setActionName(L10n.t("diff.session.undo.takeBlock", "采用文本块"))
    }

    private func restoreSnapshot(_ snapshot: EditableDocument.Snapshot, path: String) {
        guard var doc = documents[path] else { return }
        let current = doc.snapshot()
        doc.restore(snapshot)
        documents[path] = doc
        rebuildOverrides(for: path)
        // 撤销时再注册一次反向动作，UndoManager 会把它当作重做
        registerSnapshotUndo(current, path: path)
    }

    private func registerUndo(_ edit: LineEdit, path: String) {
        undoManager?.registerUndo(withTarget: self) { session in
            Task { @MainActor in
                session.applyEdit(edit.inverse, path: path)
            }
        }
    }

    /// 撤销/重做统一走这里：撤销时再注册反向动作，`UndoManager` 会自动把它算作重做。
    private func applyEdit(_ edit: LineEdit, path: String) {
        guard var doc = documents[path] else { return }
        doc.apply(edit)
        documents[path] = doc
        rebuildOverrides(for: path)
        registerUndo(edit, path: path)
    }

    /// 保存当前文件：写盘 → 重跑差异。
    func saveCurrentFile(force: Bool = false) async {
        // 整文件模式下文本在编辑框里，保存前先同步回缓冲区
        if isWholeFileEditing, let path = currentPath, var doc = documents[path] {
            doc.setText(wholeFileText)
            documents[path] = doc
        }
        guard let path = currentPath, var doc = documents[path] else { return }
        savingPath = path
        defer { savingPath = nil }
        do {
            let saved = try await repository.writeWorktreeFile(doc.file,
                                                               lines: doc.lines,
                                                               hasTrailingNewline: doc.hasTrailingNewline,
                                                               force: force,
                                                               backup: DiffPreferences.loadBackupOriginal())
            doc.markSaved(saved)
            documents[path] = doc
            lineOverrides[path] = nil
            editingLine = nil
            externalConflictPath = nil
            editingNotice = saved.mixedLineEndings
                ? L10n.t("diff.session.notice.savedWithLineEnding", "已保存，行尾统一为 %@。",
                         [saved.lineEnding.displayName]) : nil
            undoManager?.removeAllActions(withTarget: self)
            await load()
        } catch let error as WorktreeFileError {
            if case .externallyModified = error {
                externalConflictPath = path
            } else {
                editingError = error.description
            }
        } catch {
            editingError = String(describing: error)
        }
    }

    private func remember(mode: GitRepository.DiffMode, path: String?) {
        lastDiffMode = mode
        lastDiffPath = path
        mergeState.binaryContext = .diffMode(mode)
    }

    /// 把当前文件（或整个提交）的改动导出成 .patch，不用再走「创建补丁」窗口
    func exportPatch() {
        guard let mode = lastDiffMode, let path = currentPath ?? lastDiffPath else {
            editingNotice = L10n.t("diff.session.notice.noPatchToExport", "没有可导出的补丁。")
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (path as NSString).lastPathComponent + ".patch"
        panel.canCreateDirectories = true
        panel.title = L10n.t("diff.session.panel.exportPatch", "导出补丁")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let options = mergeState.options
        Task {
            do {
                let text = try await repository.rawPatch(mode: mode, path: lastDiffPath,
                                                         options: options,
                                                         contextLines: lastContextLines)
                try text.write(to: url, atomically: true, encoding: .utf8)
                editingNotice = L10n.t("diff.session.notice.patchExported",
                                       "已导出补丁 %@", [url.lastPathComponent])
            } catch let error as GitError {
                editingError = error.description
            } catch {
                editingError = String(describing: error)
            }
        }
    }

    /// 另存为：把当前缓冲区写到别处，不动工作树文件。
    /// 编码、行尾、末尾换行都沿用原文件，避免另存出去的文件和仓库里的格式不一致。
    func saveAs() {
        guard let path = currentPath, let doc = documents[path] else {
            editingNotice = L10n.t("diff.session.notice.saveAsNeedsEditing", "先开启编辑并选中文件，再另存为。")
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (path as NSString).lastPathComponent
        panel.canCreateDirectories = true
        panel.title = L10n.t("diff.session.panel.saveAs", "另存为")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try WorktreeFileCodec.encode(lines: doc.lines,
                                                    lineEnding: doc.file.lineEnding,
                                                    hasTrailingNewline: doc.hasTrailingNewline,
                                                    encoding: doc.file.encoding,
                                                    url: url)
            try data.write(to: url, options: .atomic)
            editingNotice = L10n.t("diff.session.notice.savedAs",
                                   "已另存为 %@（编码与行尾沿用原文件）", [url.lastPathComponent])
        } catch let error as WorktreeFileError {
            editingError = error.description
        } catch {
            editingError = String(describing: error)
        }
    }

    /// 放弃当前文件的改动：从磁盘重读，重跑差异。
    func revertCurrentFileEdits() async {
        guard let path = currentPath else { return }
        editingLine = nil
        externalConflictPath = nil
        lineOverrides[path] = nil
        documents[path] = nil
        undoManager?.removeAllActions(withTarget: self)
        await load()
        if isEditingEnabled {
            await prepareDocument(for: path)
        }
    }

    /// 多文件窗口切换文件后，为新文件准备缓冲区。
    func fileSelectionChanged() {
        editingLine = nil
        markedGroups = []
        Task { await loadMergePane() }
        guard isEditingEnabled, let path = currentPath else { return }
        Task { await prepareDocument(for: path) }
    }

    // MARK: - 三方合并（并入窗口下半部分）

    /// 把合并结果写回文件并加入索引——一次完成「解决冲突」，不用再去解决冲突窗口。
    func saveMergedFile() async {
        guard let path = mergePane.path else { return }
        guard mergePane.unresolvedBlocks == 0 else {
            editingError = L10n.t("diff.session.error.unresolvedBlocks",
                                  "还有 %d 个冲突块没决定。留着冲突标记提交会被 git 拒绝。",
                                  [mergePane.unresolvedBlocks])
            return
        }
        savingPath = path
        defer { savingPath = nil }
        do {
            let result = try await repository.resolveConflict(path: path, contents: mergePane.resultText)
            guard result.exitCode == 0 else {
                throw GitError.nonZeroExit(result.exitCode, result.stdoutText + result.stderr)
            }
            mergePane.setVisible(false)
            editingNotice = L10n.t("diff.session.notice.conflictResolved",
                                   "已写入 %@ 并加入索引，冲突已解决", [path])
            // 解决后这个文件就不再是冲突文件了：先刷新差异，再把面板收掉
            await load()
            await loadMergePane(force: true)
        } catch let error as GitError {
            editingError = error.description
        } catch {
            editingError = String(describing: error)
        }
    }

    // MARK: - 关闭保护

    func clearEditingNotice() {
        editingNotice = nil
    }

    func clearEditingError() {
        editingError = nil
    }

    /// 窗口即将关闭时调用（`windowShouldClose`）。返回 false 表示本次关闭被取消。
    func requestWindowClose() -> Bool {
        if closeApproved {
            closeApproved = false
            return true
        }
        guard hasUnsavedChanges else { return true }

        let alert = NSAlert()
        alert.messageText = L10n.t("diff.session.alert.unsavedTitle", "有未保存的修改")
        alert.informativeText = L10n.t("diff.session.alert.unsavedCloseMessage",
                                       "工作树文件的修改还没保存，直接关闭会丢失这些改动。")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n.t("diff.session.alert.saveAndClose", "保存并关闭"))
        alert.addButton(withTitle: L10n.t("diff.session.alert.discardChanges", "放弃修改"))
        alert.addButton(withTitle: L10n.t("common.cancel", "取消"))

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            // 保存是异步的，先把这次关闭取消；存好后再放行并真正关窗
            Task { @MainActor in
                await saveCurrentFile()
                guard !hasUnsavedChanges else { return }
                closeApproved = true
                hostWindow?.performClose(nil)
            }
            return false
        case .alertSecondButtonReturn:
            return true
        default:
            return false
        }
    }

    /// 退出 App 前的询问（返回 true 表示可以退出）。
    func confirmTermination() -> Bool {
        guard hasUnsavedChanges else { return true }
        let alert = NSAlert()
        alert.messageText = L10n.t("diff.session.alert.unsavedTitle", "有未保存的修改")
        alert.informativeText = L10n.t("diff.session.alert.unsavedQuitMessage",
                                       "「%@」里还有没保存的改动，退出后会丢失。", [title])
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n.t("diff.session.alert.quitAnyway", "仍然退出"))
        alert.addButton(withTitle: L10n.t("common.cancel", "取消"))
        return alert.runModal() == .alertFirstButtonReturn
    }
}
