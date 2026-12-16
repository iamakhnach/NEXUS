import Foundation
import SwiftTerm

/// Бинарный снимок экрана терминала для рисования на Android.
///
/// Формат (little-endian):
///   magic "NXT1" | cols u16 | rows u16 | cursorX u16 | cursorY u16 | cursorFlags u8 (1=скрыт, 2=мигает, биты 2..4 = стиль)
///   | altScreen u8 | defaultFg u32 | defaultBg u32 | cursorColor u32 (0 если нет)
///   | rows × { rowFlags u8 (1 = продолжение строки) | cols × cell }
///   cell: width i8 | style u8 | fg u32 ARGB | bg u32 ARGB | textLen u8 | text UTF-8
///   | imageCount u16 | imageCount × { key u32 | generation u32 | imgW u32 | imgH u32 | srcX i32 | srcY i32 | srcW i32 | srcH i32
///                                  | col i32 | row i32 | offX i32 | offY i32 | destW f32 | destH f32 | z i32 }
///   Пиксели изображения по ключу выдаёт TerminalEngine.imagePixels (RGBA8). Ключи растровых картинок (Sixel, iTerm2) имеют
///   старший бит 0x80000000, ключи Kitty равны номеру изображения Kitty.
/// Стиль: 1 жирный, 2 подчёркнутый, 4 мигание, 16 скрытый, 32 тусклый, 64 курсив, 128 зачёркнутый.
/// Обратный цвет (inverse) уже учтён в fg/bg.
public enum TerminalSnapshotCodec {
    public struct Pixels: Sendable { public let width: Int; public let height: Int; public let rgba: [UInt8]; public let generation: UInt32 }

    public static func encode(_ terminal: Terminal, cellWidth: Int, cellHeight: Int) -> (data: Data, images: [UInt32: Pixels]) {
        let snap = terminal.makeRenderSnapshot(scope: .full)
        let (placements, kitty) = terminal.terminalLock.withLock { (terminal.rasterImagePlacements(), terminal.kittyGraphicsRenderSnapshot()) }
        var images: [UInt32: Pixels] = [:]
        var out = Data()
        out.reserveCapacity(snap.cols * snap.rows * 14 + 64)
        out.append(contentsOf: Array("NXT1".utf8))
        out.u16(snap.cols); out.u16(snap.rows)
        out.u16(snap.cursor.x); out.u16(snap.cursor.y)
        var cf: UInt8 = 0
        if snap.cursor.hidden { cf |= 1 }
        if snap.cursor.blink { cf |= 2 }
        cf |= UInt8(cursorStyleCode(snap.cursor.style) << 2)
        out.append(cf)
        out.append(snap.isAlternateScreen ? 1 : 0)
        let fgDefault = argb(snap.foregroundColor), bgDefault = argb(snap.backgroundColor)
        out.u32(fgDefault); out.u32(bgDefault); out.u32(snap.cursorColor.map(argb) ?? 0)

        for line in snap.lines {
            out.append(line.isWrapped ? 1 : 0)
            for cell in line.cells {
                var (fg, bg) = (resolve(cell.attribute.fg, palette: snap.palette, def: fgDefault, defInv: bgDefault),
                                // У пустой клетки фон в SwiftTerm — defaultInvertedColor: это обычный фон, а не цвет текста.
                                resolve(cell.attribute.bg, palette: snap.palette, def: bgDefault, defInv: bgDefault))
                let style = cell.attribute.style
                if style.contains(.inverse) { swap(&fg, &bg) }
                out.append(UInt8(bitPattern: cell.width))
                out.append(style.rawValue & ~CharacterStyle.inverse.rawValue)
                out.u32(fg); out.u32(bg)
                let bytes = Array(cell.text.utf8.prefix(255))
                out.append(UInt8(bytes.count))
                out.append(contentsOf: bytes)
            }
        }
        // Слои Kitty: z < 0 рисуются под текстом, остальные над ним. Растровые картинки лежат над текстом.
        struct Item { var key: UInt32; var gen: UInt32; var w: Int; var h: Int; var sx: Int; var sy: Int; var sw: Int; var sh: Int
                      var col: Int; var row: Int; var ox: Int; var oy: Int; var dw: Float; var dh: Float; var z: Int }
        var items: [Item] = []
        for p in placements {
            let key = 0x8000_0000 | p.image.id
            images[key] = Pixels(width: p.image.width, height: p.image.height, rgba: p.image.rgba, generation: 1)
            let scaleY = Double(p.image.height) > 0 ? p.sourceHeight / max(p.height, 1) : 1
            _ = scaleY
            items.append(Item(key: key, gen: 1, w: p.image.width, h: p.image.height, sx: 0, sy: Int(p.sourceY.rounded()),
                              sw: p.image.width, sh: max(1, Int(p.sourceHeight.rounded())), col: p.column, row: p.row, ox: 0, oy: 0,
                              dw: Float(p.width), dh: Float(p.height), z: 0))
        }
        for p in kitty.placements where !p.isVirtual {
            guard let img = kitty.imagesById[p.imageId] else { continue }
            let key = p.imageId & 0x7FFF_FFFF
            images[key] = Pixels(width: img.width, height: img.height, rgba: img.rgba, generation: UInt32(truncatingIfNeeded: img.contentGeneration))
            items.append(Item(key: key, gen: UInt32(truncatingIfNeeded: img.contentGeneration), w: img.width, h: img.height,
                              sx: p.visibleSource.x, sy: p.visibleSource.y, sw: p.visibleSource.width, sh: p.visibleSource.height,
                              col: p.geometry.column, row: p.geometry.row, ox: p.pixelOffsetX, oy: p.pixelOffsetY,
                              dw: Float(p.geometry.columns * cellWidth), dh: Float(p.geometry.rows * cellHeight), z: Int(max(-1, min(1, p.zIndex)))))
        }
        items.sort { $0.z < $1.z }
        let shown = items.prefix(64)
        out.u16(shown.count)
        for it in shown {
            out.u32(it.key); out.u32(it.gen); out.u32(UInt32(it.w)); out.u32(UInt32(it.h))
            out.i32(it.sx); out.i32(it.sy); out.i32(it.sw); out.i32(it.sh)
            out.i32(it.col); out.i32(it.row); out.i32(it.ox); out.i32(it.oy)
            out.f32(it.dw); out.f32(it.dh); out.i32(it.z)
        }
        return (out, images)
    }

    static func cursorStyleCode(_ s: CursorStyle) -> Int {
        switch s {
        case .blinkBlock, .steadyBlock: return 0
        case .blinkUnderline, .steadyUnderline: return 1
        case .blinkBar, .steadyBar: return 2
        }
    }

    static func argb(_ c: Color) -> UInt32 {
        0xFF00_0000 | UInt32(c.red >> 8) << 16 | UInt32(c.green >> 8) << 8 | UInt32(c.blue >> 8)
    }

    static func resolve(_ c: Attribute.Color, palette: [Color], def: UInt32, defInv: UInt32) -> UInt32 {
        switch c {
        case .defaultColor: return def
        case .defaultInvertedColor: return defInv
        case .trueColor(let r, let g, let b): return 0xFF00_0000 | UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b)
        case .ansi256(let code): return Int(code) < palette.count ? argb(palette[Int(code)]) : def
        }
    }
}

extension Data {
    mutating func u16(_ v: Int) { var x = UInt16(truncatingIfNeeded: v).littleEndian; Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { var x = v.littleEndian; Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) } }
    mutating func i32(_ v: Int) { var x = Int32(truncatingIfNeeded: v).littleEndian; Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) } }
    mutating func f32(_ v: Float) { var x = v.bitPattern.littleEndian; Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) } }
}
