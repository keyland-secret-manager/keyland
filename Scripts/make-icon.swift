// 生成 AppIcon.icns 用的那套 PNG（`Scripts/build-app.sh` 调它，产物只进 dist/，不入库）。
//
// 为什么手写绘制而不是把 docs/public/keyland.svg 放大：那个 logo 是**线稿**（`stroke-width:1.6`
// 的外框 + 钥匙），放大成 512 就是"透明底上一条细线"，在 Dock / 通知横幅 / 系统设置的通知列表里
// 几乎看不见。app 图标要的是实心圆角方块 + 对比够强的图形，所以这里按同一套几何重画：
// 深色渐变方砖 + 白色钥匙（去掉 logo 的外框，钥匙本身放大）。
//
// 画法是纯 CoreGraphics，没有字体、没有随机数 —— 同样输入每次跑出同样的图，
// 免得打包变成"每次图标都不太一样"。
import AppKit

let sizes: [(file: String, px: Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("用法：swift Scripts/make-icon.swift OUT.iconset\n".utf8))
    exit(2)
}
let outDir = URL(fileURLWithPath: CommandLine.arguments[1])
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func color(_ r: Int, _ g: Int, _ b: Int, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: a)
}

func png(_ px: Int) -> Data? {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    rep.size = NSSize(width: px, height: px)
    guard let ns = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    let ctx = ns.cgContext

    let s = CGFloat(px)
    // 方砖占画布 84%（macOS 图标的惯例留白），圆角按 Apple 那种连续曲率的比例取
    let pad = s * 0.08
    let tile = CGRect(x: pad, y: pad, width: s - 2 * pad, height: s - 2 * pad)
    let radius = tile.width * 0.2237
    let square = CGPath(roundedRect: tile, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.addPath(square)
    ctx.clip()
    // 下深上浅：CG 的 y 朝上，所以 location 0 是底
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                              colors: [color(20, 23, 27), color(59, 67, 77)] as CFArray,
                              locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: tile.minX, y: tile.minY),
                           end: CGPoint(x: tile.minX, y: tile.maxY), options: [])
    // 顶边一点内高光，免得方砖在深色桌面上糊成一块
    ctx.setBlendMode(.normal)
    ctx.setStrokeColor(color(255, 255, 255, 0.10))
    ctx.setLineWidth(max(1, s * 0.008))
    let inset = tile.insetBy(dx: s * 0.008, dy: s * 0.008)
    ctx.addPath(CGPath(roundedRect: inset, cornerWidth: radius * 0.96, cornerHeight: radius * 0.96,
                       transform: nil))
    ctx.strokePath()
    ctx.restoreGState()

    // 钥匙的几何和 logo 里那份对得上（viewBox 24×24、圆 (12,10.4) r3.1、竖到 17.8、齿到 14.1），
    // 但去掉外框并把内容放大到方砖的 62% —— 线稿直接放大在 32px 以下就糊了。
    let contentHeight: CGFloat = 10.5          // 7.3 … 17.8
    let k = (tile.height * 0.62) / contentHeight
    let contentCenter = CGPoint(x: 12, y: (7.3 + 17.8) / 2)
    ctx.saveGState()
    ctx.translateBy(x: tile.midX, y: tile.midY)
    ctx.scaleBy(x: k, y: -k)                     // SVG 的 y 朝下
    ctx.translateBy(x: -contentCenter.x, y: -contentCenter.y)
    ctx.setStrokeColor(color(255, 255, 255, 0.95))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setLineWidth(1.9)                        // logo 是 1.6，图标上再粗一点才压得住深色底
    ctx.addPath(keyPath())                       // addPath 走当前 CTM，路径自己待在 SVG 坐标里
    ctx.strokePath()
    ctx.restoreGState()

    return rep.representation(using: .png, properties: [:])
}

/// 钥匙的路径（SVG 坐标系，y 朝下）：圆环 + 杆 + 齿。
func keyPath() -> CGPath {
    let p = CGMutablePath()
    p.addEllipse(in: CGRect(x: 12 - 3.1, y: 10.4 - 3.1, width: 6.2, height: 6.2))
    p.move(to: CGPoint(x: 12, y: 13.5)); p.addLine(to: CGPoint(x: 12, y: 17.8))
    p.move(to: CGPoint(x: 12, y: 15.6)); p.addLine(to: CGPoint(x: 14.1, y: 15.6))
    return p
}

var made = 0
for item in sizes {
    guard let data = png(item.px) else {
        FileHandle.standardError.write(Data("画 \(item.px)px 失败\n".utf8)); exit(1)
    }
    try data.write(to: outDir.appendingPathComponent(item.file))
    made += 1
}
print("画了 \(made) 张：\(outDir.path)")
