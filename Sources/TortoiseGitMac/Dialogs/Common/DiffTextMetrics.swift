import AppKit

/// 关闭换行时，用来算每栏横向滚动范围的文本宽度。
///
/// 为什么不用逐行 `NSString.size`：整文件模式下可能有上万行，逐行测量要几百毫秒，
/// 而每栏只需要「最宽那一行」的宽度。这里先按等宽字体的列数（CJK 算 2 列、tab 算 4 列）
/// 估一遍挑出候选，再用真实字体精确测量前几名——既快，又不会把中文行算窄导致结尾被切。
enum DiffTextMetrics {
    static let fontSize: CGFloat = 11.5

    static let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)

    /// 半角字符的宽度（等宽字体下所有 ASCII 一样宽）
    static let advance: CGFloat = {
        ("0" as NSString).size(withAttributes: [.font: font]).width
    }()

    /// 单行文本的行高。
    ///
    /// 行内编辑器（NSTextField）必须用这个高度，才能和相邻的 `Text` 行严丝合缝；
    /// 差一个点都会在编辑时看到整行上下跳动。
    static var lineHeight: CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    /// 需要精确测量的候选行数
    private static let candidateCount = 8

    /// 一行文本占多少「列」
    static func columns(of text: String) -> Int {
        var count = 0
        for scalar in text.unicodeScalars {
            if scalar == "\t" {
                count += 4
            } else if scalar.value >= 0x2E80 {
                // CJK / 假名 / 谚文 / 全角标点：按两列算
                count += 2
            } else {
                count += 1
            }
        }
        return count
    }

    /// 一组行里最宽的那一行有多宽（点）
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
