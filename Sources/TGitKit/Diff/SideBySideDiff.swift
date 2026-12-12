import Foundation
import TGitCore

/// side-by-side 双栏差异模型。在 `UnifiedDiff` 之上构建：
/// 把 hunk 内的删除/新增行按位置配对成一行双格，供 TortoiseGitMerge 式视图渲染。
///
/// 解析器（`UnifiedDiffParser`）输出保持不变，这里只做配对与行内高亮标注。
public struct SideBySideDiff: Sendable {
    public let files: [FileSideBySide]

    public static let empty = SideBySideDiff(files: [])

    public var isEmpty: Bool { files.isEmpty }

    /// 单文件双栏渲染的行数上限。超过则截断并追加提示行，防止 LazyVStack 被万级行卡死。
    static let maxRows = 20_000

    public static func build(from diff: UnifiedDiff, options: DiffOptions = .default) -> SideBySideDiff {
        SideBySideDiff(files: diff.files.map { FileSideBySide(file: $0, options: options) })
    }
}

public struct FileSideBySide: Sendable, Identifiable {
    public let file: FileDiff
    /// 跨 hunk 展平后的行，顺序稳定（hunk 头行 + 内容行）
    public let rows: [DiffRow]
    /// 每个原始 hunk 在 `rows` 中的范围（含 hunk 头行）
    public let hunkRanges: [Range<Int>]

    public var id: String { file.id }
    public var changeGroupCount: Int {
        rows.compactMap(\.changeGroup).max().map { $0 + 1 } ?? 0
    }

    init(file: FileDiff, options: DiffOptions) {
        self.file = file

        var rows: [DiffRow] = []
        var hunkRanges: [Range<Int>] = []
        var nextChangeGroup = 0

        func append(_ row: DiffRow) {
            rows.append(row)
        }

        for (hunkIndex, hunk) in file.hunks.enumerated() {
            let hunkID = "\(hunkIndex)"
            let rangeStart = rows.count

            append(DiffRow(kind: .hunkHeader, left: nil, right: nil,
                           header: hunk.section.isEmpty ? hunk.header : hunk.header + "  " + hunk.section,
                           hunkID: hunkID, changeGroup: nil, rowID: "\(file.id)-h\(hunkIndex)-header"))

            var pendingDeletions: [DiffLine] = []
            var pendingAdditions: [DiffLine] = []
            var pendingDeletionMarker = false
            var pendingAdditionMarker = false

            func flush() {
                guard !pendingDeletions.isEmpty || !pendingAdditions.isEmpty else { return }
                let group = nextChangeGroup
                nextChangeGroup += 1
                let count = max(pendingDeletions.count, pendingAdditions.count)
                for i in 0..<count {
                    let leftLine = i < pendingDeletions.count ? pendingDeletions[i] : nil
                    let rightLine = i < pendingAdditions.count ? pendingAdditions[i] : nil
                    var left = leftLine.map {
                        SideCell(line: $0, displayKind: .deleted,
                                 noNewline: pendingDeletionMarker && i == pendingDeletions.count - 1,
                                 inlineTokens: [])
                    }
                    var right = rightLine.map {
                        SideCell(line: $0, displayKind: .added,
                                 noNewline: pendingAdditionMarker && i == pendingAdditions.count - 1,
                                 inlineTokens: [])
                    }
                    // 两侧都有内容时计算词级高亮；单侧（纯删/纯增）整行涂色即可
                    if leftLine != nil, rightLine != nil {
                        let inline = InlineDiffer.diff(leftLine!.text, rightLine!.text,
                                                       options: options.inlineComparisonOptions)
                        left?.inlineTokens = inline.left
                        right?.inlineTokens = inline.right
                    }
                    append(DiffRow(kind: .changed, left: left, right: right, header: nil,
                                   hunkID: hunkID, changeGroup: group,
                                   rowID: "\(file.id)-h\(hunkIndex)-g\(group)-i\(i)",
                                   whitespaceOnly: Self.isWhitespaceOnlyChange(leftLine, rightLine)))
                }
                pendingDeletions.removeAll(keepingCapacity: true)
                pendingAdditions.removeAll(keepingCapacity: true)
                pendingDeletionMarker = false
                pendingAdditionMarker = false
            }

            for line in hunk.lines {
                switch line.kind {
                case .context:
                    flush()
                    let cell = SideCell(line: line, displayKind: .context,
                                        noNewline: false, inlineTokens: [])
                    append(DiffRow(kind: .context, left: cell, right: cell, header: nil,
                                   hunkID: hunkID, changeGroup: nil,
                                   rowID: "\(file.id)-h\(hunkIndex)-c\(line.newLine ?? 0)"))
                case .deletion:
                    pendingDeletions.append(line)
                case .addition:
                    pendingAdditions.append(line)
                case .marker:
                    // `\ No newline at end of file`：挂到紧邻前一行，不产生幽灵行。
                    // git 总是先删后增输出，marker 紧跟它所指的那一行——
                    // 所以有未配对的新增行时优先认定是新增侧的。
                    if !pendingAdditions.isEmpty {
                        pendingAdditionMarker = true
                    } else if !pendingDeletions.isEmpty {
                        pendingDeletionMarker = true
                    } else if let last = rows.last, last.kind == .context {
                        // marker 出现在上下文行后（罕见），挂到该行
                        rows[rows.count - 1].left?.noNewline = true
                        rows[rows.count - 1].right?.noNewline = true
                    }
                }
            }
            flush()

            hunkRanges.append(rangeStart..<rows.count)
        }

        if rows.count > SideBySideDiff.maxRows {
            var truncated = Array(rows.prefix(SideBySideDiff.maxRows))
            truncated.append(DiffRow(kind: .marker, left: nil, right: nil,
                                     header: L10n.t("diff.truncated", "内容过长，仅显示前 %d 行", [SideBySideDiff.maxRows]),
                                     hunkID: "truncated", changeGroup: nil,
                                     rowID: "\(file.id)-truncated"))
            self.rows = truncated
        } else {
            self.rows = rows
        }
        self.hunkRanges = hunkRanges
    }

    /// 这一对行是否只有空白差异（缩进、Tab/空格、行尾空格）。
    ///
    /// 对应 TortoiseGitMerge 行号槽里的白色空心圆：代码被重排（比如长行拆成多行、
    /// 或制表符换成空格）时会出现大量这种行，标出来就不用逐行核对。
    /// 判定方法：去掉两行里所有空白字符后仍然完全相同。
    static func isWhitespaceOnlyChange(_ left: DiffLine?, _ right: DiffLine?) -> Bool {
        guard let left, let right, left.text != right.text else { return false }
        return left.text.filter { !$0.isWhitespace } == right.text.filter { !$0.isWhitespace }
    }

    /// 第一个差异块的编号（导航默认落点）。
    public var firstChangeGroup: Int? {
        rows.first(where: { $0.changeGroup != nil })?.changeGroup
    }
}

public struct DiffRow: Sendable, Identifiable {
    public enum Kind: Sendable {
        case context
        case changed
        /// 截断提示（hunk 头也用 `hunkHeader` 承载文本，见 `header`）
        case marker
        case hunkHeader
    }

    public let kind: Kind
    /// 旧文件侧（nil = 该侧无内容，渲染为空白格）
    public var left: SideCell?
    /// 新文件侧
    public var right: SideCell?
    /// hunk 头行 / 截断提示行要显示的文本
    public let header: String?
    public let hunkID: String
    /// 连续变更块编号（0 起，跨 hunk 递增），导航用；context/hunk 头为 nil
    public let changeGroup: Int?
    /// 稳定 ID：options 切换重建后 ScrollViewReader 仍能定位
    public let rowID: String
    /// 这一行只有空白变化（渲染为行号槽里的白色空心圆）
    public var whitespaceOnly: Bool = false

    public var id: String { rowID }
}

public struct SideCell: Sendable {
    public enum DisplayKind: Sendable {
        case context
        case deleted
        case added
        case empty
    }

    public let line: DiffLine
    public let displayKind: DisplayKind
    /// `\ No newline at end of file`：渲染为行尾提示
    public var noNewline: Bool
    /// 词级高亮 token（仅配对行计算；单侧行整行涂色）
    public var inlineTokens: [InlineToken]
}

public struct InlineToken: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case same
        case changed
    }

    public let text: String
    public let kind: Kind

    public init(text: String, kind: Kind) {
        self.text = text
        self.kind = kind
    }
}
