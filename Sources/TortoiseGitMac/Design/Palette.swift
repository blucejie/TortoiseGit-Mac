import AppKit
import SwiftUI

/// 全局语义配色。
///
/// 为什么不用 `Color(red:green:blue:)` 写字面值：那些值全是在浅色背景上挑的。
/// 深色模式下 0.11/0.55/0.24 这种绿会糊成一片深墨绿，0.29/0.36/0.52 的 hunk 头
/// 几乎和背景同色。这里用 `NSColor(name:dynamicProvider:)` 同时给出两套值，
/// 由 AppKit 在绘制时按视图的 `effectiveAppearance` 解析——
/// 调用点仍然只写 `Palette.addedText`，不需要在几十个视图里判断 `colorScheme`。
///
/// 两个约定：
/// 1. 浅色值保持不变，改动不影响现有截图与用户习惯；
/// 2. 深色不是简单提亮，还整体抬了透明度（深底上 0.13 的色块根本看不出来）。
enum Palette {

    // MARK: - 状态文字

    /// 新增 / 成功
    static let addedText = dynamic(rgba(0.11, 0.55, 0.24),
                                   rgba(0.40, 0.87, 0.56))
    /// 删除 / 失败
    static let deletedText = dynamic(rgba(0.72, 0.16, 0.19),
                                     rgba(1.00, 0.47, 0.45))
    /// 重命名 / 未跟踪 / 远程分支
    static let renamedText = dynamic(rgba(0.16, 0.40, 0.68),
                                     rgba(0.50, 0.72, 1.00))
    /// 修改 / 警告 / 标签
    static let modifiedText = dynamic(rgba(0.80, 0.48, 0.10),
                                      rgba(1.00, 0.72, 0.30))
    /// 合并提交 / 子模块
    static let mergedText = dynamic(rgba(0.45, 0.28, 0.62),
                                    rgba(0.80, 0.65, 1.00))

    // MARK: - 差异行底色

    static let addedBackground = dynamic(rgba(0.13, 0.60, 0.28, 0.14),
                                         rgba(0.20, 0.75, 0.40, 0.24))
    static let deletedBackground = dynamic(rgba(0.78, 0.20, 0.22, 0.13),
                                           rgba(0.95, 0.35, 0.35, 0.22))

    // MARK: - 词级高亮（比整行更深，标出具体改动的词）

    static let inlineAdded = dynamic(rgba(0.13, 0.60, 0.28, 0.34),
                                     rgba(0.25, 0.80, 0.45, 0.42))
    static let inlineDeleted = dynamic(rgba(0.78, 0.20, 0.22, 0.32),
                                       rgba(0.95, 0.35, 0.35, 0.40))

    /// 配对行缺失一侧的填充（对应 TortoiseGitMerge 的灰色空格）
    static let emptyCellFill = Color(nsColor: .controlBackgroundColor).opacity(0.5)

    // MARK: - hunk 头

    static let hunkHeaderText = dynamic(rgba(0.29, 0.36, 0.52),
                                        rgba(0.64, 0.74, 0.98))
    static let hunkHeaderBackground = dynamic(rgba(0.29, 0.36, 0.52, 0.10),
                                              rgba(0.55, 0.66, 0.95, 0.16))

    // MARK: - 查找高亮

    /// 深色下不加深底色而是压低不透明度：底色一浓，浅色正文就压不住了。
    static let findHighlight = dynamic(rgba(1.00, 0.92, 0.23, 0.45),
                                       rgba(1.00, 0.85, 0.25, 0.30))
    static let findHighlightCurrent = dynamic(rgba(1.00, 0.58, 0.00, 0.55),
                                              rgba(1.00, 0.62, 0.15, 0.42))

    // MARK: - 图谱泳道

    /// 泳道配色来自 `CommitGraph.palette`，是纯数据（Double 三元组），不带外观信息。
    /// 深色下把每条线往白色混一点：色相不变，暗底上的细线才看得清。
    static func lane(_ r: Double, _ g: Double, _ b: Double) -> Color {
        let base = NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
        let brightened = base.blended(withFraction: 0.24, of: .white) ?? base
        return Color(nsColor: NSColor(name: nil) { appearance in
            isDark(appearance) ? brightened : base
        })
    }

    // MARK: - 工具

    static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    private static func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat,
                             _ a: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    /// 动态色。名字传 nil：这些颜色是代码内部的语义常量，不需要进 `NSColor` 的命名表。
    private static func dynamic(_ light: NSColor, _ dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            isDark(appearance) ? dark : light
        })
    }
}
