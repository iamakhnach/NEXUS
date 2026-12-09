import AppKit

/// Короткие звуки приложения.
///
/// Paid, Landed, Plop и Beacon взяты из бесплатного набора bencho.dev/sounds (лицензия MIT, © 2026 Lorenzo Cabra;
/// Beacon восстановлен по cuelume, MIT, © 2026 Daniel Belyi) — см. docs/THIRD_PARTY.md.
/// Звуки ошибки и отключения — свои. Файлов нет: сигнал синтезируется при первом проигрывании.
public enum AppSound: String, CaseIterable, Sendable {
    /// Paid: задача выполнена.
    case success
    /// Грустное «уа-уа-уаа»: ошибка.
    case error
    /// Beacon: превышен порог, нужно внимание.
    case alert
    /// Landed (взлёт и перелив вверх): сервер подключён.
    case connected
    /// Перелив вниз: сервер отключён.
    case disconnected
    /// Plop (пузырёк): нажатие кнопки или переключателя.
    case tap

    struct Note {
        var hz: Double
        var to: Double?
        var ms: Double
        var gain: Double
        var cut: Double?
        var atk: Double
        var at: Double = 0
        /// Шум через фильтр низких частот на частоте `hz` вместо тона.
        var noise = false
        var q: Double = 1
        /// Треугольная волна вместо синуса: звучит ярче.
        var triangle = false
        /// За сколько миллисекунд высота доходит до `to`; nil — за всю длительность.
        var glide: Double?
    }

    var notes: [Note] {
        switch self {
        case .success: return [
            Note(hz: 587, ms: 170, gain: 0.05, cut: 2600, atk: 5),
            Note(hz: 880, ms: 460, gain: 0.046, cut: 2800, atk: 6, at: 95),
            Note(hz: 1760, ms: 300, gain: 0.009, atk: 8, at: 100)]
        case .error: return [
            Note(hz: 392, to: 370, ms: 170, gain: 0.05, cut: 1500, atk: 12, triangle: true),
            Note(hz: 349, to: 330, ms: 170, gain: 0.05, cut: 1400, atk: 12, at: 185, triangle: true),
            Note(hz: 311, to: 208, ms: 480, gain: 0.056, cut: 1300, atk: 20, at: 370, triangle: true)]
        case .alert: return [
            Note(hz: 2500, ms: 5, gain: 0.029, atk: 1, noise: true, q: -3),
            Note(hz: 880, ms: 602, gain: 0.026, atk: 3),
            Note(hz: 2428.8, ms: 283, gain: 0.0077, atk: 3),
            Note(hz: 4752, ms: 172, gain: 0.0026, atk: 3),
            Note(hz: 882, ms: 573, gain: 0.014, atk: 3),
            Note(hz: 1318.51, ms: 562, gain: 0.02, atk: 3),
            Note(hz: 3639.1, ms: 264, gain: 0.0059, atk: 3)]
        case .connected: return [
            Note(hz: 330, to: 620, ms: 120, gain: 0.018, cut: 1400, atk: 30, triangle: true),
            Note(hz: 784, ms: 120, gain: 0.04, cut: 2600, atk: 4, at: 70),
            Note(hz: 1047, ms: 130, gain: 0.04, cut: 2800, atk: 4, at: 140),
            Note(hz: 1319, ms: 520, gain: 0.044, cut: 3000, atk: 5, at: 210),
            Note(hz: 2638, ms: 320, gain: 0.007, atk: 8, at: 215)]
        case .disconnected: return [
            Note(hz: 1047, ms: 110, gain: 0.034, cut: 2600, atk: 4),
            Note(hz: 784, ms: 120, gain: 0.034, cut: 2400, atk: 4, at: 80),
            Note(hz: 523, to: 330, ms: 300, gain: 0.038, cut: 1800, atk: 6, at: 160)]
        // Щелчок звучит часто, поэтому тише остальных.
        case .tap: return [
            Note(hz: 480, to: 300, ms: 23, gain: 0.032, atk: 1, glide: 18),
            Note(hz: 600, to: 900, ms: 61, gain: 0.0075, atk: 12, glide: 40),
            Note(hz: 960, to: 600, ms: 18, gain: 0.008, atk: 1, glide: 18)]
        }
    }

    static let sampleRate = 44_100.0
    /// Усиление относительно оригинала, рассчитанного на тихое проигрывание в браузере.
    private static let master = 6.0

    /// Отсчёты −1…1, моно.
    public func samples() -> [Float] {
        let rate = Self.sampleRate
        let length = notes.map { $0.at + $0.ms }.max() ?? 0
        var mix = [Float](repeating: 0, count: Int((length + 20) / 1000 * rate))
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        for n in notes {
            let start = Int(n.at / 1000 * rate), count = Int(n.ms / 1000 * rate)
            let duration = n.ms / 1000
            let attack = min(n.atk / 1000, duration * 0.6)
            var noiseFilter = Lowpass(hz: n.hz, q: n.q, rate: rate)
            var cut = n.cut.map { Lowpass(hz: $0, q: 1, rate: rate) }
            var phase = 0.0
            for i in 0..<count where start + i < mix.count {
                let t = Double(i) / rate
                var x: Double
                if n.noise {
                    seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
                    x = noiseFilter.process(Double(seed % 20_001) / 10_000 - 1)
                } else {
                    x = n.triangle ? 2 / .pi * asin(sin(phase)) : sin(phase)
                    let glide = n.glide.map { $0 / 1000 } ?? duration
                    let hz = n.to.map { n.hz * pow($0 / n.hz, min(1, t / glide)) } ?? n.hz
                    phase += 2 * .pi * hz / rate
                }
                if cut != nil { x = cut!.process(x) }
                // Огибающая: экспоненциальные нарастание и затухание, как в Web Audio.
                let floor = 0.0001
                let level = t < attack
                    ? floor * pow(n.gain / floor, t / attack)
                    : n.gain * pow(floor / n.gain, (t - attack) / (duration - attack))
                mix[start + i] += Float(x * level * Self.master)
            }
        }
        return mix.map { max(-1, min(1, $0)) }
    }

    /// WAV, 16 бит, моно.
    public func wav() -> Data {
        let pcm = samples()
        var data = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(pcm.count * 2), rate = UInt32(Self.sampleRate)
        data.append(contentsOf: Array("RIFF".utf8)); put(36 + bytes)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(rate); put(rate * 2); put(UInt16(2)); put(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); put(bytes)
        for s in pcm { put(Int16(s * 32_767)) }
        return data
    }

    private struct Lowpass {
        let b0, b1, b2, a1, a2: Double
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0

        init(hz: Double, q: Double, rate: Double) {
            let w = 2 * .pi * min(hz, rate / 2.1) / rate
            let alpha = sin(w) / (2 * pow(10, q / 20))
            let a0 = 1 + alpha
            b0 = (1 - cos(w)) / 2 / a0
            b1 = (1 - cos(w)) / a0
            b2 = b0
            a1 = -2 * cos(w) / a0
            a2 = (1 - alpha) / a0
        }

        mutating func process(_ x: Double) -> Double {
            let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = x; y2 = y1; y1 = y
            return y
        }
    }
}

/// Проигрывание звуков приложения.
@MainActor
public enum SoundPlayer {
    private static var cache: [AppSound: NSSound] = [:]
    static var monitor: Any?
    /// Можно ли щёлкать сейчас; приложение подставляет проверку настроек.
    public static var clicksAllowed: () -> Bool = { false }

    public static func click() {
        if clicksAllowed() { play(.tap) }
    }

    public static func play(_ sound: AppSound) {
        guard let s = cache[sound] ?? NSSound(data: sound.wav()) else { return }
        cache[sound] = s
        s.stop()
        s.play()
    }
}
