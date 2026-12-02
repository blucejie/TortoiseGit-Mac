import AppKit

/// 差异视图的字体度量：字号、Tab 宽度、行高、单字符宽度。
///
/// 之前这里是写死的 11.5pt。改成可配置后仍然集中在一处：视图层只读静态值，
/// 由 `apply(fontSize:tabWidth:)` 一次性重算派生量（advance / lineHeight），
/// 避免每个 View 各自算一遍导致行高错位。
///
/// 为什么用全局静态而不是逐视图传值：行内编辑器（NSTextField）必须和相邻
/// `Text` 行严丝合缝，两者的字体必须是**同一个实例**；如果逐层传，很容易出现
/// 一边用了旧字号、一边用了新字号，编辑时整行会上下跳一个像素。
///
/// 可变静态量只允许在主线程访问（全部调用点都在 SwiftUI 视图或 `@MainActor`
/// 的 session 里）。用 `nonisolated(unsafe)` 而不是给整个类型加 `@MainActor`，
/// 是因为 `@State` 的默认值在视图的 nonisolated 初始化里求值，加了隔离
/// 反而会让设置界面编译不过。
enum DiffTextMetrics {
    static let defaultFontSize: CGFloat = 11.5
    static let defaultTabWidth = 4

    /// 设置界面的字号档位（与系统等宽字体协调，不提供任意值以免出现亚像素发虚）
    static let availableFontSizes: [CGFloat] = [10.5, 11.5, 13, 15]
    static let availableTabWidths: [Int] = [2, 4, 8]

    nonisolated(unsafe) private(set) static var fontSize: CGFloat = defaultFontSize
    nonisolated(unsafe) private(set) static var tabWidth: Int = defaultTabWidth
    nonisolated(unsafe) private(set) static var font = NSFont.monospacedSystemFont(ofSize: defaultFontSize,
                                                                                  weight: .regular)
    /// 半角字符的宽度（等宽字体下所有 ASCII 一样宽）
    nonisolated(unsafe) private(set) static var advance: CGFloat = measureAdvance(font)
    /// 单行文本的行高。
    ///
    /// 行内编辑器（NSTextField）必须用这个高度，才能和相邻的 `Text` 行严丝合缝；
    /// 差一个点都会在编辑时看到整行上下跳动。
    nonisolated(unsafe) private(set) static var lineHeight: CGFloat = measureLineHeight(font)

    static func apply(fontSize size: CGFloat, tabWidth width: Int) {
        let clampedSize = availableFontSizes.contains(size) ? size : defaultFontSize
        let clampedWidth = availableTabWidths.contains(width) ? width : defaultTabWidth
        guard clampedSize != fontSize || clampedWidth != tabWidth else { return }
        fontSize = clampedSize
        tabWidth = clampedWidth
        font = NSFont.monospacedSystemFont(ofSize: clampedSize, weight: .regular)
        advance = measureAdvance(font)
        lineHeight = measureLineHeight(font)
    }

    private static func measureAdvance(_ font: NSFont) -> CGFloat {
        ("0" as NSString).size(withAttributes: [.font: font]).width
    }

    private static func measureLineHeight(_ font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    /// 需要精确测量的候选行数
    private static let candidateCount = 8

    /// 一行文本占多少「列」
    static func columns(of text: String) -> Int {
        var count = 0
        for scalar in text.unicodeScalars {
            count += scalar == "\t" ? tabWidth : columnWidth(of: scalar)
        }
        return count
    }

    /// 单个标量占几列：CJK / 假名 / 谚文 / 全角标点算两列
    private static func columnWidth(of scalar: Unicode.Scalar) -> Int {
        scalar.value >= 0x2E80 ? 2 : 1
    }

    /// 一组行里最宽的那一行有多宽（点）
    ///
    /// 为什么不用逐行 `NSString.size`：整文件模式下可能有上万行，逐行测量要几百毫秒，
    /// 而每栏只需要「最宽那一行」的宽度。这里先按等宽字体的列数估一遍挑出候选，
    /// 再用真实字体精确测量前几名——既快，又不会把中文行算窄导致结尾被切。
    static func maxWidth(of texts: [String]) -> CGFloat {
        var widestColumns = 0
        var candidates: [(columns: Int, text: String)] = []

        for text in texts {
            let c = columns(of: text)
            guard c > 0 else { continue }
            widestColumns = max(widestColumns, c)

            if candidates.count < candidateCount {
                candidates.append((c, text))
                candidates.sort { $0.columns > $1.columns }
            } else if let last = candidates.last, c > last.columns {
                candidates[candidates.count - 1] = (c, text)
                candidates.sort { $0.columns > $1.columns }
            }
        }

        guard widestColumns > 0 else { return 0 }
        var width = CGFloat(widestColumns) * advance
        for candidate in candidates {
            width = max(width, measure(candidate.text))
        }
        return width
    }

    private static func measure(_ text: String) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }
}

// MARK: - 空白字符可视化

extension DiffTextMetrics {
    /// 把一行文本切成「普通字符 / 空白标记」的片段，供渲染时给标记单独上色。
    ///
    /// 用字符替换（空格 → `·`、Tab → `→` + 空格）而不是叠加绘制，是因为换行开启时
    /// 列位置会被折行打断，按列偏移叠层画必然会错位。代价是开启显示空白期间
    /// 从差异视图复制文本会带上标记字符——所以这个开关默认关闭。
    static func whitespaceSegments(_ text: String) -> [(piece: String, isMarker: Bool)] {
        guard !text.isEmpty else { return [] }
        var result: [(piece: String, isMarker: Bool)] = []
        var pending = ""
        var column = 0

        func flushPending() {
            guard !pending.isEmpty else { return }
            result.append((pending, false))
            pending = ""
        }

        for character in text {
            if character == " " {
                flushPending()
                result.append(("·", true))
                column += 1
            } else if character == "\t" {
                flushPending()
                // 补到下一个制表位，保持与真实 Tab 相同的列宽
                let width = tabWidth - (column % tabWidth)
                result.append(("→" + String(repeating: " ", count: max(0, width - 1)), true))
                column += width
            } else {
                pending.append(character)
                for scalar in character.unicodeScalars {
                    column += columnWidth(of: scalar)
                }
            }
        }
        flushPending()
        return result
    }
}
