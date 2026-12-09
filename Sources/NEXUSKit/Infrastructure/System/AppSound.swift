import AppKit

/// Короткие звуки приложения.
///
/// Параметры взяты из бесплатного набора bencho.dev/sounds (лицензия MIT, © 2026 Lorenzo Cabra;
/// звук Beacon восстановлен по cuelume, MIT, © 2026 Daniel Belyi) — см. docs/THIRD_PARTY.md.
/// Файлов нет: сигнал синтезируется при первом проигрывании.
public enum AppSound: String, CaseIterable, Sendable {
    /// Paid: задача выполнена.
    case success
    /// Bump: ошибка.
    case error
    /// Beacon: превышен порог, нужно внимание.
    case alert
    /// Hail: сервер подключён.
    case connected
    /// Hush: сервер отключён.
    case disconnected
    /// Wisp: нажатие кнопки или переключателя.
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
    }

    var notes: [Note] {
        switch self {
        case .success: return [
            Note(hz: 587, ms: 170, gain: 0.05, cut: 2600, atk: 5),
            Note(hz: 880, ms: 460, gain: 0.046, cut: 2800, atk: 6, at: 95),
            Note(hz: 1760, ms: 300, gain: 0.009, atk: 8, at: 100)]
        case .error: return [Note(hz: 208, to: 165, ms: 120, gain: 0.03, cut: 520, atk: 10)]
        case .alert: return [
            Note(hz: 2500, ms: 5, gain: 0.029, atk: 1, noise: true, q: -3),
            Note(hz: 880, ms: 602, gain: 0.026, atk: 3),
            Note(hz: 2428.8, ms: 283, gain: 0.0077, atk: 3),
            Note(hz: 4752, ms: 172, gain: 0.0026, atk: 3),
            Note(hz: 882, ms: 573, gain: 0.014, atk: 3),
            Note(hz: 1318.51, ms: 562, gain: 0.02, atk: 3),
            Note(hz: 3639.1, ms: 264, gain: 0.0059, atk: 3)]
        case .connected: return [Note(hz: 392, ms: 360, gain: 0.051, cut: 560, atk: 90)]
        case .disconnected: return [Note(hz: 330, to: 247, ms: 88, gain: 0.03, cut: 720, atk: 8)]
        case .tap: return [Note(hz: 660, to: 720, ms: 38, gain: 0.028, atk: 4)]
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
                    x = sin(phase)
                    let hz = n.to.map { n.hz * pow($0 / n.hz, t / duration) } ?? n.hz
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
