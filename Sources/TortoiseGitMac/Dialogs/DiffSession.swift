import AppKit
import Foundation
import SwiftUI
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
    }

    enum Mode: String, CaseIterable, Identifiable {
        case worktree = "工作区 vs 上次提交"
        case staged = "暂存区 vs 上次提交"
        var id: String { rawValue }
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

    // MARK: 编辑状态

    /// 每个文件的编辑缓冲区（key = 工作树相对路径）。
    /// 按路径而不是"当前文件"存：多文件窗口里来回切换不会丢未保存的修改。
    @Published private(set) var documents: [String: EditableDocument] = [:]
    /// 已改但未保存的行：路径 → 行号(1-based) → 新文本。只影响渲染，不触发 git 重跑。
    @Published private(set) var lineOverrides: [String: [Int: String]] = [:]
    @Published private(set) var isEditingEnabled = false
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
    @Published private(set) var wholeFileBaselineTitle: String = "基线"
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
    }

    var title: String {
        // 空路径 = 在仓库根/空白处右键，比较整个仓库
        let base: String
        if relativePaths.isEmpty {
            if case .commitVsWorktree = target {
                base = "全部文件"
            } else {
                base = "整个仓库"
            }
        } else if relativePaths.count == 1 {
            base = relativePaths[0]
        } else {
            base = "\(root.lastPathComponent)（\(relativePaths.count) 个文件）"
        }
        switch target {
        case .worktreeVsHead:
            return "\(base)（\(mode == .worktree ? "工作区" : "暂存区") ↔ HEAD）"
        case .worktreeVsPrevious:
            return "\(base)（工作区 ↔ 上一版本\(revisionLabel.map { " " + $0 } ?? "")）"
        case .commitVsWorktree(let commit):
            return "\(base)（\(String(commit.prefix(7))) ↔ 工作区）"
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
    }

    /// `path` 为 nil 表示整个仓库。
    private func emptyNotice(for path: String?) -> String? {
        if case .worktreeVsHead = target {
            guard let path else {
                return mode == .worktree ? "工作区没有未提交的改动。" : "暂存区没有待提交的改动。"
            }
            if mode == .worktree {
                let absolute = root.appendingPathComponent(path)
                if !FileManager.default.fileExists(atPath: absolute.path) {
                    return "文件已从磁盘删除，无法显示逐行差异"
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
                    return (.empty, "文件已从磁盘删除，无法显示逐行差异")
                }
            }
            let gitMode: GitRepository.DiffMode = mode == .worktree ? .worktreeVsHead : .indexVsHead
            let diff = try await repository.diff(mode: gitMode, path: path,
                                                 options: mergeState.options,
                                                 contextLines: contextLines)
            return (diff, nil)

        case .worktreeVsPrevious(let targetPath):
            let revision = try await repository.previousVersion(of: targetPath)
            revisionLabel = String(revision.commit.prefix(7))
            baseTreeishForFile = revision.baseTreeish
            let diff = try await repository.diff(mode: .commitVsWorktree(revision.baseTreeish),
                                                 path: targetPath,
                                                 options: mergeState.options,
                                                 contextLines: contextLines)
            let note = revision.existsInBase ? nil : "该文件在上一版本中不存在（新增文件）。"
            return (diff, note)

        case .commitVsWorktree(let commit):
            guard let path else {
                // 整个提交 ↔ 工作区（日志窗口在提交行上右键）
                let diff = try await repository.diff(mode: .commitVsWorktree(commit),
                                                     path: nil,
                                                     options: mergeState.options,
                                                     contextLines: contextLines)
                return (diff, diff.files.isEmpty ? "该提交与工作区没有差异。" : nil)
            }
            let comparison = try await repository.compareCommitVsWorktree(
                commit: commit, path: path,
                options: mergeState.options, contextLines: contextLines)
            if comparison.bothMissing {
                return (.empty, "该文件在提交与工作区都不存在。")
            }
            if !comparison.pathInCommit {
                return (comparison.diff, "此文件在该提交中不存在（工作区新增）。")
            }
            if !comparison.pathInWorktree {
                return (comparison.diff, "该文件已从磁盘删除，无法编辑。")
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
        }
    }

    var canEditCurrentFile: Bool {
        allowsWorktreeEditing && currentPath != nil && style == .merge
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

    /// 右栏行内编辑的上下文；未开启编辑时返回 nil（视图行为与只读时完全一致）。
    var inlineEditContext: InlineEditContext? {
        guard isEditingEnabled, canEditCurrentFile else { return nil }
        return InlineEditContext(isEnabled: true,
                                 editingLine: editingLine,
                                 overrides: currentOverrides,
                                 onBegin: { [weak self] line, _ in
                                     self?.beginInlineEdit(line: line)
                                 },
                                 onCommit: { [weak self] line, text, move in
                                     self?.commitInlineEdit(line: line, text: text, move: move)
                                 },
                                 onCancel: { [weak self] in self?.editingLine = nil })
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
            title = "HEAD（基线，只读）"
        case .worktreeVsPrevious:
            revision = baseTreeishForFile
            title = "上一版本 \(revisionLabel ?? "")（基线，只读）"
        case .commitVsWorktree(let commit):
            revision = commit
            title = "\(String(commit.prefix(7)))（基线，只读）"
        }
        guard let revision,
              let data = try? await repository.file(at: revision, path: path) else {
            return ("", "基线不可用")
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
            editingError = "当前没有可以编辑的工作树文件。"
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
                    ? "这是二进制文件，无法进行行编辑。"
                    : "该文件的文字编码无法安全还原（\(file.encoding.displayName)），已禁用编辑。"
                return false
            }
            documents[path] = EditableDocument(file: file)
            if file.mixedLineEndings {
                editingNotice = "该文件混用了多种行尾，保存后会统一为 \(file.lineEnding.displayName)。"
            }
            return true
        } catch let error as WorktreeFileError {
            editingError = error.description
            return false
        } catch {
            editingError = "无法读取该文件，已禁用编辑。（\(error.localizedDescription)）"
            return false
        }
    }

    func beginInlineEdit(line: Int) {
        guard isEditingEnabled, currentPath != nil else { return }
        // 编辑从第 1 列开始：横向滚动偏移若不归零，光标会落在视野外
        mergeState.horizontalOffset = 0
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
                                                               force: force)
            doc.markSaved(saved)
            documents[path] = doc
            lineOverrides[path] = nil
            editingLine = nil
            externalConflictPath = nil
            editingNotice = saved.mixedLineEndings
                ? "已保存，行尾统一为 \(saved.lineEnding.displayName)。" : nil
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
        guard isEditingEnabled, let path = currentPath else { return }
        Task { await prepareDocument(for: path) }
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
        alert.messageText = "有未保存的修改"
        alert.informativeText = "工作树文件的修改还没保存，直接关闭会丢失这些改动。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "保存并关闭")
        alert.addButton(withTitle: "放弃修改")
        alert.addButton(withTitle: "取消")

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
        alert.messageText = "有未保存的修改"
        alert.informativeText = "「\(title)」里还有没保存的改动，退出后会丢失。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "仍然退出")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
