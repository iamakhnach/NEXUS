import Foundation

/// Расписание, которое пользователь собирает в визуальном редакторе. Из него строятся
/// выражение cron, значение OnCalendar для systemd-таймера и понятное описание на русском.
public struct ScheduleSpec: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable { case everyMinutes, hourly, daily, weekly, monthly, custom }

    public var kind: Kind
    /// everyMinutes: шаг в минутах (1–59).
    public var interval: Int
    public var minute: Int
    public var hour: Int
    /// 1 = понедельник … 7 = воскресенье.
    public var weekdays: [Int]
    public var dayOfMonth: Int
    public var custom: String

    public init(kind: Kind = .daily, interval: Int = 5, minute: Int = 0, hour: Int = 3, weekdays: [Int] = [1],
                dayOfMonth: Int = 1, custom: String = "") {
        self.kind = kind; self.interval = interval; self.minute = minute; self.hour = hour
        self.weekdays = weekdays; self.dayOfMonth = dayOfMonth; self.custom = custom
    }

    static let dayNamesCron = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
    static let dayNamesSystemd = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]

    /// nil — расписание корректно; иначе причина.
    public var validationError: String? {
        switch kind {
        case .everyMinutes: return (1...59).contains(interval) ? nil : L10n.t("sched.error.interval")
        case .hourly: return (0...59).contains(minute) ? nil : L10n.t("sched.error.minute")
        case .daily: return (0...23).contains(hour) && (0...59).contains(minute) ? nil : L10n.t("sched.error.time")
        case .weekly:
            if weekdays.isEmpty || !weekdays.allSatisfy({ (1...7).contains($0) }) { return L10n.t("sched.error.weekdays") }
            return (0...23).contains(hour) && (0...59).contains(minute) ? nil : L10n.t("sched.error.time")
        case .monthly:
            if !(1...31).contains(dayOfMonth) { return L10n.t("sched.error.day") }
            return (0...23).contains(hour) && (0...59).contains(minute) ? nil : L10n.t("sched.error.time")
        case .custom: return CronExpression.validate(custom)
        }
    }

    public var cronExpression: String? {
        guard validationError == nil else { return nil }
        switch kind {
        case .everyMinutes: return interval == 1 ? "* * * * *" : "*/\(interval) * * * *"
        case .hourly: return "\(minute) * * * *"
        case .daily: return "\(minute) \(hour) * * *"
        case .weekly:
            let d = Set(weekdays).sorted().map { $0 % 7 }.sorted().map(String.init).joined(separator: ",")
            return "\(minute) \(hour) * * \(d)"
        case .monthly: return "\(minute) \(hour) \(dayOfMonth) * *"
        case .custom: return CronExpression.normalize(custom)
        }
    }

    /// Значение OnCalendar для systemd (nil — выражение нельзя выразить).
    public var onCalendar: String? {
        guard validationError == nil else { return nil }
        func hm(_ h: Int, _ m: Int) -> String { String(format: "%02d:%02d:00", h, m) }
        switch kind {
        case .everyMinutes: return "*-*-* *:0/\(interval):00"
        case .hourly: return "*-*-* *:\(String(format: "%02d", minute)):00"
        case .daily: return "*-*-* \(hm(hour, minute))"
        case .weekly:
            let names = Set(weekdays).sorted().map { Self.dayNamesSystemd[$0 - 1] }.joined(separator: ",")
            return "\(names) *-*-* \(hm(hour, minute))"
        case .monthly: return "*-*-\(dayOfMonth) \(hm(hour, minute))"
        case .custom: return CronExpression.onCalendar(custom)
        }
    }

    /// Понятное описание для окна сохранения.
    public var humanDescription: String {
        if let e = validationError { return e }
        func time() -> String { String(format: "%02d:%02d", hour, minute) }
        switch kind {
        case .everyMinutes: return interval == 1 ? L10n.t("sched.desc.everyMinute") : L10n.t("sched.desc.everyMinutes", interval, RussianPlural.minutes(interval))
        case .hourly: return L10n.t("sched.desc.hourly", minute)
        case .daily: return L10n.t("sched.desc.daily", time())
        case .weekly:
            let set = Set(weekdays)
            if set.count == 7 { return L10n.t("sched.desc.daily", time()) }
            if set == [1, 2, 3, 4, 5] { return L10n.t("sched.desc.weekdays", time()) }
            if set == [6, 7] { return L10n.t("sched.desc.weekend", time()) }
            let names = set.sorted().map { L10n.t("sched.day.dat.\($0)") }
            return L10n.t("sched.desc.weekly", Self.joinRu(names), time())
        case .monthly: return L10n.t("sched.desc.monthly", dayOfMonth, time())
        case .custom:
            if let s = CronExpression.parse(custom), s.kind != .custom { return s.humanDescription }
            return L10n.t("sched.desc.custom", CronExpression.normalize(custom))
        }
    }

    static func joinRu(_ l: [String]) -> String {
        guard l.count > 1 else { return l.first ?? "" }
        return l.dropLast().joined(separator: ", ") + " " + L10n.t("sched.and") + " " + l.last!
    }
}

public enum RussianPlural {
    public static func minutes(_ n: Int) -> String { form(n, "минуту", "минуты", "минут") }
    public static func form(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
        let m100 = n % 100, m10 = n % 10
        if m100 >= 11 && m100 <= 14 { return many }
        if m10 == 1 { return one }
        if (2...4).contains(m10) { return few }
        return many
    }
}

public enum CronExpression {
    static let macros: [String: String] = ["@yearly": "0 0 1 1 *", "@annually": "0 0 1 1 *", "@monthly": "0 0 1 * *",
                                           "@weekly": "0 0 * * 0", "@daily": "0 0 * * *", "@midnight": "0 0 * * *", "@hourly": "0 * * * *"]
    static let months = ["jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6, "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12]
    static let days = ["sun": 0, "mon": 1, "tue": 2, "wed": 3, "thu": 4, "fri": 5, "sat": 6]

    public static func normalize(_ s: String) -> String {
        let t = s.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
        return macros[t.lowercased()] ?? t
    }

    /// Одно поле: «*», число, диапазон, список, шаг («*/5», «1-10/2»), имена месяцев и дней.
    static func fieldValid(_ f: String, _ range: ClosedRange<Int>, names: [String: Int]) -> Bool {
        guard !f.isEmpty else { return false }
        for part in f.split(separator: ",", omittingEmptySubsequences: false) {
            let stepSplit = part.split(separator: "/", omittingEmptySubsequences: false)
            guard stepSplit.count <= 2 else { return false }
            if stepSplit.count == 2 { guard let st = Int(stepSplit[1]), st >= 1 else { return false } }
            let base = String(stepSplit[0])
            if base == "*" { continue }
            let ends = base.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            guard ends.count <= 2 else { return false }
            let vals = ends.map { Int($0) ?? names[$0.lowercased()] }
            guard vals.allSatisfy({ $0 != nil && range.contains($0! ) || (range == 0...6 && $0 == 7) }) else { return false }
            if vals.count == 2, vals[0]! > vals[1]! { return false }
        }
        return true
    }

    public static func validate(_ expr: String) -> String? {
        let e = normalize(expr)
        let f = e.split(separator: " ").map(String.init)
        guard f.count == 5 else { return L10n.t("sched.error.cron.fields") }
        let spec: [(String, ClosedRange<Int>, [String: Int])] = [
            (L10n.t("sched.field.minute"), 0...59, [:]), (L10n.t("sched.field.hour"), 0...23, [:]),
            (L10n.t("sched.field.day"), 1...31, [:]), (L10n.t("sched.field.month"), 1...12, months),
            (L10n.t("sched.field.weekday"), 0...6, days),
        ]
        for (i, s) in spec.enumerated() where !fieldValid(f[i], s.1, names: s.2) {
            return L10n.t("sched.error.cron.field", s.0, f[i])
        }
        return nil
    }

    /// Простые выражения разбираются обратно в визуальный вид; остальные остаются «своими».
    public static func parse(_ expr: String) -> ScheduleSpec? {
        let e = normalize(expr)
        guard validate(e) == nil else { return nil }
        let f = e.split(separator: " ").map(String.init)
        func num(_ s: String) -> Int? { Int(s) }
        if f[2] == "*", f[3] == "*", f[4] == "*" {
            if f[0] == "*", f[1] == "*" { return ScheduleSpec(kind: .everyMinutes, interval: 1) }
            if f[0].hasPrefix("*/"), f[1] == "*", let n = num(String(f[0].dropFirst(2))), (2...59).contains(n) { return ScheduleSpec(kind: .everyMinutes, interval: n) }
            if let m = num(f[0]), f[1] == "*" { return ScheduleSpec(kind: .hourly, minute: m) }
            if let m = num(f[0]), let h = num(f[1]) { return ScheduleSpec(kind: .daily, minute: m, hour: h) }
        }
        if let m = num(f[0]), let h = num(f[1]), f[3] == "*" {
            if f[2] == "*", f[4] != "*" {
                var ds: [Int] = []
                for p in f[4].split(separator: ",") {
                    if let v = Int(p) { ds.append(v == 0 ? 7 : v) }
                    else if let v = days[p.lowercased()] { ds.append(v == 0 ? 7 : v) }
                    else if p.contains("-") {
                        let r = p.split(separator: "-").map { Int($0) ?? days[$0.lowercased()] }
                        guard r.count == 2, let a = r[0], let b = r[1], a <= b else { return nil }
                        ds += (a...b).map { $0 == 0 ? 7 : $0 }
                    } else { return nil }
                }
                return ScheduleSpec(kind: .weekly, minute: m, hour: h, weekdays: Array(Set(ds)).sorted())
            }
            if f[4] == "*", let d = num(f[2]) { return ScheduleSpec(kind: .monthly, minute: m, hour: h, dayOfMonth: d) }
        }
        return ScheduleSpec(kind: .custom, custom: e)
    }

    /// Приблизительное преобразование cron → OnCalendar (поле за полем).
    public static func onCalendar(_ expr: String) -> String? {
        let e = normalize(expr)
        guard validate(e) == nil else { return nil }
        let f = e.split(separator: " ").map(String.init)
        func conv(_ s: String, first: Int, names: [String]?) -> String {
            s.split(separator: ",").map { part -> String in
                var p = String(part)
                var step = ""
                if let i = p.firstIndex(of: "/") { step = String(p[p.index(after: i)...]); p = String(p[..<i]) }
                func name(_ v: String) -> String {
                    guard let names else { return v }
                    if let n = Int(v) { return names[n % names.count == 0 && names.count == 7 ? (n == 7 ? 0 : n) : n % names.count] }
                    return v.prefix(1).uppercased() + v.dropFirst().lowercased()
                }
                var base = p == "*" ? "*" : p.split(separator: "-").map { name(String($0)) }.joined(separator: "..")
                if !step.isEmpty { base = (p == "*" ? "\(first)" : base) + "/" + step }
                return base
            }.joined(separator: ",")
        }
        let dowNames = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let monthPart = f[3] == "*" ? "*" : conv(f[3], first: 1, names: nil).split(separator: ",").map { s -> String in
            if let n = Int(s) { return String(format: "%02d", n) }
            return String(s)
        }.joined(separator: ",")
        let dom = f[2] == "*" ? "*" : conv(f[2], first: 1, names: nil)
        let dow = f[4] == "*" ? "" : conv(f[4], first: 0, names: dowNames) + " "
        let hour = f[1] == "*" ? "*" : conv(f[1], first: 0, names: nil)
        let minute = f[0] == "*" ? "*" : conv(f[0], first: 0, names: nil)
        return "\(dow)*-\(monthPart)-\(dom) \(hour):\(minute):00"
    }
}
