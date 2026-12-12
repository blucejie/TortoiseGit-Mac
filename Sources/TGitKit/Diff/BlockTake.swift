import Foundation
import TGitCore

/// 「逐块采用」的几种方式。对应 TortoiseGitMerge 右键菜单里的
/// `Use text block from 'theirs'` / `Use both text blocks (this one first/last)`。
public enum BlockTake: String, CaseIterable, Identifiable, Sendable {
    /// 整块换成对面（左栏）的文本——在这一块上等同于「撤销本次改动」
    case left
    /// 两边都要，左栏（旧）在前
    case bothLeftFirst
    /// 两边都要，右栏（新）在前
    case bothRightFirst

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .left: return L10n.t("diff.block.takeLeft", "采用左栏这一块（旧版本）")
        case .bothLeftFirst: return L10n.t("diff.block.bothLeftFirst", "两边都要（旧在前）")
        case .bothRightFirst: return L10n.t("diff.block.bothRightFirst", "两边都要（新在前）")
        }
    }
}

/// 把一个变更块应用到工作树缓冲区。
///
/// 单独成纯函数是为了能脱离 UI 测试：这里的行号换算（1-based 差异行号 →
/// 0-based 缓冲区下标）是整块操作里最容易算错的地方。
public enum DiffBlockApplier {
    /// - Returns: 是否真的改了内容
    public static func apply(group: Int, mode: BlockTake,
                             file: FileSideBySide,
                             to doc: inout EditableDocument) -> Bool {
        let rows = file.rows.filter { $0.changeGroup == group }
        guard !rows.isEmpty else { return false }

        let leftTexts = rows.compactMap { $0.left?.line.text }
        let rightTexts = rows.compactMap { $0.right?.line.text }
        let rightLineNumbers = rows.compactMap { $0.right?.line.newLine }

        let replacement: [String]
        switch mode {
        case .left: replacement = leftTexts
        case .bothLeftFirst: replacement = leftTexts + rightTexts
        case .bothRightFirst: replacement = rightTexts + leftTexts
        }

        if let first = rightLineNumbers.first, let last = rightLineNumbers.last {
            return doc.replace(lines: (first - 1)..<last, with: replacement)
        }
        // 纯删除块（旧文件有、新文件没有）没有右侧行号可替换，插到上一行之后
        return doc.insert(lines: replacement,
                          at: lastRightLineNumber(before: group, file: file))
    }

    /// 该块之前最后一条右侧行的行号（1-based）。0 表示插到文件开头。
    static func lastRightLineNumber(before group: Int, file: FileSideBySide) -> Int {
        var result = 0
        for row in file.rows {
            if row.changeGroup == group { break }
            if let line = row.right?.line.newLine { result = line }
        }
        return result
    }
}
