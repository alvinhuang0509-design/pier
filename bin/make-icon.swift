// make-icon.swift — 生成 Pier 的 App 图标（.icns / 1024 PNG）
//
// 设计源自 `docs/icon-source/pier-light.svg`（定稿）：
//   · 满版 squircle（512 视口、圆角 112），米白底 #F4F3EE；
//   · 主体是一段粗圆弧（半径 123、描边 34、右侧开口 60°）+ 右侧一个圆点，
//     读作「栈桥拱 + 桥头灯」——拱弧是桥身，圆点是「服务接入的端点在这里」；
//   · 纯双色，没有渐变、没有阴影、没有描边堆叠。
//
// 这里的几何与 SVG 一一对应（SVG 512 视口 × 2 = 1024 画布），
// 这样 CI 里由源码重生成的图标与仓库里提交的 .icns 完全一致。
//
// 用法：swift bin/make-icon.swift <输出目录>
// 产物：<输出目录>/AppIcon.iconset、<输出目录>/AppIcon-1024.png

import AppKit
import CoreGraphics

let design: CGFloat = 1024
/// SVG 视口 512 → 画布 1024 的缩放
let k: CGFloat = design / 512

/// 米白底（#F4F3EE）
let paper = CGColor(srgbRed: 244/255, green: 243/255, blue: 238/255, alpha: 1)
/// 深墨绿（#1B3A34）
let ink = CGColor(srgbRed: 27/255, green: 58/255, blue: 52/255, alpha: 1)

/// 满版圆角矩形：SVG 的 rect(0,0,512,512,rx=112)
let cornerRadius: CGFloat = 112 * k

/// 圆弧：圆心 (236,256)、半径 112、线宽 52；开口在右侧 ±30°。
/// 每次加粗都同步收小半径、把圆点右移并放大，否则外沿会贴上圆点、留白也会塌掉。
let arcCenter = CGPoint(x: 236 * k, y: 256 * k)
let arcRadius: CGFloat = 112 * k
let arcWidth: CGFloat = 52 * k
/// 圆点：圆心 (410,256)、半径 24
let dotCenter = CGPoint(x: 410 * k, y: 256 * k)
let dotRadius: CGFloat = 24 * k

func roundedTile(_ rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func makeIcon(size: Int) -> CGImage? {
    let scale = CGFloat(size) / design
    guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        return nil
    }
    ctx.scaleBy(x: scale, y: scale)
    ctx.setShouldAntialias(true)

    // 底：米白 squircle（满版，四角透明）
    ctx.addPath(roundedTile(CGRect(x: 0, y: 0, width: design, height: design),
                            radius: cornerRadius))
    ctx.setFillColor(paper)
    ctx.fillPath()

    // 主体：一段 300° 的粗圆弧，开口朝右
    ctx.setStrokeColor(ink)
    ctx.setLineWidth(arcWidth)
    ctx.setLineCap(.butt)
    // SVG 的 sweep=1 在 y 向下的坐标系里是顺时针；换算到 CG（y 向上）即从 -30° 逆时针绕到 +30°
    let start = -30.0 * CGFloat.pi / 180
    let end = 30.0 * CGFloat.pi / 180
    ctx.addArc(center: arcCenter, radius: arcRadius,
               startAngle: start, endAngle: end, clockwise: true)
    ctx.strokePath()

    // 端点：一个实心圆点
    ctx.setFillColor(ink)
    ctx.addEllipse(in: CGRect(x: dotCenter.x - dotRadius, y: dotCenter.y - dotRadius,
                              width: dotRadius * 2, height: dotRadius * 2))
    ctx.fillPath()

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
