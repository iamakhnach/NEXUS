import SwiftUI
import AppKit

/// Цвета, готовые к использованию во View.
public struct Palette {
    public let background: Color
    public let backgroundSecondary: Color
    public let card: Color
    public let border: Color
    public let text: Color
    public let textSecondary: Color
    public let accent: Color
    public let selection: Color
    public let error: Color
    public let warning: Color
    public let success: Color
    public let chart: [Color]

    /// Цвет индикатора состояния соединения.
    public func color(for state: ConnectionState) -> Color {
        switch state {
        case .connected: return success
        case .connecting, .awaitingHostKey, .reconnecting: return warning
        case .failed: return error
        case .disconnected: return textSecondary
        }
    }

    /// Цвет метки сервера. Берётся из палитры темы, а не хардкодится.
    public func color(for tag: ColorTag) -> Color {
        switch tag {
        case .none: return border
        case .red: return error
        case .orange, .yellow: return warning
        case .green: return success
        case .blue: return accent
        case .purple: return chart.count > 4 ? chart[4] : accent
        case .gray: return textSecondary
        }
    }
}

/// Тема оформления. Цвета хранятся как HEX-строки (#RRGGBB), чтобы тему
/// можно было сохранять, экспортировать и импортировать как JSON.
public struct Theme: Codable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var isBuiltIn: Bool
    public var isDark: Bool
    public var background: String
    public var backgroundSecondary: String
    public var card: String
    public var border: String
    public var text: String
    public var textSecondary: String
    public var accent: String
    public var selection: String
    public var error: String
    public var warning: String
    public var success: String
    public var chart: [String]

    public init(
        id: String, name: String, isBuiltIn: Bool = false, isDark: Bool,
        background: String, backgroundSecondary: String, card: String, border: String,
        text: String, textSecondary: String, accent: String, selection: String,
        error: String, warning: String, success: String, chart: [String]
    ) {
        self.id = id; self.name = name; self.isBuiltIn = isBuiltIn; self.isDark = isDark
        self.background = background; self.backgroundSecondary = backgroundSecondary
        self.card = card; self.border = border; self.text = text
        self.textSecondary = textSecondary; self.accent = accent; self.selection = selection
        self.error = error; self.warning = warning; self.success = success; self.chart = chart
    }

    public var palette: Palette {
        Palette(
            background: Color(hex: background), backgroundSecondary: Color(hex: backgroundSecondary),
            card: Color(hex: card), border: Color(hex: border), text: Color(hex: text),
            textSecondary: Color(hex: textSecondary), accent: Color(hex: accent),
            selection: Color(hex: selection), error: Color(hex: error),
            warning: Color(hex: warning), success: Color(hex: success),
            chart: chart.map { Color(hex: $0) }
        )
    }

    /// Проверка целостности темы (используется при импорте).
    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw NexusError.themeInvalid("пустое название")
        }
        let singles = [background, backgroundSecondary, card, border, text, textSecondary,
                       accent, selection, error, warning, success]
        for hex in singles + chart where !Theme.isValidHex(hex) {
            throw NexusError.themeInvalid("неверный цвет «\(hex)»")
        }
        guard !chart.isEmpty else { throw NexusError.themeInvalid("пустая палитра графиков") }
    }

    public static func isValidHex(_ s: String) -> Bool {
        guard s.hasPrefix("#"), s.count == 7 else { return false }
        return UInt64(s.dropFirst(), radix: 16) != nil
    }
}

extension Color {
    /// Создаёт цвет из «#RRGGBB». Некорректная строка даёт серый цвет.
    public init(hex: String) {
        let s = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard s.count == 6, let v = UInt64(s, radix: 16) else {
            self = Color.gray
            return
        }
        self.init(
            .sRGB,
            red: Double((v >> 16) & 0xFF) / 255,
            green: Double((v >> 8) & 0xFF) / 255,
            blue: Double(v & 0xFF) / 255,
            opacity: 1
        )
    }

    /// «#RRGGBB» в sRGB.
    public var hexString: String {
        let ns = NSColor(self).usingColorSpace(.sRGB) ?? NSColor.gray
        return String(
            format: "#%02X%02X%02X",
            Int((ns.redComponent * 255).rounded()),
            Int((ns.greenComponent * 255).rounded()),
            Int((ns.blueComponent * 255).rounded())
        )
    }
}

// MARK: - Палитра терминала

/// Цвета терминала, выведенные из темы (никаких отдельных захардкоженных цветов).
public struct TerminalPalette: Equatable, Sendable {
    public var background: String
    public var foreground: String
    public var cursor: String
    public var selection: String
    /// 16 цветов ANSI: 0–7 обычные, 8–15 яркие.
    public var ansi: [String]
}

extension Theme {
    /// Смешивает два цвета «#RRGGBB»: t=0 — первый, t=1 — второй.
    public static func mix(_ a: String, _ b: String, _ t: Double) -> String {
        func comps(_ h: String) -> [Double] {
            let s = h.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            let v = UInt64(s, radix: 16) ?? 0x808080
            return [Double((v >> 16) & 0xFF), Double((v >> 8) & 0xFF), Double(v & 0xFF)]
        }
        let x = comps(a), y = comps(b)
        let r = zip(x, y).map { Int(($0 * (1 - t) + $1 * t).rounded()) }
        return String(format: "#%02X%02X%02X", r[0], r[1], r[2])
    }

    /// Относительная яркость по WCAG.
    public static func luminance(_ hex: String) -> Double {
        let s = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let v = UInt64(s, radix: 16) ?? 0
        func lin(_ c: UInt64) -> Double {
            let d = Double(c) / 255
            return d <= 0.03928 ? d / 12.92 : pow((d + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin((v >> 16) & 0xFF) + 0.7152 * lin((v >> 8) & 0xFF) + 0.0722 * lin(v & 0xFF)
    }

    public static func contrast(_ a: String, _ b: String) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (Swift.max(la, lb) + 0.05) / (Swift.min(la, lb) + 0.05)
    }

    public var terminalPalette: TerminalPalette {
        let c = chart.count > 5 ? chart : chart + Array(repeating: accent, count: 6 - chart.count)
        // «Яркие» цвета сдвигаются к цвету текста: на тёмном фоне светлее, на светлом темнее.
        func bright(_ h: String) -> String { Theme.mix(h, text, 0.28) }
        let black = isDark ? Theme.mix(background, text, 0.18) : text
        let white = isDark ? textSecondary : Theme.mix(text, background, 0.55)
        let normal = [black, error, success, warning, accent, c[4], c[5], white]
        let brights = [textSecondary, bright(error), bright(success), bright(warning), bright(accent), bright(c[4]), bright(c[5]), text]
        return TerminalPalette(background: background, foreground: text, cursor: accent, selection: selection,
                               ansi: normal + brights)
    }
}
