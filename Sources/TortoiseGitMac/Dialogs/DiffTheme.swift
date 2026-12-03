import SwiftUI
import TGitKit

/// 双栏差异视图的配色入口。
///
/// 实际取值都在 `Palette`：差异视图、日志、同步、提交这些窗口的「新增绿 / 删除红 /
/// 重命名蓝」必须是同一个颜色，否则并排看两个窗口会觉得是两套系统。
/// 这里只保留差异视图特有的语义命名，值全部转发，改配色只需动 `Palette` 一处。
enum DiffTheme {
    // MARK: - 行背景

    /// 删除行（旧文件侧）
    static let deletedBackground = Palette.deletedBackground
    /// 新增行（新文件侧）
    static let addedBackground = Palette.addedBackground
    /// 配对行缺失一侧的填充
    static let emptyCellFill = Palette.emptyCellFill

    // MARK: - 词级高亮（比整行更深，标出具体改动的词）

    static let inlineDeleted = Palette.inlineDeleted
    static let inlineAdded = Palette.inlineAdded

    // MARK: - 文本颜色

    static let addedText = Palette.addedText
    static let deletedText = Palette.deletedText
    static let renameText = Palette.renamedText
    static let modifiedText = Palette.modifiedText

    /// 空白字符标记（`·` 与 `→`）。用中性灰，既能看见又不至于把代码本身淹没。
    static let whitespaceMarker = Color(nsColor: .tertiaryLabelColor)

    // MARK: - 查找高亮

    static let findHighlight = Palette.findHighlight
    /// 当前命中的那一个，加深以便区分
    static let findHighlightCurrent = Palette.findHighlightCurrent

    // MARK: - hunk 头

    static let hunkHeaderText = Palette.hunkHeaderText
    static let hunkHeaderBackground = Palette.hunkHeaderBackground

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
