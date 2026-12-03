#!/usr/bin/env swift
//
// 把一张现成的图直接转成 App 图标（iconset + icns），不用手绘。
//
// 用途：手上已经有一张满意的乌龟图（官方 logo、设计稿导出的 png、svg 截图）时，
// 不必再照着它重画一遍，直接转就行。手绘那条路（make-icon.swift）留着当兜底：
// 没有源图、或者要求矢量级锐利时用它。
//
// 做的事：
//   1. 读图（png / jpg / heic / tiff；macOS 12+ 的 NSImage 也能读 svg）；
//   2. 自动裁掉四周的透明留白（按 alpha 找内容包围盒，缩到 256 宽采样，够快也够准）；
//   3. 等比缩放进 1024 画布：默认铺一块和手绘版同款的浅色圆角底板，
//      --no-plate 则不加底板、原样居中（适合本来就带方形背景的设计稿）；
//   4. 出 10 个尺寸的 iconset 并打成 icns。
//
// 用法：
//   swift scripts/icon-from-image.swift <图片路径>              # 加底板（默认）
//   swift scripts/icon-from-image.swift <图片路径> --no-plate    # 不加底板
//   swift scripts/icon-from-image.swift <图片路径> --inset 0.8   # 内容占内框的比例
//
// 产物：Resources/AppIcon.iconset/*.png + Resources/AppIcon.icns

import AppKit
import Foundation

// MARK: - 参数

var args = Array(CommandLine.arguments.dropFirst())
guard let sourcePath = args.first, !sourcePath.hasPrefix("--") else {
    FileHandle.standardError.write("用法: icon-from-image.swift <图片路径> [--no-plate] [--inset 0.88]\n".data(using: .utf8)!)
    exit(1)
}
args.removeFirst()
let usePlate = !args.contains("--no-plate")
// --raw：原样铺满，不裁白、不加底板、不做圆角。给"母版已经是完整 1024 图标"的场景用
let useRaw = args.contains("--raw")
var inset: CGFloat = 0.88
if let i = args.firstIndex(of: "--inset"), i + 1 < args.count, let value = Double(args[i + 1]) {
    inset = CGFloat(min(1, max(0.3, value)))
}

let sourceURL = URL(fileURLWithPath: sourcePath)
guard let sourceImage = NSImage(contentsOf: sourceURL),
      var cgImage = sourceImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    FileHandle.standardError.write("读不出这张图：\(sourcePath)\n".data(using: .utf8)!)
    exit(2)
}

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

// MARK: - 裁掉透明留白

/// 以左上角为原点的像素坐标系，返回内容包围盒；整张都不透明时返回全图
func contentBounds(_ image: CGImage) -> CGRect {
    let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    let sample = 256
    let h = max(1, Int(Double(image.height) / Double(image.width) * Double(sample)))
    guard let ctx = CGContext(data: nil, width: sample, height: h,
                              bitsPerComponent: 8, bytesPerRow: sample * 4,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return full }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: sample, height: h))
    guard let raw = ctx.data else { return full }
    let buf = raw.bindMemory(to: UInt8.self, capacity: sample * h * 4)

    var minX = sample, maxX = -1, minY = h, maxY = -1
    for y in 0..<h {
        for x in 0..<sample where buf[(y * sample + x) * 4 + 3] > 8 {
            if x < minX { minX = x }
            if x > maxX { maxX = x }
            if y < minY { minY = y }
            if y > maxY { maxY = y }
        }
    }
    guard maxX >= minX, maxY >= minY else { return full }   // 全透明：别裁

    // 缓冲区的第一行是图像顶行，和 CGImage 的裁剪坐标系一致，直接换算回像素
    let sx = CGFloat(image.width) / CGFloat(sample)
    let sy = CGFloat(image.height) / CGFloat(h)
    let rect = CGRect(x: CGFloat(minX) * sx,
                      y: CGFloat(minY) * sy,
                      width: CGFloat(maxX - minX + 1) * sx,
                      height: CGFloat(maxY - minY + 1) * sy)
    // 四周几乎没留白时也没必要裁
    guard rect.width < CGFloat(image.width) - 1 || rect.height < CGFloat(image.height) - 1 else { return full }
    return rect
}

if !useRaw {
    let crop = contentBounds(cgImage)
    if let cropped = cgImage.cropping(to: crop) {
        cgImage = cropped
    }
}

// MARK: - 合成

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
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(platePath)
    ctx.setStrokeColor(color(0xFFFFFF, alpha: 0.65).cgColor)
    ctx.setLineWidth(4)
    ctx.strokePath()
    ctx.restoreGState()
}

func render() -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                               pixelsWide: Int(canvas), pixelsHigh: Int(canvas),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                               isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let graphics = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = graphics
    let ctx = graphics.cgContext
    ctx.clear(CGRect(x: 0, y: 0, width: canvas, height: canvas))
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // --raw：母版本身就是成品图标，直接等比铺满并居中，不参与任何版式加工
    if useRaw {
        let scale = min(canvas / CGFloat(cgImage.width), canvas / CGFloat(cgImage.height))
        let size = CGSize(width: CGFloat(cgImage.width) * scale, height: CGFloat(cgImage.height) * scale)
        ctx.draw(cgImage, in: CGRect(x: (canvas - size.width) / 2, y: (canvas - size.height) / 2,
                                     width: size.width, height: size.height))
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    // 内容框：加底板时收进圆角区域；不加底板时铺满整块画布，用圆角蒙版收边
    // （自带白底的 jpg 也能得到一个规规矩矩的圆角方形，而不是硬边方块）
    let frame = usePlate
        ? CGRect(x: 100, y: 100, width: canvas - 200, height: canvas - 200)
        : CGRect(x: 0, y: 0, width: canvas, height: canvas)
    let box = frame.insetBy(dx: frame.width * (1 - inset) / 2,
                            dy: frame.height * (1 - inset) / 2)

    if usePlate {
        drawPlate(ctx)
    } else {
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: frame, cornerWidth: 186, cornerHeight: 186,
                           transform: nil))
        ctx.clip()
    }

    let scale = min(box.width / CGFloat(cgImage.width), box.height / CGFloat(cgImage.height))
    let size = CGSize(width: CGFloat(cgImage.width) * scale, height: CGFloat(cgImage.height) * scale)
    let target = CGRect(x: box.midX - size.width / 2,
                        y: box.midY - size.height / 2,
                        width: size.width, height: size.height)
    ctx.draw(cgImage, in: target)
    if !usePlate { ctx.restoreGState() }

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func writePNG(_ rep: NSBitmapImageRep, to url: URL) throws {
    try rep.representation(using: .png, properties: [:])!.write(to: url)
}

// 预览模式：只导 1024 到 /tmp，不覆盖 Resources
if CommandLine.arguments.contains("--preview") {
    try writePNG(render(), to: URL(fileURLWithPath: "/tmp/icon-from-image.png"))
    print("已导出预览：/tmp/icon-from-image.png")
    exit(0)
}

// MARK: - 输出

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

print("已从 \(sourceURL.lastPathComponent) 生成 \(icns.path)")
