import SwiftUI
import AppKit

/// Эффект «падающий код» для темы «Матрица»: колонки символов, медленно стекающие вниз.
/// Рисуется поверх интерфейса очень бледно, не перехватывает мышь, останавливается, когда приложение неактивно,
/// и отключается при включённой настройке macOS «Уменьшить движение».
struct MatrixRainOverlay: View {
    let color: Color
    @State private var active = true
    @State private var reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

    private static let glyphs: [Character] = Array("ｱｲｳｴｵｶｷｸｹｺｻｼｽｾｿﾀﾁﾂﾃﾄﾅﾆﾇﾈﾉﾊﾋﾌﾍﾎﾏﾐﾑﾒﾓﾔﾕﾖﾗﾘﾙﾚﾛﾜﾝ0123456789:.=*+-<>¦")

    var body: some View {
        Group {
            if reduceMotion {
                EmptyView()
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 18.0, paused: !active)) { timeline in
                    Canvas(rendersAsynchronously: true) { ctx, size in
                        draw(ctx, size, time: timeline.date.timeIntervalSinceReferenceDate)
                    }
                }
                .opacity(0.5)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in active = true }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in active = false }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)) { _ in
            reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
    }

    /// Детерминированный «случайный» ряд: одно и то же число даёт одно и то же значение, состояние хранить не нужно.
    private func hash(_ a: Int, _ b: Int = 0) -> Double {
        var x = UInt64(bitPattern: Int64(a &* 73856093 ^ b &* 19349663 &+ 0x9E3779B9))
        x ^= x >> 33; x = x &* 0xff51afd7ed558ccd; x ^= x >> 33; x = x &* 0xc4ceb9fe1a85ec53; x ^= x >> 33
        return Double(x % 1_000_000) / 1_000_000
    }

    private func draw(_ ctx: GraphicsContext, _ size: CGSize, time: Double) {
        guard size.width > 20, size.height > 20 else { return }
        let cell: CGFloat = 16
        let columns = Int(size.width / cell)
        let rows = Int(size.height / cell) + 1
        let font = Font.system(size: 12, weight: .regular, design: .monospaced)
        for c in 0..<columns {
            // Не каждая колонка занята: так «дождь» реже и не мешает читать.
            if hash(c, 1) < 0.45 { continue }
            let speed = 3.5 + hash(c, 2) * 7           // строк в секунду
            let length = 8 + Int(hash(c, 3) * 16)
            let cycle = Double(rows + length)
            let head = (time * speed + hash(c, 4) * cycle).truncatingRemainder(dividingBy: cycle) - Double(length)
            for k in 0..<length {
                let row = Int(head) - k
                guard row >= 0, row < rows else { continue }
                let fade = 1 - Double(k) / Double(length)
                let flicker = Int(time * (1.5 + hash(c, row) * 2.5)) // символ меняется не чаще пары раз в секунду
                let g = Self.glyphs[Int(hash(c &* 131 &+ row, flicker) * Double(Self.glyphs.count)) % Self.glyphs.count]
                let alpha = k == 0 ? 0.9 : 0.42 * fade * fade
                let col = k == 0 ? Color.white.opacity(alpha) : color.opacity(alpha)
                ctx.draw(Text(String(g)).font(font).foregroundColor(col),
                         at: CGPoint(x: CGFloat(c) * cell + cell / 2, y: CGFloat(row) * cell + cell / 2))
            }
        }
    }
}
