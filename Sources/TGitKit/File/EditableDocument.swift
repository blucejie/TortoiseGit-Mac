import Foundation

/// 一次行级修改，可逆。
///
/// 用"编辑动作"而不是"全文件快照"做撤销：差异窗口里一次只改一行，
/// 快照式撤销会把上万行的数组复制一份，连续编辑时内存会很难看。
public enum LineEdit: Sendable, Equatable {
    case replace(index: Int, old: String, new: String)
    case insert(index: Int, text: String)
    case delete(index: Int, old: String)

    public var inverse: LineEdit {
        switch self {
        case let .replace(index, old, new):
            return .replace(index: index, old: new, new: old)
        case let .insert(index, text):
            return .delete(index: index, old: text)
        case let .delete(index, old):
            return .insert(index: index, text: old)
        }
    }

    /// 受影响的行号（0-based），供界面定位。
    public var index: Int {
        switch self {
        case let .replace(index, _, _): return index
        case let .insert(index, _): return index
        case let .delete(index, _): return index
        }
    }
}

/// 工作树文件的编辑缓冲区。
///
/// 只保存"当前行数组 + 基线行数组"，脏标记通过比较两者得出；不内置撤销栈，
/// 由窗口的 `UndoManager` 注册 `LineEdit.inverse` 完成撤销（整文件编辑则交给 `NSTextView` 原生撤销）。
///
/// 行号约定：对外一律 **0-based**，差异视图里的 `DiffLine.newLine` 是 1-based，换算在 UI 层做。
public struct EditableDocument: Sendable {
    public private(set) var file: WorktreeTextFile
    public private(set) var lines: [String]
    public private(set) var hasTrailingNewline: Bool

    private var baselineLines: [String]
    private var baselineTrailingNewline: Bool

    public init(file: WorktreeTextFile) {
        self.file = file
        self.lines = file.lines
        self.hasTrailingNewline = file.hasTrailingNewline
        self.baselineLines = file.lines
        self.baselineTrailingNewline = file.hasTrailingNewline
    }

    public var isDirty: Bool {
        lines != baselineLines || hasTrailingNewline != baselineTrailingNewline
    }

    public var lineCount: Int { lines.count }

    /// 文件是否允许保存：二进制、有损编码一律拒绝。
    public var canSave: Bool { file.isEditable }

    public var text: String {
        var value = lines.joined(separator: "\n")
        if hasTrailingNewline, !lines.isEmpty { value += "\n" }
        return value
    }

    public func line(at index: Int) -> String? {
        guard lines.indices.contains(index) else { return nil }
        return lines[index]
    }

    // MARK: - 行编辑

    /// 改写一行。文本没变时返回 nil（不产生撤销项，也不会标脏）。
    @discardableResult
    public mutating func replaceLine(at index: Int, with text: String) -> LineEdit? {
        guard lines.indices.contains(index) else { return nil }
        let old = lines[index]
        guard old != text else { return nil }
        lines[index] = text
        return .replace(index: index, old: old, new: text)
    }

    @discardableResult
    public mutating func insertLine(_ text: String, at index: Int) -> LineEdit {
        let position = min(max(index, 0), lines.count)
        lines.insert(text, at: position)
        return .insert(index: position, text: text)
    }

    @discardableResult
    public mutating func deleteLine(at index: Int) -> LineEdit? {
        guard lines.indices.contains(index) else { return nil }
        let old = lines.remove(at: index)
        return .delete(index: index, old: old)
    }

    /// 整文件替换（整文件编辑模式用）。
    public mutating func setText(_ text: String, trailingNewline: Bool? = nil) {
        let (newLines, detectedTrailing) = WorktreeFileCodec.splitLines(
            WorktreeFileCodec.normalize(text))
        lines = newLines
        hasTrailingNewline = trailingNewline ?? detectedTrailing
    }

    // MARK: - 撤销 / 还原

    public mutating func apply(_ edit: LineEdit) {
        switch edit {
        case let .replace(index, _, new):
            if lines.indices.contains(index) { lines[index] = new }
        case let .insert(index, text):
            lines.insert(text, at: min(max(index, 0), lines.count))
        case let .delete(index, _):
            if lines.indices.contains(index) { lines.remove(at: index) }
        }
    }

    public mutating func revert(_ edit: LineEdit) {
        apply(edit.inverse)
    }

    public mutating func revertToBaseline() {
        lines = baselineLines
        hasTrailingNewline = baselineTrailingNewline
    }

    /// 保存成功后把当前状态当成新基线（否则保存完仍然是脏的）。
    public mutating func markSaved(_ saved: WorktreeTextFile) {
        file = saved
        lines = saved.lines
        hasTrailingNewline = saved.hasTrailingNewline
        baselineLines = saved.lines
        baselineTrailingNewline = saved.hasTrailingNewline
    }
}
