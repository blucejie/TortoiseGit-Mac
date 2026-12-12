import AppKit
import TGitCore

/// 角标图形**代码绘制**，不复用 TortoiseGit 的 .ico/.icns。
///
/// 两个原因：
/// 1. 上游资源是 GPL-2.0，二进制资源同样是衍生作品，直接拿来会传染授权；
/// 2. setBadgeImage 最终会把图叠到图标右下角，icns 的多分辨率包在这里没用，
///    代码绘制反而能保证 @1x/@2x 都锐利。
enum BadgeImageCache {
    struct Style {
        let color: NSColor
        let glyph: String
    }

    static func style(for state: OverlayState) -> Style? {
        switch state {
        case .normal:
            return nil
        case .conflicted:
            return Style(color: NSColor(srgbRed: 0.898, green: 0.282, blue: 0.302, alpha: 1), glyph: "!")
        case .deleted:
            return Style(color: NSColor(srgbRed: 0.741, green: 0.153, blue: 0.153, alpha: 1), glyph: "\u{00D7}")
        case .modified:
            return Style(color: NSColor(srgbRed: 0.960, green: 0.650, blue: 0.137, alpha: 1), glyph: "\u{25CF}")
        case .added:
            return Style(color: NSColor(srgbRed: 0.184, green: 0.659, blue: 0.310, alpha: 1), glyph: "+")
        case .unversioned:
            return Style(color: NSColor(srgbRed: 0.184, green: 0.435, blue: 0.922, alpha: 1), glyph: "?")
        case .ignored:
            return Style(color: NSColor(srgbRed: 0.541, green: 0.541, blue: 0.557, alpha: 1), glyph: "\u{2013}")
        case .readOnly:
            return Style(color: NSColor(srgbRed: 0.400, green: 0.400, blue: 0.420, alpha: 1), glyph: "R")
        case .external:
            return Style(color: NSColor(srgbRed: 0.557, green: 0.267, blue: 0.678, alpha: 1), glyph: "\u{2197}")
        }
    }

    /// Finder 用作无障碍提示文本，必须本地化。
    static func label(for state: OverlayState) -> String {
        switch state {
        case .normal: return L10n.t("badge.state.normal", "正常")
        case .modified: return L10n.t("badge.state.modified", "已修改")
        case .added: return L10n.t("badge.state.added", "已添加到索引")
        case .deleted: return L10n.t("badge.state.deleted", "已删除")
        case .conflicted: return L10n.t("badge.state.conflicted", "冲突")
        case .unversioned: return L10n.t("badge.state.unversioned", "未跟踪")
        case .ignored: return L10n.t("badge.state.ignored", "已忽略")
        case .readOnly: return L10n.t("badge.state.readOnly", "只读")
        case .external: return L10n.t("badge.state.external", "子模块已变更")
        }
    }

    static func image(for state: OverlayState, pointSize: CGFloat = 16) -> NSImage? {
        guard let style = style(for: state) else { return nil }

        let image = NSImage(size: NSSize(width: pointSize, height: pointSize))
        // 1x 与 2x 各画一份，保证 Retina 下不糊
        for scale in [1, 2] {
            let pixels = Int(pointSize) * scale
            if let rep = bitmap(style: style, pixels: pixels, pointSize: pointSize) {
                image.addRepresentation(rep)
            }
        }
        return image
    }

    private static func bitmap(style: Style, pixels: Int, pointSize: CGFloat) -> NSBitmapImageRep? {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }

        rep.size = NSSize(width: pointSize, height: pointSize)

        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        context.shouldAntialias = true

        // 画满整个画布：Finder 负责定位，我们只保证图形本身清晰
        let inset: CGFloat = 0.5
        let rect = NSRect(x: inset, y: inset,
                          width: pointSize - inset * 2,
                          height: pointSize - inset * 2)
        let path = NSBezierPath(roundedRect: rect, xRadius: 3.2, yRadius: 3.2)

        style.color.setFill()
        path.fill()

        NSColor.white.withAlphaComponent(0.92).setStroke()
        path.lineWidth = 1
        path.stroke()

        let font = NSFont.systemFont(ofSize: 9.5, weight: .bold)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
        ]
        let text = NSAttributedString(string: style.glyph, attributes: attributes)
        let size = text.size()
        text.draw(at: NSPoint(x: rect.midX - size.width / 2,
                              y: rect.midY - size.height / 2))

        NSGraphicsContext.restoreGraphicsState()
        return rep
    }
}
