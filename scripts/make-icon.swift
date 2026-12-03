#!/usr/bin/env swift
//
// 生成 App 图标：一只扁平的蓝色小乌龟，造型对齐主界面标题栏里的 `tortoise.fill`
// （壳顶 + 三块甲片 + 头带眼洞 + 两只脚，部件之间留白缝）。
//
// 为什么自己画而不是直接拿 SF Symbol 渲染：Apple 的 SF Symbols 许可只允许在 App 界面里用，
// 明确禁止拿来做 App 图标 / logo。所以这里用 CoreGraphics 按同样的造型与比例重画一条矢量路径，
// 视觉上和界面里的那只龟一致，但不复用任何 SF 素材。
//
// 画法要点：
//   · 所有几何在归一化坐标里写（0…1000 × 0…500，y 向上），再整体缩放进底板，方便调比例；
//   · 壳顶底边是一个宽的 V 形缺口，和三块甲片的上边缘平行，缝宽处处一致；
//   · 中间那块是"钟形"：上边中间凸起，往下张开，底边是圆 U；
//   · 眼洞用 even-odd 规则挖空（头和眼洞放进同一条路径），透出底板而不是画一圈白边；
//   · 脚是两个略微旋转的椭圆，和身体之间留缝，落地感靠底板阴影交代。
//
// 用法：
//   swift scripts/make-icon.swift            # 重绘 Resources/AppIcon.icns
//   swift scripts/make-icon.swift preview    # 导一张 1024 预览到 /tmp/icon-side.png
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

let bodyTop = color(0x3E8AF0)            // 龟身渐变顶（与 accentColor 同色系，压深一点保证白底对比）
let bodyBottom = color(0x1F5FC9)         // 龟身渐变底
let shadowTint: UInt32 = 0x17407F

// MARK: - 通用填充

/// 竖直渐变填充（y 向上），渐变区间固定，保证各部件在同一 y 上颜色一致
func fillVertical(_ ctx: CGContext, path: CGPath, top: NSColor, bottom: NSColor,
                  from y1: CGFloat, to y0: CGFloat, evenOdd: Bool = false) {
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip(using: evenOdd ? .evenOdd : .winding)
    let box = path.boundingBox
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [top.cgColor, bottom.cgColor] as CFArray,
                              locations: [0, 1])!
    ctx.drawLinearGradient(gradient,
                           start: CGPoint(x: box.midX, y: y1),
                           end: CGPoint(x: box.midX, y: y0),
                           // 必须延长两端，否则起止点以外不会被填充，会被切成一条直线
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
}

/// 软阴影椭圆（径向渐变模拟，避免 setShadow 在小尺寸下糊成方块）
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

// MARK: - 龟（归一化坐标 0…1000 × 0…500，y 向上）

/// 归一化坐标下的一个点
private func n(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

/// 壳的整体外轮廓：穹顶 + 底部三块甲片各自的底缘（中间下凹、两侧上翘）
private func shellOutlinePath() -> CGPath {
    let p = CGMutablePath()
    p.move(to: n(58, 300))
    // 左上缘（陡）→ 穹顶（顶部平台）→ 右肩 → 最右点
    p.addCurve(to: n(240, 470), control1: n(96, 372), control2: n(160, 438))
    p.addCurve(to: n(470, 500), control1: n(330, 498), control2: n(400, 502))
    p.addCurve(to: n(658, 348), control1: n(560, 498), control2: n(636, 428))
    p.addCurve(to: n(672, 292), control1: n(666, 326), control2: n(670, 306))
    // 底缘：右侧甲片底 → 中间甲片底（最深）→ 左侧甲片底 → 回起点
    p.addCurve(to: n(500, 70), control1: n(676, 196), control2: n(596, 86))
    p.addCurve(to: n(250, 84), control1: n(430, 28), control2: n(312, 30))
    // 左下缘：外凸的圆滑收口，不留下扎脚的尖角
    p.addCurve(to: n(58, 300), control1: n(150, 104), control2: n(6, 200))
    p.closeSubpath()
    return p
}

/// 切壳的缝（只有中心线，粗细由调用方描边决定）
private func seamCenterlines() -> CGPath {
    let p = CGMutablePath()

    // 横向 V 形缝：左肩 -> 谷底 -> 右肩（两端伸出壳外）
    p.move(to: n(-60, 322))
    p.addQuadCurve(to: n(350, 292), control: n(160, 336))
    p.addQuadCurve(to: n(716, 326), control: n(606, 350))

    // 左缝 / 右缝：起点落在横缝中心线上，圆头正好嵌进横缝里
    p.move(to: n(252, 310))
    p.addQuadCurve(to: n(212, 20), control: n(246, 180))

    p.move(to: n(492, 323))
    p.addQuadCurve(to: n(534, 20), control: n(504, 180))

    return p
}

/// 头 + 眼洞（眼洞用 even-odd 挖空）。头的左半边被壳压住，形成"从壳里探出来"的脖子
private func headPath() -> CGPath {
    let p = CGMutablePath()
    p.move(to: n(684, 258))
    p.addCurve(to: n(696, 410), control1: n(668, 316), control2: n(670, 378))
    p.addCurve(to: n(820, 466), control1: n(716, 454), control2: n(764, 466))
    p.addCurve(to: n(938, 358), control1: n(892, 466), control2: n(938, 422))
    p.addCurve(to: n(862, 210), control1: n(938, 290), control2: n(910, 236))
    p.addCurve(to: n(684, 258), control1: n(812, 180), control2: n(728, 196))
    p.closeSubpath()
    p.addEllipse(in: CGRect(x: 838, y: 318, width: 50, height: 50))
    return p
}

/// 一只脚：略微旋转的椭圆
private func footPath(center: CGPoint, rx: CGFloat, ry: CGFloat, tilt: CGFloat) -> CGPath {
    let ellipse = CGPath(ellipseIn: CGRect(x: center.x - rx, y: center.y - ry,
                                           width: rx * 2, height: ry * 2), transform: nil)
    var t = CGAffineTransform(translationX: center.x, y: center.y)
        .rotated(by: tilt)
        .translatedBy(x: -center.x, y: -center.y)
    return ellipse.copy(using: &t)!
}

/// 归一化坐标 → 画布的变换（各图层共用，保证脚、头、壳对得上）
private func applyTortoiseTransform(_ ctx: CGContext) {
    let scale: CGFloat = canvas * 0.76 / 930
    let inkCenter = CGPoint(x: 465, y: 272)
    ctx.translateBy(x: canvas / 2, y: canvas * 0.482)
    ctx.scaleBy(x: scale, y: scale)
    ctx.translateBy(x: -inkCenter.x, y: -inkCenter.y)
}

private let gradientTop = 500.0
private let gradientBottom = 20.0
private let seamWidth: CGFloat = 34

func drawTortoise(_ ctx: CGContext) {
    // 脚和头画在主图层上，壳随后盖住它们的内侧，形成"从壳下探出来"的层次
    ctx.saveGState()
    applyTortoiseTransform(ctx)

    softEllipse(ctx, center: n(420, 12), radius: 400, squash: 0.13,
                strength: 0.15, tint: shadowTint)

    for foot in [footPath(center: n(112, 54), rx: 88, ry: 43, tilt: -0.05),
                 footPath(center: n(598, 54), rx: 90, ry: 43, tilt: 0.05)] {
        fillVertical(ctx, path: foot, top: bodyTop, bottom: bodyBottom,
                     from: gradientTop, to: gradientBottom)
    }

    fillVertical(ctx, path: headPath(), top: bodyTop, bottom: bodyBottom,
                 from: gradientTop, to: gradientBottom, evenOdd: true)

    ctx.restoreGState()

    // 壳单独画在透明图层上：填完色再用 destinationOut 擦缝。
    // 用擦除而不是 even-odd 挖洞，是因为缝在交叉处重叠，奇偶规则会把重叠区又填回实心。
    let side = Int(canvas)
    guard let layer = CGContext(data: nil, width: side, height: side,
                                bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
    layer.setShouldAntialias(true)
    layer.saveGState()
    applyTortoiseTransform(layer)

    fillVertical(layer, path: shellOutlinePath(), top: bodyTop, bottom: bodyBottom,
                 from: gradientTop, to: gradientBottom)

    layer.setBlendMode(.destinationOut)
    layer.setLineWidth(seamWidth)
    layer.setLineCap(.round)
    layer.setLineJoin(.round)
    layer.addPath(seamCenterlines())
    layer.strokePath()
    layer.setBlendMode(.normal)
    layer.restoreGState()

    if let shellImage = layer.makeImage() {
        ctx.draw(shellImage, in: CGRect(x: 0, y: 0, width: canvas, height: canvas))
    }
}

// MARK: - 渲染

func render() -> NSBitmapImageRep {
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
    drawTortoise(ctx)

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func writePNG(_ rep: NSBitmapImageRep, to url: URL) throws {
    try rep.representation(using: .png, properties: [:])!.write(to: url)
}

// 预览模式：只导一张，方便肉眼比对
if CommandLine.arguments.contains("preview") {
    try writePNG(render(), to: URL(fileURLWithPath: "/tmp/icon-side.png"))
    print("已导出预览：/tmp/icon-side.png")
    exit(0)
}

// MARK: - 输出 iconset + icns

try? FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

let masterURL = iconset.appendingPathComponent("icon_512x512@2x.png")
try writePNG(render(), to: masterURL)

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
