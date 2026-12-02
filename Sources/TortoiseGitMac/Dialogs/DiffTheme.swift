import SwiftUI
import TGitKit

/// 双栏差异视图的统一配色与图标。
/// 集中管理，保证独立窗口与各处内嵌预览的观感一致。
enum DiffTheme {
    // MARK: - 行背景

    /// 删除行（旧文件侧）
    static let deletedBackground = Color(red: 0.78, green: 0.20, blue: 0.22).opacity(0.13)
    /// 新增行（新文件侧）
    static let addedBackground = Color(red: 0.13, green: 0.60, blue: 0.28).opacity(0.14)
    /// 配对行缺失一侧的填充（对应 TortoiseGitMerge 的灰色空格）
    static let emptyCellFill = Color(nsColor: .controlBackgroundColor).opacity(0.5)

    // MARK: - 词级高亮（比整行更深，标出具体改动的词）

    static let inlineDeleted = Color(red: 0.78, green: 0.20, blue: 0.22).opacity(0.32)
    static let inlineAdded = Color(red: 0.13, green: 0.60, blue: 0.28).opacity(0.34)

    // MARK: - 文本颜色

    static let addedText = Color(red: 0.11, green: 0.55, blue: 0.24)
    static let deletedText = Color(red: 0.72, green: 0.16, blue: 0.19)
    static let renameText = Color(red: 0.16, green: 0.40, blue: 0.68)
    static let modifiedText = Color(red: 0.80, green: 0.48, blue: 0.10)

    /// 空白字符标记（`·` 与 `→`）。用中性灰，既能看见又不至于把代码本身淹没。
    static let whitespaceMarker = Color(nsColor: .tertiaryLabelColor)

    // MARK: - 查找高亮

    static let findHighlight = Color.yellow.opacity(0.45)
    /// 当前命中的那一个，加深以便区分
    static let findHighlightCurrent = Color.orange.opacity(0.55)

    // MARK: - hunk 头

    static let hunkHeaderText = Color(red: 0.29, green: 0.36, blue: 0.52)
    static let hunkHeaderBackground = Color(red: 0.29, green: 0.36, blue: 0.52).opacity(0.10)

    // MARK: - 图标

    static func iconName(for file: FileDiff) -> String {
        if file.isNew { return "plus.circle.fill" }
        if file.isDeleted { return "minus.circle.fill" }
        if file.isRename { return "arrow.right.circle.fill" }
        return "pencil.circle.fill"
    }

    static func iconColor(for file: FileDiff) -> Color {
        if file.isNew { return addedText }
        if file.isDeleted { return deletedText }
        if file.isRename { return renameText }
        return modifiedText
    }
}
