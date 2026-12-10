// make-icon.swift — 生成 Cowbell 的 App 图标（.icns）
//
// 参照 Apple HIG 的 macOS 图标规范：
//   · 1024×1024 画布，内容区 824×824（四周留 100pt 透明边）；
//   · 圆角矩形不是普通圆角，而是连续曲率的 squircle（超椭圆 n=5）；
//   · 单一主张色渐变 + 纯白字形，无文字、无描边、不烘焙投影（系统会加）。
// 字形取「牛铃」：提梁 + 钟身 + 加宽的底沿 + 铃舌。
//
// 用法：swift bin/make-icon.swift <输出目录>
// 产物：<输出目录>/AppIcon.icns 和 <输出目录>/AppIcon-1024.png

import AppKit
import CoreGraphics

let design: CGFloat = 1024
let bodyInset: CGFloat = 100          // 内容区 824
let squircleN: CGFloat = 5            // 超椭圆指数，越大越接近圆角矩形

func squirclePath(rect: CGRect, n: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let a = rect.width / 2
    let b = rect.height / 2
    let cx = rect.midX
    let cy = rect.midY
    let steps = 720
    let exp = 2 / n
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let c = cos(t)
        let s = sin(t)
        let x = cx + a * (c < 0 ? -1 : 1) * pow(abs(c), exp)
        let y = cy + b * (s < 0 ? -1 : 1) * pow(abs(s), exp)
        if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
    }
    path.closeSubpath()
    return path
}

func bellPath() -> CGPath {
    // 设计稿坐标：y 向上（CG 原生）。整体上移 8pt 让视觉重心落在画布中央。
    let dy: CGFloat = 8
    // 将 y-down 设计值转成 y-up
    func p(_ x: CGFloat, _ yDown: CGFloat) -> CGPoint { CGPoint(x: x, y: design - yDown - dy) }

    let path = CGMutablePath()

    // 提梁
    let handle = CGRect(x: 478, y: p(0, 286 + 76).y, width: 68, height: 76)
    path.addRoundedRect(in: handle, cornerWidth: 34, cornerHeight: 34)

    // 钟身：肩部内收、下摆外张，底部被底沿盖住
    path.move(to: p(486, 352))
    path.addCurve(to: p(410, 640), control1: p(452, 440), control2: p(404, 540))
    path.addLine(to: p(408, 706))
    path.addLine(to: p(616, 706))
    path.addLine(to: p(614, 640))
    path.addCurve(to: p(538, 352), control1: p(620, 540), control2: p(572, 440))
    path.closeSubpath()

    // 底沿
    let rim = CGRect(x: 384, y: p(0, 622 + 68).y, width: 256, height: 68)
    path.addRoundedRect(in: rim, cornerWidth: 30, cornerHeight: 30)

    // 铃舌
    let clapper = CGRect(x: 496, y: p(0, 694 + 32).y, width: 32, height: 32)
    path.addEllipse(in: clapper)

    return path
}

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha)
}

func makeIcon(size: Int) -> CGImage? {
    let s = CGFloat(size) / design
    guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.translateBy(x: 0, y: CGFloat(size))
    ctx.scaleBy(x: 1, y: -1)          // 转成左上原点，和设计稿一致
    ctx.scaleBy(x: s, y: s)

    // ---- 底：squircle 裁切 + 竖向渐变
    let bodyRect = CGRect(x: bodyInset, y: bodyInset,
                          width: design - bodyInset * 2, height: design - bodyInset * 2)
    let body = squirclePath(rect: bodyRect, n: squircleN)

    ctx.saveGState()
    ctx.addPath(body)
    ctx.clip()

    let bg = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                        colors: [rgb(0x7DB0FF), rgb(0x3B7BEF), rgb(0x1D4ED0)] as CFArray,
                        locations: [0, 0.52, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: bodyInset),
                           end: CGPoint(x: 512, y: design - bodyInset), options: [])

    // 顶部一道很淡的光，避免大面积纯色发闷
    let sheen = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                           colors: [rgb(0xFFFFFF, 0.20), rgb(0xFFFFFF, 0.0)] as CFArray,
                           locations: [0, 1])!
    ctx.drawRadialGradient(sheen,
                           startCenter: CGPoint(x: 512, y: bodyInset + 70), startRadius: 0,
                           endCenter: CGPoint(x: 512, y: bodyInset + 70), endRadius: 520,
                           options: [])

    // 底部压暗，增加体积感
    let shade = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                           colors: [rgb(0x0B2A6B, 0.0), rgb(0x0B2A6B, 0.22)] as CFArray,
                           locations: [0, 1])!
    ctx.drawLinearGradient(shade, start: CGPoint(x: 512, y: 640),
                           end: CGPoint(x: 512, y: design - bodyInset), options: [])
    ctx.restoreGState()

    // ---- 字形：牛铃
    // 钟身、提梁、底沿、铃舌有重叠，直接用一条路径填充会因绕向相反而互相抵消，
    // 所以先做并集遮罩，再用遮罩裁出渐变，最后作为一张带透明通道的图叠上去（投影按 alpha 生成）。
    if let glyph = bellImage(size: size) {
        ctx.saveGState()
        // 当前坐标系已翻成 y-down；图像在这套坐标系里会被镜像，先翻回 y-up 再画
        ctx.translateBy(x: 0, y: design)
        ctx.scaleBy(x: 1, y: -1)
        ctx.setShadow(offset: CGSize(width: 0, height: -16), blur: 34, color: rgb(0x0A1F4A, 0.30))
        ctx.draw(glyph, in: CGRect(x: 0, y: 0, width: design, height: design))
        ctx.restoreGState()
    }

    return ctx.makeImage()
}

/// 只含牛铃字形的透明图层（CG 原生 y-up 坐标）：渐变填充 + 抗锯齿边缘。
func bellImage(size: Int) -> CGImage? {
    let s = CGFloat(size) / design
    let pixelRect = CGRect(x: 0, y: 0, width: size, height: size)

    // 1) 并集遮罩：每个子形状单独填充，重叠处不会抵消
    guard let maskCtx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    maskCtx.scaleBy(x: s, y: s)
    maskCtx.setFillColor(rgb(0xFFFFFF))
    maskCtx.addPath(bellPath())
    maskCtx.fillPath()

    // 2) 遮罩内的渐变字形
    guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let mask = maskCtx.makeImage() else { return nil }
    ctx.clip(to: pixelRect, mask: mask)

    let glyph = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                           colors: [rgb(0xFFFFFF), rgb(0xE2EBFF)] as CFArray,
                           locations: [0, 1])!
    ctx.drawLinearGradient(glyph, start: CGPoint(x: 512 * s, y: (design - 294) * s),
                           end: CGPoint(x: 512 * s, y: (design - 742) * s), options: [])
    return ctx.makeImage()
}

// ---- 输出
let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon"
let fm = FileManager.default
let iconset = outDir + "/AppIcon.iconset"
try? fm.createDirectory(atPath: iconset, withIntermediateDirectories: true)

struct Slot { let name: String; let px: Int }
let slots: [Slot] = [
    .init(name: "icon_16x16.png", px: 16),
    .init(name: "icon_16x16@2x.png", px: 32),
    .init(name: "icon_32x32.png", px: 32),
    .init(name: "icon_32x32@2x.png", px: 64),
    .init(name: "icon_128x128.png", px: 128),
    .init(name: "icon_128x128@2x.png", px: 256),
    .init(name: "icon_256x256.png", px: 256),
    .init(name: "icon_256x256@2x.png", px: 512),
    .init(name: "icon_512x512.png", px: 512),
    .init(name: "icon_512x512@2x.png", px: 1024),
]

for slot in slots {
    guard let image = makeIcon(size: slot.px) else {
        FileHandle.standardError.write("生成 \(slot.name) 失败\n".data(using: .utf8)!)
        exit(1)
    }
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else { exit(1) }
    try data.write(to: URL(fileURLWithPath: iconset + "/" + slot.name))
}

if let big = makeIcon(size: 1024) {
    let rep = NSBitmapImageRep(cgImage: big)
    if let data = rep.representation(using: .png, properties: [:]) {
        try data.write(to: URL(fileURLWithPath: outDir + "/AppIcon-1024.png"))
    }
}
print("图标源已生成：\(iconset)")
