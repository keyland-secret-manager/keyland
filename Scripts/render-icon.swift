#!/usr/bin/env swift
// 把 SVG 画成 PNG：AppKit 自带 SVG 解码，所以不用 `rsvg-convert` 之类的第三方。
//
//   Scripts/render-icon.swift icons/icon-full.svg /tmp/x.png 1024
//   Scripts/render-icon.swift icons/icon-simple.svg /tmp/m.png 36 --color "#000000"
//
// `--color` 把 SVG 里的 `currentColor` 换成具体颜色再画 —— 菜单那份用了 `stroke="currentColor"`，
// 而 AppKit 的 SVG 解码不一定认这个 CSS 关键字（认不出就是画出一张空图），所以宁可显式给。
// 替换写在临时副本里，图标源是设计稿，不动它。
import AppKit

func die(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("render-icon: \(msg)\n".utf8))
    exit(2)
}
// 顶层脚本没有 defer（defer 只能在函数体里），自己排一下清理
var cleanups: [() -> Void] = []
func deferSafe(_ body: @escaping () -> Void) { cleanups.append(body) }
func finish(_ code: Int32) -> Never {
    for c in cleanups.reversed() { c() }
    exit(code)
}

var color: String?
var rest: [String] = []
var i = 0
let argv = Array(CommandLine.arguments.dropFirst())
while i < argv.count {
    if argv[i] == "--color" {
        i += 1
        guard i < argv.count else { die("--color 后面要跟颜色，例 \"#000000\"") }
        color = argv[i]
    } else {
        rest.append(argv[i])
    }
    i += 1
}
guard rest.count >= 3, let side = Int(rest[2]), side > 0, side <= 4096 else {
    die("用法: render-icon.swift IN.svg OUT.PNG 边长 [--color \"#000000\"]")
}
let (src, dst) = (rest[0], rest[1])
guard let svgText = try? String(contentsOfFile: src, encoding: .utf8) else { die("读不出 \(src)") }

var loadFrom = src
if let color {
    guard svgText.contains("currentColor") else { die("\(src) 里没有 currentColor，不用给 --color") }
    let tmp = ((dst as NSString).deletingLastPathComponent as NSString)
        .appendingPathComponent(".render-icon-\(getpid()).svg")
    do {
        try svgText.replacingOccurrences(of: "currentColor", with: color).write(toFile: tmp, atomically: true, encoding: .utf8)
    } catch {
        die("写临时 SVG 失败 \(tmp)：\(error.localizedDescription)")
    }
    deferSafe { try? FileManager.default.removeItem(atPath: tmp) }
    loadFrom = tmp
}
guard let img = NSImage(contentsOfFile: loadFrom) else { die("AppKit 读不出 \(src)（SVG 解码失败）") }
// 矢量图按 viewBox 报尺寸，先钉成要画的边长，否则 draw 会按原始尺寸画到画布外
img.size = NSSize(width: side, height: side)
guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
    die("建不出 \(side)x\(side) 的位图")
}
let ctx = NSGraphicsContext(bitmapImageRep: rep)
ctx?.imageInterpolation = .high
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = ctx
img.draw(in: NSRect(x: 0, y: 0, width: side, height: side),
         from: .zero, operation: .sourceOver, fraction: 1.0)
NSGraphicsContext.restoreGraphicsState()
guard let png = rep.representation(using: .png, properties: [:]) else { die("编不出 PNG") }
do {
    try Data(png).write(to: URL(fileURLWithPath: dst))
} catch {
    die("写 \(dst) 失败：\(error.localizedDescription)")
}
finish(0)
