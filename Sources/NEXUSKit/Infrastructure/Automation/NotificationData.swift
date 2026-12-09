import Foundation

public enum NotificationKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case serverDisconnected, serverReconnected, cpuHigh, ramHigh, diskLow, cpuTemp, gpuTemp
    case taskFinished, scenarioError, transferFinished, serviceFailed
    public var id: String { rawValue }
    public var title: String { L10n.t("notif.kind.\(rawValue)") }

    /// Тип с числовым порогом.
    public var hasThreshold: Bool { [.cpuHigh, .ramHigh, .diskLow, .cpuTemp, .gpuTemp].contains(self) }
    /// Тип, который срабатывает по длительному превышению (а не по разовому событию).
    public var isSustained: Bool { hasThreshold }

    public var thresholdUnit: String {
        switch self {
        case .cpuHigh, .ramHigh: return "%"
        case .diskLow: return L10n.t("notif.unit.freePercent")
        case .cpuTemp, .gpuTemp: return "°C"
        default: return ""
        }
    }

    public var systemImage: String {
        switch self {
        case .serverDisconnected: return "bolt.horizontal.circle"
        case .serverReconnected: return "bolt.horizontal.circle.fill"
        case .cpuHigh: return "cpu"
        case .ramHigh: return "memorychip"
        case .diskLow: return "internaldrive"
        case .cpuTemp, .gpuTemp: return "thermometer.high"
        case .taskFinished: return "clock.badge.checkmark"
        case .scenarioError: return "exclamationmark.triangle"
        case .transferFinished: return "arrow.up.arrow.down.circle"
        case .serviceFailed: return "gearshape.2"
        }
    }
}

public struct NotificationRule: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var threshold: Double
    /// Сколько секунд превышение должно держаться, прежде чем прозвучит оповещение.
    public var durationSeconds: Double
    /// Повторное оповещение при непрерывном превышении (минуты); 0 — не повторять.
    public var renotifyMinutes: Double

    public init(enabled: Bool = true, threshold: Double = 0, durationSeconds: Double = 0, renotifyMinutes: Double = 0) {
        self.enabled = enabled; self.threshold = threshold; self.durationSeconds = durationSeconds; self.renotifyMinutes = renotifyMinutes
    }

    public static func defaults(for kind: NotificationKind) -> NotificationRule {
        switch kind {
        case .cpuHigh: return NotificationRule(threshold: 90, durationSeconds: 120, renotifyMinutes: 30)
        case .ramHigh: return NotificationRule(threshold: 90, durationSeconds: 120, renotifyMinutes: 30)
        case .diskLow: return NotificationRule(threshold: 10, durationSeconds: 0, renotifyMinutes: 360)
        case .cpuTemp: return NotificationRule(threshold: 85, durationSeconds: 60, renotifyMinutes: 30)
        case .gpuTemp: return NotificationRule(threshold: 85, durationSeconds: 60, renotifyMinutes: 30)
        default: return NotificationRule()
        }
    }
}

/// Режим тишины: оповещения записываются в центр уведомлений, но без всплывающих окон и звука.
public struct QuietMode: Codable, Equatable, Sendable {
    public var manual = false
    public var scheduled = false
    /// Минуты от полуночи.
    public var fromMinutes = 23 * 60
    public var toMinutes = 7 * 60

    public init() {}

    public func isActive(at date: Date, calendar: Calendar = .current) -> Bool {
        if manual { return true }
        guard scheduled, fromMinutes != toMinutes else { return false }
        let c = calendar.dateComponents([.hour, .minute], from: date)
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        return fromMinutes < toMinutes ? (m >= fromMinutes && m < toMinutes) : (m >= fromMinutes || m < toMinutes)
    }
}

public struct NotificationSettings: Codable, Equatable, Sendable {
    public var rules: [String: NotificationRule]
    /// nil — для всех серверов.
    public var serverIDs: [UUID]?
    public var sound: Bool
    /// Щелчки при нажатиях; nil (настройки прежних версий) — включены.
    public var clicks: Bool?
    public var systemNotifications: Bool
    public var quiet: QuietMode

    public init() {
        var r: [String: NotificationRule] = [:]
        for k in NotificationKind.allCases { r[k.rawValue] = .defaults(for: k) }
        rules = r; serverIDs = nil; sound = true; systemNotifications = true; quiet = QuietMode()
    }

    public func rule(_ k: NotificationKind) -> NotificationRule { rules[k.rawValue] ?? .defaults(for: k) }
    public mutating func setRule(_ k: NotificationKind, _ r: NotificationRule) { rules[k.rawValue] = r }

    public func allows(server: UUID?) -> Bool {
        guard let ids = serverIDs, let server else { return true }
        return ids.contains(server)
    }
}

public struct AppNotification: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var date: Date
    public var kind: NotificationKind
    public var serverID: UUID?
    public var serverName: String
    public var title: String
    public var body: String
    /// Не показывалась всплывающим окном (режим тишины или системные уведомления выключены).
    public var silent: Bool
    public var read: Bool
}

/// Дедупликация длительных превышений: оповещение один раз, повтор только по правилу, сообщение о возврате в норму.
public struct ThresholdTracker: Sendable {
    public enum Decision: Equatable, Sendable { case none, fire, refire, recovered }

    struct State: Sendable {
        var since: Date?
        var firedAt: Date?
        var lastNotified: Date?
    }

    private var states: [String: State] = [:]

    public init() {}

    public mutating func evaluate(key: String, exceeded: Bool, now: Date, rule: NotificationRule) -> Decision {
        var s = states[key] ?? State()
        defer { states[key] = s }
        if exceeded {
            if s.since == nil { s.since = now }
            if s.firedAt == nil {
                if now.timeIntervalSince(s.since!) >= rule.durationSeconds {
                    s.firedAt = now; s.lastNotified = now
                    return .fire
                }
                return .none
            }
            if rule.renotifyMinutes > 0, let last = s.lastNotified, now.timeIntervalSince(last) >= rule.renotifyMinutes * 60 {
                s.lastNotified = now
                return .refire
            }
            return .none
        }
        let wasFired = s.firedAt != nil
        s = State()
        return wasFired ? .recovered : .none
    }

    public mutating func reset(prefix: String) { states = states.filter { !$0.key.hasPrefix(prefix) } }
}

/// Подавляет одинаковые разовые события, повторившиеся быстрее заданного интервала (например, мигающее соединение).
public struct EventDeduper: Sendable {
    private var last: [String: Date] = [:]
    public init() {}

    public mutating func shouldDeliver(key: String, now: Date, minInterval: TimeInterval) -> Bool {
        if let l = last[key], now.timeIntervalSince(l) < minInterval { return false }
        last[key] = now
        return true
    }
}

// MARK: - Фоновая проверка сервера

public struct WatchSample: Equatable, Sendable {
    public struct Disk: Equatable, Sendable {
        public var mount: String; public var freePercent: Double
        public init(mount: String, freePercent: Double) { self.mount = mount; self.freePercent = freePercent }
    }
    public var cpuPercent: Double?
    public var memoryPercent: Double?
    public var disks: [Disk]
    public var cpuTemperature: Double?
    public var gpuTemperature: Double?
    public var failedUnits: [String]
    public var systemdAvailable: Bool
    public var tasks: [String: (name: String, lastRun: TaskRun?)]

    public init(cpuPercent: Double?, memoryPercent: Double?, disks: [Disk], cpuTemperature: Double?, gpuTemperature: Double?, failedUnits: [String],
                systemdAvailable: Bool, tasks: [String: (name: String, lastRun: TaskRun?)]) {
        self.cpuPercent = cpuPercent; self.memoryPercent = memoryPercent; self.disks = disks; self.cpuTemperature = cpuTemperature
        self.gpuTemperature = gpuTemperature; self.failedUnits = failedUnits; self.systemdAvailable = systemdAvailable; self.tasks = tasks
    }

    public static func == (a: WatchSample, b: WatchSample) -> Bool {
        a.cpuPercent == b.cpuPercent && a.memoryPercent == b.memoryPercent && a.disks == b.disks && a.cpuTemperature == b.cpuTemperature
            && a.gpuTemperature == b.gpuTemperature && a.failedUnits == b.failedUnits && a.systemdAvailable == b.systemdAvailable
            && a.tasks.mapValues { [$0.name, "\($0.lastRun?.start.timeIntervalSince1970 ?? 0)"] } == b.tasks.mapValues { [$0.name, "\($0.lastRun?.start.timeIntervalSince1970 ?? 0)"] }
    }
}

public enum WatchScript {
    /// Один небольшой запрос: CPU (два замера с паузой), память, диски, температуры, ошибочные службы, последние запуски задач.
    public static func sample(gapSeconds: Double = 1) -> String {
        let gap = String(format: "%.1f", max(0, gapSeconds))
        return #"""
        LC_ALL=C; export LC_ALL
        P="${NEXUS_PROC:-/proc}"; S="${NEXUS_SYS:-/sys}"; H="${NEXUS_HOME:-$HOME}"; D="$H/.local/share/nexus-tasks"
        SC="${NEXUS_SYSTEMCTL:-systemctl}"
        echo "@@begin"
        echo "@@cpu1"; grep '^cpu ' "$P/stat" 2>/dev/null </dev/null
        sleep GAP
        echo "@@cpu2"; grep '^cpu ' "$P/stat" 2>/dev/null </dev/null
        echo "@@mem"; grep -E '^(MemTotal|MemAvailable):' "$P/meminfo" 2>/dev/null </dev/null
        echo "@@df"; df -Pk 2>/dev/null </dev/null | grep -v -E '^(tmpfs|devtmpfs|overlay|squashfs|none|udev|shm)' | tail -n +2
        echo "@@temps"
        for z in "$S"/class/thermal/thermal_zone*; do
          [ -e "$z/temp" ] || continue
          printf "%s|%s\n" "$(cat "$z/type" 2>/dev/null </dev/null)" "$(cat "$z/temp" 2>/dev/null </dev/null)"
        done
        for h in "$S"/class/hwmon/hwmon*; do
          [ -e "$h/name" ] || continue
          n=$(cat "$h/name" 2>/dev/null </dev/null)
          for t in "$h"/temp*_input; do [ -e "$t" ] && printf "%s|%s\n" "$n" "$(cat "$t" 2>/dev/null </dev/null)"; done
        done
        echo "@@gpu"; if command -v nvidia-smi >/dev/null 2>&1; then nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits 2>/dev/null </dev/null; fi
        echo "@@systemd"; if [ -d "${NEXUS_RUN_SYSTEMD:-/run/systemd/system}" ] && command -v "$SC" >/dev/null 2>&1; then echo yes; else echo no; fi
        echo "@@failed"; if [ -d "${NEXUS_RUN_SYSTEMD:-/run/systemd/system}" ]; then "$SC" list-units --type=service --state=failed --no-legend --no-pager --plain 2>/dev/null </dev/null | cut -d' ' -f1; fi
        echo "@@tasks"
        for f in "$D"/*.json; do [ -f "$f" ] || continue; cat "$f" 2>/dev/null </dev/null; echo; done
        echo "@@runs"
        for f in "$D"/*.runs; do [ -f "$f" ] || continue; b=${f##*/}; echo "##${b%.runs}"; tail -n 1 "$f" 2>/dev/null </dev/null; done
        echo "@@end"

        """#.replacingOccurrences(of: "GAP", with: gap)
    }

    public static func parse(_ output: String) -> WatchSample? {
        let s = Sections.parse(output)
        guard s["begin"] != nil, s["end"] != nil else { return nil }
        func total(_ t: String?) -> (idle: UInt64, total: UInt64)? {
            guard let l = t?.split(separator: "\n").first else { return nil }
            let v = l.split(separator: " ", omittingEmptySubsequences: true).dropFirst().compactMap { UInt64($0) }
            guard v.count >= 4 else { return nil }
            let all = v.prefix(8).reduce(0, &+)
            return (v[3] &+ (v.count > 4 ? v[4] : 0), all)
        }
        var cpu: Double?
        if let a = total(s["cpu1"]), let b = total(s["cpu2"]), b.total > a.total {
            let dT = Double(b.total - a.total), dI = Double(b.idle >= a.idle ? b.idle - a.idle : 0)
            cpu = max(0, min(100, (1 - dI / dT) * 100))
        }
        var mem: Double?
        var mt: Double?, ma: Double?
        for l in (s["mem"] ?? "").split(separator: "\n") {
            let p = l.split(separator: " ", omittingEmptySubsequences: true)
            guard p.count >= 2, let v = Double(p[1]) else { continue }
            if p[0] == "MemTotal:" { mt = v } else if p[0] == "MemAvailable:" { ma = v }
        }
        if let mt, mt > 0, let ma { mem = max(0, min(100, (1 - ma / mt) * 100)) }

        var disks: [WatchSample.Disk] = []
        for l in (s["df"] ?? "").split(separator: "\n") {
            let p = l.split(separator: " ", omittingEmptySubsequences: true)
            guard p.count >= 6, let total = Double(p[1]), total > 0, let avail = Double(p[3]) else { continue }
            let mount = p[5...].joined(separator: " ")
            if mount.hasPrefix("/snap") || mount.hasPrefix("/boot/efi") || mount.hasPrefix("/run") || mount.hasPrefix("/sys") || mount.hasPrefix("/dev") { continue }
            disks.append(.init(mount: mount, freePercent: avail / total * 100))
        }

        var cpuT: Double?
        for l in (s["temps"] ?? "").split(separator: "\n") {
            let p = l.split(separator: "|", omittingEmptySubsequences: false)
            guard p.count == 2, let raw = Double(p[1].trimmingCharacters(in: .whitespaces)) else { continue }
            let name = p[0].lowercased()
            guard ["x86_pkg_temp", "cpu", "coretemp", "k10temp", "zenpower", "cpu_thermal", "soc"].contains(where: { name.contains($0) }) else { continue }
            let c = raw > 1000 ? raw / 1000 : raw
            if c > 0 && c < 150 { cpuT = max(cpuT ?? 0, c) }
        }
        let gpuT = (s["gpu"] ?? "").split(separator: "\n").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }.max()

        let failed = (s["failed"] ?? "").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasSuffix(".service") }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        var tasks: [String: (name: String, lastRun: TaskRun?)] = [:]
        for l in (s["tasks"] ?? "").split(separator: "\n") {
            if let d = l.data(using: .utf8), let m = try? dec.decode(ManagedTaskMeta.self, from: d), TaskID.isValid(m.id) { tasks[m.id] = (m.name, nil) }
        }
        var cur: String?
        for l in (s["runs"] ?? "").split(separator: "\n") {
            if l.hasPrefix("##") { cur = String(l.dropFirst(2)); continue }
            let f = l.split(separator: "|")
            if let c = cur, f.count == 3, let a = Double(f[0]), let b = Double(f[1]), let rc = Int(f[2]) {
                let run = TaskRun(start: Date(timeIntervalSince1970: a), end: Date(timeIntervalSince1970: b), exitCode: rc)
                tasks[c, default: (c, nil)].lastRun = run
            }
        }
        return WatchSample(cpuPercent: cpu, memoryPercent: mem, disks: disks, cpuTemperature: cpuT, gpuTemperature: gpuT, failedUnits: failed,
                           systemdAvailable: (s["systemd"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == "yes", tasks: tasks)
    }
}

/// Правила: какие оповещения вызывает очередной замер. Чистая функция состояния — легко проверяется.
public struct WatchEvaluator: Sendable {
    public struct Event: Equatable, Sendable {
        public var kind: NotificationKind
        public var title: String
        public var body: String
        public var key: String
    }

    private var tracker = ThresholdTracker()
    private var knownFailed: Set<String>?
    private var knownRuns: [String: Date] = [:]
    private var primed = false

    public init() {}

    public mutating func evaluate(_ w: WatchSample, settings: NotificationSettings, serverName: String, now: Date) -> [Event] {
        var out: [Event] = []
        func sustained(_ kind: NotificationKind, key: String, value: Double?, exceeded: (Double, Double) -> Bool, fmt: (Double) -> String, detail: String = "") {
            let rule = settings.rule(kind)
            guard rule.enabled else { tracker.reset(prefix: "\(kind.rawValue)|"); return }
            guard let value else { return }
            let d = tracker.evaluate(key: "\(kind.rawValue)|\(key)", exceeded: exceeded(value, rule.threshold), now: now, rule: rule)
            switch d {
            case .fire, .refire:
                out.append(Event(kind: kind, title: L10n.t("notif.title.\(kind.rawValue)", serverName), body: L10n.t("notif.body.\(kind.rawValue)", fmt(value), fmt(rule.threshold), detail), key: "\(kind.rawValue)|\(key)"))
            case .recovered:
                out.append(Event(kind: kind, title: L10n.t("notif.title.recovered", serverName), body: L10n.t("notif.body.recovered", kind.title, detail.isEmpty ? fmt(value) : "\(detail): \(fmt(value))"), key: "\(kind.rawValue)|\(key)|ok"))
            case .none: break
            }
        }
        func pct(_ v: Double) -> String { String(format: "%.0f %%", v) }
        func deg(_ v: Double) -> String { String(format: "%.0f °C", v) }
        sustained(.cpuHigh, key: "cpu", value: w.cpuPercent, exceeded: { $0 >= $1 }, fmt: pct)
        sustained(.ramHigh, key: "ram", value: w.memoryPercent, exceeded: { $0 >= $1 }, fmt: pct)
        for d in w.disks { sustained(.diskLow, key: d.mount, value: d.freePercent, exceeded: { $0 <= $1 }, fmt: pct, detail: d.mount) }
        sustained(.cpuTemp, key: "cpuTemp", value: w.cpuTemperature, exceeded: { $0 >= $1 }, fmt: deg)
        sustained(.gpuTemp, key: "gpuTemp", value: w.gpuTemperature, exceeded: { $0 >= $1 }, fmt: deg)

        // Разовые события: сравниваем с предыдущим замером, первый замер только запоминается.
        let failed = Set(w.failedUnits)
        if let known = knownFailed, settings.rule(.serviceFailed).enabled {
            for u in failed.subtracting(known).sorted() {
                out.append(Event(kind: .serviceFailed, title: L10n.t("notif.title.serviceFailed", serverName), body: L10n.t("notif.body.serviceFailed", u), key: "serviceFailed|\(u)"))
            }
        }
        if w.systemdAvailable { knownFailed = failed }
        if settings.rule(.taskFinished).enabled {
            for (id, t) in w.tasks.sorted(by: { $0.key < $1.key }) {
                guard let r = t.lastRun else { continue }
                if primed, let prev = knownRuns[id], r.start > prev {
                    out.append(Event(kind: .taskFinished, title: L10n.t(r.ok ? "notif.title.taskOk" : "notif.title.taskFail", t.name, serverName),
                                     body: L10n.t(r.ok ? "notif.body.taskOk" : "notif.body.taskFail", Int(r.duration), r.exitCode), key: "taskFinished|\(id)|\(Int(r.start.timeIntervalSince1970))"))
                } else if primed, knownRuns[id] == nil {
                    out.append(Event(kind: .taskFinished, title: L10n.t(r.ok ? "notif.title.taskOk" : "notif.title.taskFail", t.name, serverName),
                                     body: L10n.t(r.ok ? "notif.body.taskOk" : "notif.body.taskFail", Int(r.duration), r.exitCode), key: "taskFinished|\(id)|\(Int(r.start.timeIntervalSince1970))"))
                }
                knownRuns[id] = r.start
            }
        }
        primed = true
        return out
    }
}
