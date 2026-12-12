import AppKit
import SwiftUI
import TGitCore

/// 字号体系。
///
/// 之前全项目 500 多处写死 `.font(.system(size: 10))`：想整体调大一号只能全库搜替换，
/// 而且中文在 10pt 上确实挤。这里把「基准字号 → 实际字号」的换算收在一处，
/// 页面代码仍然按设计稿写基准值（10 / 10.5 / 11…），最终大小由用户选的档位决定。
///
/// 三个档位：
/// - 紧凑：基准值原样，给习惯 TortoiseGit 桌面密度的人；
/// - 标准（默认）：整体约 +1pt——上一次实测 10pt 中文在 Retina 上偏挤；
/// - 舒适：约 +2pt，外接显示器或视力不佳时用。
///
/// 缩放结果按半点对齐：`9.81 → 10`、`10.9 → 11`。亚像素字号会让 SF 的正文发虚，
/// 这也是 `DiffTextMetrics` 只提供固定档位的原因，保持一致。
enum TGType {

    enum TextSize: String, CaseIterable, Identifiable {
        case compact, standard, comfortable

        var id: String { rawValue }

        var title: String {
            switch self {
            case .compact: return L10n.t("settings.textSize.compact", "紧凑")
            case .standard: return L10n.t("settings.textSize.standard", "标准")
            case .comfortable: return L10n.t("settings.textSize.comfortable", "舒适")
            }
        }

        /// 相对基准字号的倍率
        var scale: CGFloat {
            switch self {
            case .compact: return 1.0
            case .standard: return 1.09
            case .comfortable: return 1.18
            }
        }
    }

    private static let textSizeKey = "tgit.textSize"

    static var textSize: TextSize {
        get {
            let raw = UserDefaults.standard.string(forKey: textSizeKey) ?? ""
            return TextSize(rawValue: raw) ?? .standard
        }
        set {
            guard newValue != textSize else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: textSizeKey)
            NotificationCenter.default.post(name: .tgTextSizeChanged, object: nil)
        }
    }

    /// 基准字号 → 当前档位下的实际字号。
    ///
    /// 小于 9pt 的基准值是图谱节点里的 `M` 这类装饰性字符，容器是写死直径的小圆，
    /// 跟着缩放会把圆撑破，所以这一档原样返回。
    static func size(_ base: CGFloat) -> CGFloat {
        guard base >= 9 else { return base }
        return (base * textSize.scale * 2).rounded() / 2
    }

    static func font(_ base: CGFloat,
                     weight: Font.Weight = .regular,
                     design: Font.Design = .default) -> Font {
        .system(size: size(base), weight: weight, design: design)
    }

    // MARK: - 常用语义别名
    //
    // 新写的界面优先用这些名字，别再用裸数字：调层次时改这里一处即可。

    /// 区域标题
    static var title: Font { font(13, weight: .semibold) }
    /// 正文
    static var body: Font { font(11.5) }
    /// 次要说明、表格副行
    static var caption: Font { font(10.5) }
    /// 极小字：徽标、计数胶囊
    static var micro: Font { font(9.5) }
    /// 等宽正文（路径、哈希、分支名）
    static var mono: Font { font(11, design: .monospaced) }
    /// 等宽小字（状态栏、诊断信息）
    static var monoCaption: Font { font(9.5, design: .monospaced) }
}

extension Notification.Name {
    /// 字号档位变了。主窗口据此重建整棵视图树；已经打开的独立对话框
    /// 由 `TGType.font` 在下次求值时自然取到新值，无需逐个监听。
    static let tgTextSizeChanged = Notification.Name("tgit.textSizeChanged")
}
