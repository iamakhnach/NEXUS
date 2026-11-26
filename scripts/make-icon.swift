#!/usr/bin/env swift
// Рисует иконку NEXUS (узел-«хаб» с сетью серверов) и собирает assets/AppIcon.icns.
// Запуск: swift scripts/make-icon.swift
import AppKit

let size = 1024
func render(_ px: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 1024
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.scaleBy(x: s, y: s)

    // Основа: «плитка» macOS с отступом под тень.
    let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
    let shape = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 28, color: NSColor.black.withAlphaComponent(0.45).cgColor)
    NSColor(red: 0.07, green: 0.09, blue: 0.14, alpha: 1).setFill()
    shape.fill()
    ctx.restoreGState()
    shape.addClip()
    NSGradient(colors: [NSColor(red: 0.10, green: 0.14, blue: 0.24, alpha: 1), NSColor(red: 0.04, green: 0.06, blue: 0.11, alpha: 1)])!
        .draw(in: tile, angle: -70)
    // Мягкое свечение за хабом.
    NSGradient(colors: [NSColor(red: 0.20, green: 0.62, blue: 0.98, alpha: 0.34), NSColor(red: 0.20, green: 0.62, blue: 0.98, alpha: 0)])!
        .draw(fromCenter: NSPoint(x: 512, y: 512), radius: 0, toCenter: NSPoint(x: 512, y: 512), radius: 380, options: [])

    let c = CGPoint(x: 512, y: 512)
    let R: CGFloat = 255
    let angles: [CGFloat] = [90, 162, 234, 306, 18].map { $0 * .pi / 180 }
    let nodes = angles.map { CGPoint(x: c.x + cos($0) * R, y: c.y + sin($0) * R) }
    let cyan = NSColor(red: 0.35, green: 0.85, blue: 1.0, alpha: 1)
    let blue = NSColor(red: 0.25, green: 0.52, blue: 1.0, alpha: 1)

    // Связи: от хаба к узлам и между соседними узлами (кольцо).
    func line(_ a: CGPoint, _ b: CGPoint, _ w: CGFloat, _ alpha: CGFloat) {
        let p = NSBezierPath()
        p.move(to: a); p.line(to: b)
        p.lineWidth = w; p.lineCapStyle = .round
        cyan.withAlphaComponent(alpha).setStroke()
        p.stroke()
    }
    for i in 0..<nodes.count { line(nodes[i], nodes[(i + 1) % nodes.count], 7, 0.28) }
    for n in nodes { line(c, n, 12, 0.85) }

    // Узлы-серверы.
    for n in nodes {
        let r: CGFloat = 52
        let rect = NSRect(x: n.x - r, y: n.y - r, width: r * 2, height: r * 2)
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 22, color: blue.withAlphaComponent(0.8).cgColor)
        NSColor(red: 0.07, green: 0.10, blue: 0.18, alpha: 1).setFill()
        NSBezierPath(ovalIn: rect).fill()
        ctx.restoreGState()
        let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 5, dy: 5))
        ring.lineWidth = 10
        cyan.setStroke(); ring.stroke()
        // Индикатор «в сети».
        let d: CGFloat = 20
        NSColor(red: 0.30, green: 0.90, blue: 0.55, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: n.x - d / 2, y: n.y - d / 2, width: d, height: d)).fill()
    }

    // Центральный хаб.
    let hr: CGFloat = 112
    let hub = NSRect(x: c.x - hr, y: c.y - hr, width: hr * 2, height: hr * 2)
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 40, color: cyan.withAlphaComponent(0.9).cgColor)
    NSGradient(colors: [cyan, blue])!.draw(in: NSBezierPath(ovalIn: hub), angle: -60)
    ctx.restoreGState()
    NSColor(red: 0.04, green: 0.07, blue: 0.14, alpha: 1).setFill()
    NSBezierPath(ovalIn: hub.insetBy(dx: 30, dy: 30)).fill()
    // Буква N из двух стоек и диагонали.
    let n = NSBezierPath()
    let w: CGFloat = 46, h: CGFloat = 54
    n.move(to: CGPoint(x: c.x - w, y: c.y - h)); n.line(to: CGPoint(x: c.x - w, y: c.y + h))
    n.line(to: CGPoint(x: c.x + w, y: c.y - h)); n.line(to: CGPoint(x: c.x + w, y: c.y + h))
    n.lineWidth = 20; n.lineCapStyle = .round; n.lineJoinStyle = .round
    cyan.setStroke(); n.stroke()

    // Блик сверху.
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.10), NSColor.white.withAlphaComponent(0)])!
        .draw(in: NSRect(x: 100, y: 560, width: 824, height: 364), angle: -90)
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let fm = FileManager.default
let out = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("assets")
let set = out.appendingPathComponent("AppIcon.iconset")
try? fm.removeItem(at: set)
try fm.createDirectory(at: set, withIntermediateDirectories: true)
let variants: [(String, Int)] = [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                                 ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)]
for (name, px) in variants {
    let png = render(px).representation(using: .png, properties: [:])!
    try png.write(to: set.appendingPathComponent("icon_\(name).png"))
}
try render(1024).representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent("AppIcon-1024.png"))
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", out.appendingPathComponent("AppIcon.icns").path]
try p.run(); p.waitUntilExit()
try? fm.removeItem(at: set)
print(p.terminationStatus == 0 ? "assets/AppIcon.icns готова" : "iconutil завершился с ошибкой")
