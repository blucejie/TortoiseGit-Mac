#!/usr/bin/env swift
//
// 生成 App 图标：一只蓝色的小乌龟，与主界面标题栏里的 accentColor 乌龟同一套配色。
//
// 为什么自己画而不是用 SF Symbol：Apple 的 SF Symbols 许可只允许在 App 界面里使用，
// 明确禁止拿来做 App 图标 / logo。所以这里用 CoreGraphics 画一只几何风格的乌龟。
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

let bodyColor = color(0x3F86EC)
let shellColor = color(0x3B82F6)
let deepColor = color(0x1E4FB8)
let inkColor = color(0x0F2C57)
let scuteColor = color(0x173F92, alpha: 0.5)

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

// MARK: - 底板

func drawPlate(_ ctx: CGContext) {
    let plate = CGRect(x: 100, y: 100, width: canvas - 200, height: canvas - 200)
    let platePath = CGPath(roundedRect: plate, cornerWidth: 186, cornerHeight: 186, transform: nil)

    ctx.saveGState()
    ctx.addPath(platePath)
    ctx.clip()
    let background = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                colors: [color(0xFDFEFF).cgColor, color(0xD6E6FF).cgColor] as CFArray,
                                locations: [0, 1])!
    ctx.drawLinearGradient(background,
                           start: CGPoint(x: 0, y: plate.maxY),
                           end: CGPoint(x: 0, y: plate.minY),
                           options: [])

    // 右上角一抹更亮的蓝，避免整块底板太平
    let glow = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                          colors: [color(0x8FC2FF, alpha: 0.5).cgColor,
                                   color(0x8FC2FF, alpha: 0).cgColor] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow,
                           startCenter: CGPoint(x: plate.maxX - 120, y: plate.maxY - 100),
                           startRadius: 0,
                           endCenter: CGPoint(x: plate.maxX - 120, y: plate.maxY - 100),
                           endRadius: 520,
                           options: [])
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(platePath)
    ctx.setStrokeColor(color(0xFFFFFF, alpha: 0.65).cgColor)
    ctx.setLineWidth(4)
    ctx.strokePath()
    ctx.restoreGState()
}

// MARK: - 侧视图（默认）

func drawSideTortoise(_ ctx: CGContext) {
    let shellTop: CGFloat = 722
    let shellCenterX: CGFloat = 508

    // 影子
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 40,
                  color: color(0x1C4C9C, alpha: 0.20).cgColor)

    // 尾巴
    let tail = CGMutablePath()
    tail.move(to: CGPoint(x: 258, y: 394))
    tail.addQuadCurve(to: CGPoint(x: 146, y: 356), control: CGPoint(x: 182, y: 394))
    tail.addQuadCurve(to: CGPoint(x: 258, y: 336), control: CGPoint(x: 190, y: 338))
    tail.closeSubpath()
    ctx.setFillColor(bodyColor.cgColor)
    ctx.addPath(tail)
    ctx.fillPath()

    // 身体（壳下面那条"肚子"，把四条腿和头连起来）
    ctx.setFillColor(bodyColor.cgColor)
    ctx.addPath(rounded(CGRect(x: 236, y: 342, width: 596, height: 66), 33))
    ctx.fillPath()

    // 腿
    for x in [CGFloat(306), CGFloat(600)] {
        ctx.addPath(rounded(CGRect(x: x, y: 280, width: 120, height: 96), 44))
        ctx.fillPath()
    }
    ctx.restoreGState()

    // 背甲：闭合曲线，底部收圆，切线连续
    let L = CGPoint(x: 238, y: 408)
    let T = CGPoint(x: shellCenterX, y: shellTop)
    let R = CGPoint(x: 778, y: 408)
    let B = CGPoint(x: shellCenterX, y: 366)
    let dome = CGMutablePath()
    dome.move(to: L)
    dome.addCurve(to: T, control1: CGPoint(x: 238, y: 580), control2: CGPoint(x: 360, y: shellTop))
    dome.addCurve(to: R, control1: CGPoint(x: 656, y: shellTop), control2: CGPoint(x: 778, y: 580))
    dome.addCurve(to: B, control1: CGPoint(x: 778, y: 384), control2: CGPoint(x: 672, y: 366))
    dome.addCurve(to: L, control1: CGPoint(x: 344, y: 366), control2: CGPoint(x: 238, y: 384))
    dome.closeSubpath()

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 22,
                  color: color(0x1C4C9C, alpha: 0.16).cgColor)
    ctx.setFillColor(shellColor.cgColor)
    ctx.addPath(dome)
    ctx.fillPath()
    // 壳沿：用描边而不是另铺一条深色带，轮廓干净且不会有"船底"
    ctx.addPath(dome)
    ctx.setStrokeColor(deepColor.cgColor)
    ctx.setLineWidth(15)
    ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.restoreGState()

    // 甲片
    ctx.saveGState()
    ctx.addPath(dome)
    ctx.clip()
    ctx.setStrokeColor(scuteColor.cgColor)
    ctx.setLineWidth(13)
    ctx.setLineCap(.round)

    ctx.move(to: CGPoint(x: 252, y: 486))
    ctx.addQuadCurve(to: CGPoint(x: 764, y: 486),
                     control: CGPoint(x: shellCenterX, y: 578))
    ctx.strokePath()

    let dividers: [(CGFloat, CGFloat, CGFloat)] = [
        (406, 400, 706),
        (508, 508, shellTop - 4),
        (614, 620, 706),
    ]
    for (bottomX, topX, topY) in dividers {
        ctx.move(to: CGPoint(x: bottomX, y: 486))
        ctx.addQuadCurve(to: CGPoint(x: topX, y: topY),
                         control: CGPoint(x: (bottomX + topX) / 2, y: 620))
        ctx.strokePath()
    }

    let highlight = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                               colors: [color(0xFFFFFF, alpha: 0.40).cgColor,
                                        color(0xFFFFFF, alpha: 0).cgColor] as CFArray,
                               locations: [0, 1])!
    ctx.drawRadialGradient(highlight,
                           startCenter: CGPoint(x: 412, y: 660),
                           startRadius: 0,
                           endCenter: CGPoint(x: 412, y: 660),
                           endRadius: 250,
                           options: [])
    ctx.restoreGState()

    // 头
    ctx.setFillColor(bodyColor.cgColor)
    ctx.addPath(rounded(CGRect(x: 742, y: 396, width: 176, height: 142), 68))
    ctx.fillPath()

    // 眼睛
    ctx.setFillColor(inkColor.cgColor)
    ctx.fillEllipse(in: CGRect(x: 842, y: 472, width: 28, height: 28))
    ctx.setFillColor(color(0xFFFFFF, alpha: 0.92).cgColor)
    ctx.fillEllipse(in: CGRect(x: 850, y: 484, width: 9, height: 9))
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
    ctx.setFillColor(deepColor.cgColor)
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
    ctx.setFillColor(bodyColor.cgColor)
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
    ctx.setFillColor(shellColor.cgColor)
    ctx.addPath(ellipse(inner))
    ctx.fillPath()

    ctx.saveGState()
    ctx.addPath(ellipse(inner))
    ctx.clip()
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [color(0x74B4FF).cgColor, color(0x2F74E6).cgColor] as CFArray,
                              locations: [0, 1])!
    ctx.drawLinearGradient(gradient,
                           start: CGPoint(x: 0, y: inner.maxY),
                           end: CGPoint(x: 0, y: inner.minY),
                           options: [])

    ctx.setStrokeColor(scuteColor.cgColor)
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
