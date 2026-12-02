#!/usr/bin/env swift
//
// 生成 App 图标：一只蓝色的小乌龟，与主界面标题栏里的 accentColor 乌龟同一套配色。
//
// 为什么自己画而不是用 SF Symbol：Apple 的 SF Symbols 许可只允许在 App 界面里使用，
// 明确禁止拿来做 App 图标 / logo。所以这里用 CoreGraphics 画一只几何风格的乌龟。
//
// 画法要点（侧视图）：
//   · 背甲用参数曲线 sin(t)^0.9 生成，底部两腋垂直、顶部圆缓，天然是"龟壳"而不是"馒头"；
//   · 壳沿不用描边，而是「外轮廓填深色 + 内轮廓填渐变」两层，得到的深色镶边厚度可控、
//     四角收得干净，不会出现描边在底部鼓出来的"船底"；
//   · 甲片缝全部画在内壳裁剪区内，端点故意画到轮廓外让裁剪切齐，杜绝悬空的线头；
//   · 缝宽、圆头、透明度统一，横向缝与纵向缝共用一套线宽；
//   · 身体各部件共用同一段竖直渐变区间，同一 y 上颜色一致，相叠处没有色块断裂。
//
// 注意：drawLinearGradient 默认不填充起止点之外的区域。渐变区间没覆盖整条路径时，
// 超出部分会被切成一条直线（看上去像"被削平"），必须带上
// [.drawsBeforeStartLocation, .drawsAfterEndLocation]。
//
// 用法：
//   swift scripts/make-icon.swift            # 重绘 Resources/AppIcon.icns（侧视图）
//   swift scripts/make-icon.swift preview    # 两种视图各导一张 1024 预览到 /tmp 比对
//
// 产物：Resources/AppIcon.iconset/*.png + Resources/AppIcon.icns

import AppKit
import Foundation

let canvas: CGFloat = 1024
let root = URL(fileURLWithPath: CommandLine.arguments[0])
    .deletingLastPathComponent()          // scripts/
    .deletingLastPathComponent()          // 仓库根
let resources = root.appendingPathComponent("Resources", isDirectory: true)
let iconset = resources.appendingPathComponent("AppIcon.iconset", isDirectory: true)

func color(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha)
}

// MARK: - 配色

let inkColor = color(0x0B2A52)          // 眼睛、最深的墨色
let rimTop = color(0x2E6ACB)            // 壳沿（受光侧）
let rimBottom = color(0x1A47A2)         // 壳沿（背光侧）
let shellTop = color(0x78B5FA)          // 壳面渐变顶
let shellBottom = color(0x2E6DE0)       // 壳面渐变底
let bodyTop = color(0x7DB4F8)           // 身体（头、腿、尾）渐变顶
let bodyBottom = color(0x4B88E8)        // 身体渐变底
let bodyDeep = color(0x3A76DC)          // 身体暗部
let seamColor = color(0x12366F, alpha: 0.38)

/// 身体各部件（头、颈、腿、尾、肚子）共用同一段竖直渐变区间。
/// 同一 y 上颜色完全一致，相叠处不会有"色块断裂"的生硬边。
let bodyGradientTop: CGFloat = 520
let bodyGradientBottom: CGFloat = 296

func ellipse(_ rect: CGRect) -> CGPath { CGPath(ellipseIn: rect, transform: nil) }

func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func rotated(_ path: CGPath, around center: CGPoint, by angle: CGFloat) -> CGPath {
    var transform = CGAffineTransform(translationX: center.x, y: center.y)
        .rotated(by: angle)
        .translatedBy(x: -center.x, y: -center.y)
    return path.copy(using: &transform)!
}

/// 六边形顶点（尖角朝上）
func hexagon(center: CGPoint, radius: CGFloat) -> [CGPoint] {
    (0..<6).map { index in
        let angle = CGFloat.pi / 2 + CGFloat(index) * (CGFloat.pi / 3)
        return CGPoint(x: center.x + cos(angle) * radius,
                       y: center.y + sin(angle) * radius)
    }
}

// MARK: - 通用填充

/// 在矩形包围盒里做竖直渐变填充（y 向上）
func fillVertical(_ ctx: CGContext, path: CGPath, top: NSColor, bottom: NSColor,
                  from: CGFloat? = nil, to: CGFloat? = nil) {
    let box = path.boundingBox
    let y0 = to ?? box.minY
    let y1 = from ?? box.maxY
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [top.cgColor, bottom.cgColor] as CFArray,
                              locations: [0, 1])!
    ctx.drawLinearGradient(gradient,
                           start: CGPoint(x: box.midX, y: y1),
                           end: CGPoint(x: box.midX, y: y0),
                           // 必须延长两端，否则起止点以外不会被填充，
                           // 超出 [y0, y1] 的部分会被硬生生切成一条直线。
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
}

/// 软阴影椭圆（用径向渐变模拟，避免 setShadow 在不同尺寸下糊成方块）
func softEllipse(_ ctx: CGContext, center: CGPoint, radius: CGFloat,
                 squash: CGFloat, strength: CGFloat, tint: UInt32) {
    ctx.saveGState()
    ctx.translateBy(x: center.x, y: center.y)
    ctx.scaleBy(x: 1, y: squash)
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [color(tint, alpha: strength).cgColor,
                                       color(tint, alpha: strength * 0.45).cgColor,
                                       color(tint, alpha: 0).cgColor] as CFArray,
                              locations: [0, 0.45, 1])!
    ctx.drawRadialGradient(gradient,
                           startCenter: .zero, startRadius: 0,
                           endCenter: .zero, endRadius: radius,
                           options: [])
    ctx.restoreGState()
}

// MARK: - 底板

func drawPlate(_ ctx: CGContext) {
    let plate = CGRect(x: 100, y: 100, width: canvas - 200, height: canvas - 200)
    let platePath = CGPath(roundedRect: plate, cornerWidth: 186, cornerHeight: 186, transform: nil)

    ctx.saveGState()
    ctx.addPath(platePath)
    ctx.clip()
    let background = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                colors: [color(0xFDFEFF).cgColor, color(0xD9E7FF).cgColor] as CFArray,
                                locations: [0, 1])!
    ctx.drawLinearGradient(background,
                           start: CGPoint(x: 0, y: plate.maxY),
                           end: CGPoint(x: 0, y: plate.minY),
                           options: [])

    // 右上角一抹更亮的蓝，避免整块底板太平
    let glow = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                          colors: [color(0x8FC2FF, alpha: 0.45).cgColor,
                                   color(0x8FC2FF, alpha: 0).cgColor] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow,
                           startCenter: CGPoint(x: plate.maxX - 130, y: plate.maxY - 110),
                           startRadius: 0,
                           endCenter: CGPoint(x: plate.maxX - 130, y: plate.maxY - 110),
                           endRadius: 540,
                           options: [])

    // 左下角一点点冷色，让底板有方向感
    let cool = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                          colors: [color(0xB9D4FF, alpha: 0.40).cgColor,
                                   color(0xB9D4FF, alpha: 0).cgColor] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(cool,
                           startCenter: CGPoint(x: plate.minX + 150, y: plate.minY + 120),
                           startRadius: 0,
                           endCenter: CGPoint(x: plate.minX + 150, y: plate.minY + 120),
                           endRadius: 420,
                           options: [])
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(platePath)
    ctx.setStrokeColor(color(0xFFFFFF, alpha: 0.65).cgColor)
    ctx.setLineWidth(4)
    ctx.strokePath()
    ctx.restoreGState()
}

// MARK: - 龟壳几何

/// 参数化背甲：lateral 截面 x = cx - w·cos t，高度 y = base + h·sin(t)^0.9。
/// 该幂次让两腋近乎竖直、顶部平缓，比半椭圆更接近真实龟壳的"钟形"轮廓。
struct Shell {
    var cx: CGFloat
    var base: CGFloat
    var w: CGFloat
    var h: CGFloat
    var sag: CGFloat          // 底边中间下垂量

    var apex: CGFloat { base + h }
    var left: CGFloat { cx - w }
    var right: CGFloat { cx + w }

    /// 内缩一层（做壳沿用）。sag 按比例保留，否则内圈底边会被压平，
    /// 与两侧竖直段相交时在壳沿内侧留下一个直角。
    func inset(width dx: CGFloat, top dy: CGFloat, bottom db: CGFloat) -> Shell {
        Shell(cx: cx, base: base + db, w: w - dx, h: h - dy - db, sag: sag * 0.8)
    }

    func outline(segments: Int = 240) -> CGPath {
        let path = CGMutablePath()
        let half = max(8, segments / 2)
        path.move(to: CGPoint(x: left, y: base))
        // 上半：左腋近乎竖直 → 顶部平缓 → 右腋竖直
        for index in 1...half {
            let t = CGFloat.pi * CGFloat(index) / CGFloat(half)
            path.addLine(to: CGPoint(x: cx - cos(t) * w,
                                     y: base + h * pow(sin(t), 0.9)))
        }
        // 下半：一条很浅的弧回到左侧。两半在 t=0 / π 处切向都是竖直的，
        // 接缝自然 C1 连续，不会出现"水桶底"那种直角。
        for index in 1..<half {
            let t = CGFloat.pi * CGFloat(half - index) / CGFloat(half)
            path.addLine(to: CGPoint(x: cx - cos(t) * w,
                                     y: base - sag * pow(sin(t), 0.9)))
        }
        path.closeSubpath()
        return path
    }

    /// 轮廓在给定 x 处的上边缘高度
    func top(at x: CGFloat) -> CGFloat {
        let u = min(1, max(-1, (x - cx) / w))
        return base + h * pow(1 - u * u, 0.45)
    }
}

// MARK: - 侧视图

func drawSideTortoise(_ ctx: CGContext) {
    let outer = Shell(cx: 508, base: 406, w: 268, h: 310, sag: 16)
    let inner = outer.inset(width: 15, top: 17, bottom: 22)

    // 内容包围盒 ≈ 240…914 × 288…716，中心对到画布中心，再放大到画布的 86% 宽
    let scale: CGFloat = 1.05
    let contentCenter = CGPoint(x: 577, y: 502)
    ctx.saveGState()
    ctx.translateBy(x: canvas / 2 - contentCenter.x * scale,
                    y: canvas / 2 - contentCenter.y * scale)
    ctx.scaleBy(x: scale, y: scale)

    drawGroundShadow(ctx, outer)
    drawLegs(ctx, outer)
    drawBelly(ctx, outer)
    drawHead(ctx, outer)
    drawShell(ctx, outer, inner)

    ctx.restoreGState()
}

private func drawGroundShadow(_ ctx: CGContext, _ shell: Shell) {
    softEllipse(ctx, center: CGPoint(x: shell.cx + 4, y: 274),
                radius: 288, squash: 0.18, strength: 0.18, tint: 0x17407F)
}

/// 一条腿：上宽下窄的圆角柱，底部圆角明显小于"半圆"，
/// 这样读起来是"脚掌"而不是挂着的钩子；顶部被身体盖住。
private func legPath(centerX: CGFloat, bottom: CGFloat, top: CGFloat,
                     footHalf: CGFloat, thighHalf: CGFloat) -> CGPath {
    let r = footHalf * 0.78
    let path = CGMutablePath()
    path.move(to: CGPoint(x: centerX - thighHalf, y: top))
    path.addLine(to: CGPoint(x: centerX - footHalf, y: bottom + r))
    path.addQuadCurve(to: CGPoint(x: centerX - footHalf + r, y: bottom),
                      control: CGPoint(x: centerX - footHalf, y: bottom))
    // 脚底不是一条死平的线，中间微微下凸
    path.addQuadCurve(to: CGPoint(x: centerX + footHalf - r, y: bottom),
                      control: CGPoint(x: centerX, y: bottom - 4))
    path.addQuadCurve(to: CGPoint(x: centerX + footHalf, y: bottom + r),
                      control: CGPoint(x: centerX + footHalf, y: bottom))
    path.addLine(to: CGPoint(x: centerX + thighHalf, y: top))
    path.closeSubpath()
    return path
}

private func drawLegs(_ ctx: CGContext, _ shell: Shell) {
    let legs: [(CGFloat, CGFloat, CGFloat)] = [   // centerX, footHalf, tilt
        (366, 56, -0.02),
        (638, 54, 0.02),
    ]
    for (centerX, footHalf, tilt) in legs {
        let path = legPath(centerX: centerX, bottom: 288, top: 424,
                           footHalf: footHalf, thighHalf: footHalf * 0.9)
        let placed = rotated(path, around: CGPoint(x: centerX, y: 424), by: tilt)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 18,
                      color: color(0x1C4C9C, alpha: 0.14).cgColor)
        fillVertical(ctx, path: placed, top: bodyTop, bottom: bodyDeep,
                      from: bodyGradientTop, to: bodyGradientBottom)
        ctx.restoreGState()
    }
}

/// 壳下的身体：臀、腹、脖子是一整条闭合轮廓。
/// 试过单独叠一条尾巴，但两个凸形相交处必然留下一个凹口（怎么调都消不掉）；
/// 把尾巴并进这条路径又会让尾部变成一根尖刺——两种都不如干净的圆臀，
/// 所以这里干脆不收尾巴，让壳沿的悬挑去交代"背后"。
private func drawBelly(_ ctx: CGContext, _ shell: Shell) {
    let body = CGMutablePath()
    body.move(to: CGPoint(x: 300, y: 414))
    body.addQuadCurve(to: CGPoint(x: 262, y: 382), control: CGPoint(x: 264, y: 412))
    body.addQuadCurve(to: CGPoint(x: 300, y: 356), control: CGPoint(x: 262, y: 356))
    body.addQuadCurve(to: CGPoint(x: 700, y: 356), control: CGPoint(x: 500, y: 348))
    body.addQuadCurve(to: CGPoint(x: 800, y: 410), control: CGPoint(x: 744, y: 358))
    body.addLine(to: CGPoint(x: 800, y: 414))
    body.closeSubpath()
    fillVertical(ctx, path: body, top: bodyTop, bottom: bodyDeep,
                  from: bodyGradientTop, to: bodyGradientBottom)
}

private func drawHead(_ ctx: CGContext, _ shell: Shell) {
    // 头 = 略扁的椭圆，左侧压在壳沿之下，像从壳里探出来
    let head = CGMutablePath()
    head.addEllipse(in: CGRect(x: 724, y: 386, width: 190, height: 160))

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 2, height: -8), blur: 18,
                  color: color(0x1C4C9C, alpha: 0.12).cgColor)
    fillVertical(ctx, path: head, top: bodyTop, bottom: bodyDeep,
                 from: bodyGradientTop, to: bodyGradientBottom)
    ctx.restoreGState()

    // 眼睛：深墨色瞳孔 + 左上高光（光源在左上，与壳面高光一致）
    ctx.setFillColor(inkColor.cgColor)
    ctx.fillEllipse(in: CGRect(x: 843, y: 466, width: 34, height: 34))
    ctx.setFillColor(color(0xFFFFFF, alpha: 0.95).cgColor)
    ctx.fillEllipse(in: CGRect(x: 849, y: 487, width: 12, height: 12))
}

private func drawShell(_ ctx: CGContext, _ outer: Shell, _ inner: Shell) {
    let outerPath = outer.outline()
    let innerPath = inner.outline()

    // 1. 壳沿：整块填深色
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 26,
                  color: color(0x123A82, alpha: 0.20).cgColor)
    fillVertical(ctx, path: outerPath, top: rimTop, bottom: rimBottom)
    ctx.restoreGState()

    // 2. 壳面：内轮廓填渐变
    fillVertical(ctx, path: innerPath, top: shellTop, bottom: shellBottom)

    // 3. 甲片与光影，全部裁在内轮廓里
    ctx.saveGState()
    ctx.addPath(innerPath)
    ctx.clip()

    // 3a. 底部内阴影：让壳面在壳沿处压暗，产生包裹感
    let shade = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                           colors: [color(0x123A82, alpha: 0.34).cgColor,
                                    color(0x123A82, alpha: 0).cgColor] as CFArray,
                           locations: [0, 1])!
    ctx.drawLinearGradient(shade,
                           start: CGPoint(x: inner.cx, y: inner.base - 24),
                           end: CGPoint(x: inner.cx, y: inner.base + inner.h * 0.46),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

    // 3b. 甲片缝
    let lineWidth: CGFloat = 11
    let seamY = inner.base + inner.h * 0.30
    let bow: CGFloat = inner.h * 0.18
    let margin = inner.w + 40

    func horizontalY(_ x: CGFloat) -> CGFloat {
        let s = min(1, max(0, (x - (inner.cx - margin)) / (2 * margin)))
        return seamY + 2 * s * (1 - s) * bow
    }

    ctx.setStrokeColor(seamColor.cgColor)
    ctx.setLineWidth(lineWidth)
    ctx.setLineCap(.round)

    // 横向缝：两端画到轮廓外，靠裁剪切齐
    let horizontal = CGMutablePath()
    horizontal.move(to: CGPoint(x: inner.cx - margin, y: seamY))
    horizontal.addQuadCurve(to: CGPoint(x: inner.cx + margin, y: seamY),
                            control: CGPoint(x: inner.cx, y: seamY + bow))
    ctx.addPath(horizontal)
    ctx.strokePath()

    // 纵向缝：从横向缝出发，几乎垂直地收到壳顶（略微内收，避免"灯罩"扇形）
    for factor in [CGFloat(-0.66), -0.24, 0.24, 0.66] {
        let startX = inner.cx + inner.w * factor
        let endX = inner.cx + inner.w * factor * 0.88
        let startY = horizontalY(startX)
        let endY = inner.top(at: endX) + 26
        let seam = CGMutablePath()
        seam.move(to: CGPoint(x: startX, y: startY))
        seam.addCurve(to: CGPoint(x: endX, y: endY),
                      control1: CGPoint(x: startX, y: startY + (endY - startY) * 0.55),
                      control2: CGPoint(x: endX + (startX - endX) * 0.45,
                                        y: endY - (endY - startY) * 0.24))
        ctx.addPath(seam)
        ctx.strokePath()
    }

    // 3c. 左上高光：壳面体积感的主光源
    let highlight = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                               colors: [color(0xFFFFFF, alpha: 0.40).cgColor,
                                        color(0xFFFFFF, alpha: 0).cgColor] as CFArray,
                               locations: [0, 1])!
    ctx.drawRadialGradient(highlight,
                           startCenter: CGPoint(x: inner.cx - 88, y: inner.base + inner.h * 0.82),
                           startRadius: 0,
                           endCenter: CGPoint(x: inner.cx - 88, y: inner.base + inner.h * 0.82),
                           endRadius: 246,
                           options: [])

    ctx.restoreGState()
}

// MARK: - 俯视图（备选）

func drawTopTortoise(_ ctx: CGContext) {
    let shellCenter = CGPoint(x: 512, y: 496)
    let radiusX: CGFloat = 258
    let radiusY: CGFloat = 232
    let shell = CGRect(x: shellCenter.x - radiusX, y: shellCenter.y - radiusY,
                       width: radiusX * 2, height: radiusY * 2)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -16), blur: 40,
                  color: color(0x1C4C9C, alpha: 0.26).cgColor)
    ctx.setFillColor(rimBottom.cgColor)
    ctx.addPath(ellipse(shell))
    ctx.fillPath()
    ctx.restoreGState()

    // 四肢与尾巴
    let legs: [(CGPoint, CGFloat)] = [
        (CGPoint(x: 300, y: 660), -0.62),
        (CGPoint(x: 724, y: 660), 0.62),
        (CGPoint(x: 326, y: 344), 0.62),
        (CGPoint(x: 698, y: 344), -0.62),
    ]
    ctx.setFillColor(bodyTop.cgColor)
    for (center, rotation) in legs {
        let rect = CGRect(x: center.x - 52, y: center.y - 93, width: 104, height: 186)
        ctx.addPath(rotated(rounded(rect, 52), around: center, by: rotation))
        ctx.fillPath()
    }

    let tail = CGMutablePath()
    tail.move(to: CGPoint(x: 474, y: 316))
    tail.addQuadCurve(to: CGPoint(x: 512, y: 206), control: CGPoint(x: 498, y: 250))
    tail.addQuadCurve(to: CGPoint(x: 550, y: 316), control: CGPoint(x: 526, y: 250))
    tail.closeSubpath()
    ctx.addPath(tail)
    ctx.fillPath()

    // 头
    ctx.addPath(rounded(CGRect(x: 419, y: 694, width: 186, height: 176), 88))
    ctx.fillPath()

    // 眼睛
    for x in [CGFloat(472), CGFloat(552)] {
        ctx.setFillColor(inkColor.cgColor)
        ctx.fillEllipse(in: CGRect(x: x - 14, y: 776, width: 28, height: 28))
        ctx.setFillColor(color(0xFFFFFF, alpha: 0.92).cgColor)
        ctx.fillEllipse(in: CGRect(x: x - 4, y: 788, width: 9, height: 9))
    }

    // 壳面
    let inner = shell.insetBy(dx: 26, dy: 26)
    ctx.setFillColor(shellTop.cgColor)
    ctx.addPath(ellipse(inner))
    ctx.fillPath()

    ctx.saveGState()
    ctx.addPath(ellipse(inner))
    ctx.clip()
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [shellTop.cgColor, shellBottom.cgColor] as CFArray,
                              locations: [0, 1])!
    ctx.drawLinearGradient(gradient,
                           start: CGPoint(x: 0, y: inner.maxY),
                           end: CGPoint(x: 0, y: inner.minY),
                           options: [])

    ctx.setStrokeColor(seamColor.cgColor)
    ctx.setLineWidth(12)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    let core = hexagon(center: shellCenter, radius: 104)
    let ring = hexagon(center: shellCenter, radius: 182)
    ctx.addLines(between: core + [core[0]])
    ctx.strokePath()
    ctx.addLines(between: ring + [ring[0]])
    ctx.strokePath()
    for vertex in core {
        let dx = vertex.x - shellCenter.x
        let dy = vertex.y - shellCenter.y
        let factor = (radiusX - 30) / sqrt(dx * dx + dy * dy)
        ctx.move(to: vertex)
        ctx.addLine(to: CGPoint(x: shellCenter.x + dx * factor,
                                y: shellCenter.y + dy * factor))
        ctx.strokePath()
    }

    let highlight = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                               colors: [color(0xFFFFFF, alpha: 0.42).cgColor,
                                        color(0xFFFFFF, alpha: 0).cgColor] as CFArray,
                               locations: [0, 1])!
    ctx.drawRadialGradient(highlight,
                           startCenter: CGPoint(x: shellCenter.x - 60, y: shellCenter.y + 120),
                           startRadius: 0,
                           endCenter: CGPoint(x: shellCenter.x - 60, y: shellCenter.y + 120),
                           endRadius: 300,
                           options: [])
    ctx.restoreGState()
}

// MARK: - 渲染

func render(_ variant: String) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                               pixelsWide: Int(canvas),
                               pixelsHigh: Int(canvas),
                               bitsPerSample: 8,
                               samplesPerPixel: 4,
                               hasAlpha: true,
                               isPlanar: false,
                               colorSpaceName: .deviceRGB,
                               bytesPerRow: 0,
                               bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let graphics = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = graphics
    let ctx = graphics.cgContext
    ctx.clear(CGRect(x: 0, y: 0, width: canvas, height: canvas))
    ctx.setShouldAntialias(true)

    drawPlate(ctx)
    if variant == "top" { drawTopTortoise(ctx) } else { drawSideTortoise(ctx) }

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func writePNG(_ rep: NSBitmapImageRep, to url: URL) throws {
    try rep.representation(using: .png, properties: [:])!.write(to: url)
}

// 预览模式：两种都导到 /tmp，方便肉眼比对
if CommandLine.arguments.contains("preview") {
    try writePNG(render("side"), to: URL(fileURLWithPath: "/tmp/icon-side.png"))
    try writePNG(render("top"), to: URL(fileURLWithPath: "/tmp/icon-top.png"))
    print("已导出预览：/tmp/icon-side.png、/tmp/icon-top.png")
    exit(0)
}

// MARK: - 输出 iconset + icns

try? FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

let masterURL = iconset.appendingPathComponent("icon_512x512@2x.png")
try writePNG(render("side"), to: masterURL)

let variants: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
]

for (name, pixelSize) in variants {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
    process.arguments = ["-z", "\(pixelSize)", "\(pixelSize)", masterURL.path,
                         "--out", iconset.appendingPathComponent(name).path]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
}

let icns = resources.appendingPathComponent("AppIcon.icns")
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", icns.path]
try iconutil.run()
iconutil.waitUntilExit()

print("已生成 \(icns.path)")
