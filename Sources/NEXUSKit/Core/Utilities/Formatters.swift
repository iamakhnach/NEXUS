import Foundation

extension Double {
    /// Безопасное преобразование: NaN, ±∞ и отрицательные значения дают nil вместо аварии.
    public var safeUInt64: UInt64? {
        guard isFinite, self >= 0 else { return nil }
        return self >= 1.8e19 ? UInt64.max : UInt64(self)
    }

    public var safeInt: Int? {
        guard isFinite, abs(self) < 9e18 else { return nil }
        return Int(self)
    }
}

/// Форматирование значений для русского интерфейса. nil всегда выводится как «—»,
/// а не как ноль.
public enum Fmt {
    public static let dash = "—"
    private static let locale = Locale(identifier: "ru_RU")

    private static func number(_ v: Double, _ decimals: Int) -> String {
        String(format: "%.\(decimals)f", locale: locale, v)
    }

    /// 1,5 ГБ · 512 МБ · 24 ГБ (основание 1024).
    public static func bytes(_ value: UInt64?) -> String {
        guard let value else { return dash }
        let units = ["Б", "КБ", "МБ", "ГБ", "ТБ", "ПБ"]
        var v = Double(value)
        var i = 0
        while v >= 1024, i < units.count - 1 { v /= 1024; i += 1 }
        if i == 0 { return "\(value) Б" }
        return "\(number(v, v < 10 ? 1 : 0)) \(units[i])"
    }

    public static func rate(_ bytesPerSecond: Double?) -> String {
        guard let v = bytesPerSecond, v >= 0, let whole = v.safeUInt64 else { return dash }
        if v < 1 { return "0 Б/с" }
        return bytes(whole) + "/с"
    }

    public static func percent(_ v: Double?) -> String {
        guard let v else { return dash }
        return "\(number(v, v < 10 ? 1 : 0)) %"
    }

    /// Для подписей осей: «50 %», без дробной части.
    public static func percentWhole(_ v: Double) -> String { "\(number(v, 0)) %" }

    public static func temperature(_ v: Double?) -> String {
        guard let v else { return dash }
        return "\(number(v, 0)) °C"
    }

    public static func frequency(mhz: Double?) -> String {
        guard let v = mhz else { return dash }
        return v >= 1000 ? "\(number(v / 1000, 2)) ГГц" : "\(number(v, 0)) МГц"
    }

    public static func power(_ w: Double?) -> String {
        guard let w else { return dash }
        return "\(number(w, w < 10 ? 1 : 0)) Вт"
    }

    public static func decimal(_ v: Double?, decimals: Int = 2) -> String {
        guard let v else { return dash }
        return number(v, decimals)
    }

    /// «5 д 03:12» или «03:12:09».
    public static func duration(_ seconds: Double?) -> String {
        guard let s = seconds, s >= 0, let total = s.safeInt else { return dash }
        let d = total / 86400, h = (total % 86400) / 3600, m = (total % 3600) / 60, sec = total % 60
        if d > 0 { return String(format: "%d д %02d:%02d", d, h, m) }
        return String(format: "%02d:%02d:%02d", h, m, sec)
    }

    public static func time(_ date: Date?) -> String {
        guard let date else { return dash }
        let f = DateFormatter()
        f.locale = locale
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }

    public static func dateTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = locale
        f.dateFormat = "dd.MM.yyyy HH:mm:ss"
        return f.string(from: date)
    }
}
