import Foundation

public enum TaskMechanism: String, Codable, CaseIterable, Sendable {
    case cron, timer
    public var title: String { L10n.t("sched.mech.\(rawValue)") }
}

/// Задача, созданная приложением: метаданные лежат на сервере в ~/.local/share/nexus-tasks/<id>.json.
public struct ManagedTaskMeta: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var mechanism: TaskMechanism
    public var schedule: ScheduleSpec
    public var command: String
    public var created: Date

    public init(id: String, name: String, mechanism: TaskMechanism, schedule: ScheduleSpec, command: String, created: Date = Date()) {
        self.id = id; self.name = name; self.mechanism = mechanism; self.schedule = schedule
        self.command = command; self.created = created
    }
}

public struct TaskRun: Equatable, Sendable, Identifiable {
    public var start: Date
    public var end: Date
    public var exitCode: Int
    public var id: Date { start }
    public init(start: Date, end: Date, exitCode: Int) { self.start = start; self.end = end; self.exitCode = exitCode }
    public var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }
    public var ok: Bool { exitCode == 0 }
}

public struct ScheduledTask: Identifiable, Equatable, Sendable {
    public var meta: ManagedTaskMeta
    public var enabled: Bool
    public var nextRun: Date?
    public var runs: [TaskRun]
    /// Расписание в файле задачи расходится с тем, что сейчас стоит в cron/systemd (кто-то изменил вручную).
    public var driftNote: String?
    public var id: String { meta.id }
    public var lastRun: TaskRun? { runs.last }
}

/// Запись, созданная не приложением. Показывается для информации, приложение её не меняет.
public struct ForeignTask: Identifiable, Equatable, Sendable {
    public enum Source: String, Sendable { case userCron, systemCron, timer }
    public var source: Source
    public var schedule: String
    public var command: String
    public var detail: String
    public var id: String { "\(source.rawValue)|\(schedule)|\(command)|\(detail)" }
}

public struct SchedulerListing: Equatable, Sendable {
    public var tasks: [ScheduledTask]
    public var foreign: [ForeignTask]
    public var systemd: Bool
    public var cronAvailable: Bool
    public var crontabChecksum: String
    public var home: String
    public var login: String
    /// Текущий crontab пользователя целиком (для точечного редактирования своих строк).
    public var crontabText: String = ""
}

public enum TaskID {
    public static func make() -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<10).map { _ in chars.randomElement()! })
    }
    public static func isValid(_ s: String) -> Bool {
        s.count >= 6 && s.count <= 32 && s.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isLowercase || ("0"..."9").contains(Character($0))) }
    }
}

/// Строки crontab: приложение трогает только свои (метка `# nexus:<id>`), остальное сохраняется как есть.
public struct CronTable: Equatable, Sendable {
    public var lines: [String]

    public init(text: String) {
        var l = text.components(separatedBy: "\n")
        if l.last == "" { l.removeLast() }
        lines = l
    }

    public var text: String { lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n" }

    static func marker(_ id: String) -> String { "# nexus:\(id)" }
    static let pausedPrefix = "#nexus-paused# "

    public static func line(id: String, expression: String, scriptPath: String, enabled: Bool) -> String {
        let body = "\(expression) /bin/sh \(ShellQuote.quote(scriptPath)) \(marker(id))"
        return enabled ? body : pausedPrefix + body
    }

    func index(of id: String) -> Int? { lines.firstIndex { $0.hasSuffix(Self.marker(id)) } }

    public func contains(id: String) -> Bool { index(of: id) != nil }

    public func isEnabled(id: String) -> Bool? {
        guard let i = index(of: id) else { return nil }
        return !lines[i].hasPrefix(Self.pausedPrefix)
    }

    /// Выражение расписания в строке задачи (для сверки с файлом метаданных).
    public func expression(id: String) -> String? {
        guard let i = index(of: id) else { return nil }
        var l = lines[i]
        if l.hasPrefix(Self.pausedPrefix) { l.removeFirst(Self.pausedPrefix.count) }
        let f = l.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true)
        guard f.count >= 5 else { return nil }
        return f.prefix(5).joined(separator: " ")
    }

    public func upserting(id: String, expression: String, scriptPath: String, enabled: Bool) -> CronTable {
        var t = self
        let new = Self.line(id: id, expression: expression, scriptPath: scriptPath, enabled: enabled)
        if let i = t.index(of: id) { t.lines[i] = new } else { t.lines.append(new) }
        return t
    }

    public func removing(id: String) -> CronTable {
        var t = self
        t.lines.removeAll { $0.hasSuffix(Self.marker(id)) }
        return t
    }

    /// Чужие строки (не комментарии, не переменные окружения и не наши).
    public var foreignEntries: [(schedule: String, command: String)] {
        var out: [(String, String)] = []
        for raw in lines {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.isEmpty || l.hasPrefix("#") || l.range(of: "# nexus:") != nil { continue }
            if l.range(of: #"^[A-Za-z_][A-Za-z0-9_]*\s*="#, options: .regularExpression) != nil { continue }
            if l.hasPrefix("@") {
                let f = l.split(separator: " ", maxSplits: 1)
                if f.count == 2 { out.append((String(f[0]), String(f[1]))) }
                continue
            }
            let f = l.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true)
            if f.count == 6 { out.append((f.prefix(5).joined(separator: " "), String(f[5]))) }
        }
        return out
    }
}

public enum SchedulerScript {
    public static let directory = ".local/share/nexus-tasks"

    /// $HOME определяется на сервере. NEXUS_* — только для проверок на фикстурах.
    static let preamble = #"""
    LC_ALL=C; export LC_ALL
    H="${NEXUS_HOME:-$HOME}"; D="$H/.local/share/nexus-tasks"
    CT="${NEXUS_CRONTAB:-crontab}"; SC="${NEXUS_SYSTEMCTL:-systemctl}"
    """#

    public static func list() -> String {
        preamble + #"""

        echo "@@begin"
        echo "@@home"; echo "$H"
        echo "@@login"; id -un 2>/dev/null </dev/null
        echo "@@systemd"; if [ -d "${NEXUS_RUN_SYSTEMD:-/run/systemd/system}" ] && command -v "$SC" >/dev/null 2>&1; then echo yes; else echo no; fi
        echo "@@cronavail"; if command -v "$CT" >/dev/null 2>&1; then echo yes; else echo no; fi
        echo "@@crontab"; "$CT" -l 2>/dev/null </dev/null
        echo "@@cronsum"; "$CT" -l 2>/dev/null </dev/null | cksum | cut -d' ' -f1
        echo "@@systemcron"
        for f in "${NEXUS_ETC:-/etc}/crontab" "${NEXUS_ETC:-/etc}"/cron.d/*; do
          [ -f "$f" ] || continue
          grep -v '^[[:space:]]*#' "$f" 2>/dev/null </dev/null | grep -v '^[[:space:]]*$' | sed "s|^|$f	|"
        done
        echo "@@tasks"
        for f in "$D"/*.json; do
          [ -f "$f" ] || continue
          cat "$f" 2>/dev/null </dev/null; echo
        done
        echo "@@runs"
        for f in "$D"/*.runs; do
          [ -f "$f" ] || continue
          b=${f##*/}; echo "##${b%.runs}"; tail -n 100 "$f" 2>/dev/null </dev/null
        done
        echo "@@timers"
        if [ -d "${NEXUS_RUN_SYSTEMD:-/run/systemd/system}" ]; then
          "$SC" list-units --type=timer --all --no-legend --no-pager --plain 2>/dev/null </dev/null
        fi
        echo "@@timerinfo"
        for f in "$D"/*.json; do
          [ -f "$f" ] || continue
          b=${f##*/}; id=${b%.json}
          if [ -f "${NEXUS_UNIT_DIR:-/etc/systemd/system}/nexus-$id.timer" ]; then
            echo "##$id"
            "$SC" show "nexus-$id.timer" --no-pager -p ActiveState,UnitFileState,NextElapseUSecRealtime,OnCalendar 2>/dev/null </dev/null
          fi
        done
        echo "@@end"

        """#
    }

    /// Файлы задачи: команда, обёртка с журналом запусков и метаданные. Права только владельцу.
    public static func writeFiles(meta: ManagedTaskMeta, home: String) throws -> String {
        let dir = "\(home)/\(directory)"
        guard ShellQuote.isSafePath(dir), TaskID.isValid(meta.id) else { throw AdminError.failed(L10n.t("sched.error.badTask")) }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        let json = try enc.encode(meta)
        let cmd = Data((meta.command.hasSuffix("\n") ? meta.command : meta.command + "\n").utf8).base64EncodedString()
        let r64 = Data(runnerScript(dir: dir, id: meta.id).utf8).base64EncodedString()
        let j64 = json.base64EncodedString()
        let d = ShellQuote.quote(dir), id = meta.id
        return """
        LC_ALL=C; export LC_ALL
        umask 077
        mkdir -p \(d) || exit 1
        printf %s '\(cmd)' | base64 -d > \(d)/\(id).cmd || exit 1
        printf %s '\(r64)' | base64 -d > \(d)/\(id).sh || exit 1
        printf %s '\(j64)' | base64 -d > \(d)/\(id).json || exit 1
        chmod 700 \(d)/\(id).sh
        echo ok

        """
    }

    /// Обёртка запуска. Пути записаны буквально (а не через переменные), чтобы пустое значение не могло изменить цель.
    static func runnerScript(dir: String, id: String) -> String {
        let base = ShellQuote.quote("\(dir)/\(id)")
        let out = ShellQuote.quote("\(dir)/\(id).out")
        let last = ShellQuote.quote("\(dir)/\(id).last")
        let runs = ShellQuote.quote("\(dir)/\(id).runs")
        let tmp = ShellQuote.quote("\(dir)/\(id).runs.tmp")
        let cmd = ShellQuote.quote("\(dir)/\(id).cmd")
        _ = base
        return """
        #!/bin/sh
        # Создано NEXUS (задача \(id)). Изменения вручную будут перезаписаны при редактировании задачи в приложении.
        S=$(date +%s)
        sh \(cmd) > \(out) 2>&1 </dev/null
        RC=$?
        E=$(date +%s)
        head -c 20000 \(out) > \(last)
        echo "$S|$E|$RC" >> \(runs)
        tail -n 200 \(runs) > \(tmp) && mv \(tmp) \(runs)
        exit $RC

        """
    }

    /// Запись crontab с проверкой, что за время работы окна его никто не менял (контрольная сумма), и резервной копией.
    public static func writeCrontab(_ table: CronTable, expectChecksum: String) -> String {
        let b64 = Data(table.text.utf8).base64EncodedString()
        let sum = expectChecksum.filter { $0.isNumber }
        return preamble + """

        umask 077
        cur=$("$CT" -l 2>/dev/null </dev/null | cksum | cut -d' ' -f1)
        if [ "$cur" != '\(sum)' ]; then echo "crontab изменился во время редактирования" >&2; exit 3; fi
        mkdir -p "$D"
        "$CT" -l > "$D/crontab.backup" 2>/dev/null </dev/null
        printf %s '\(b64)' | base64 -d | "$CT" - || exit 1
        echo ok

        """
    }

    public static func lastOutput(id: String, home: String) -> String? {
        guard TaskID.isValid(id), ShellQuote.isSafePath(home) else { return nil }
        return "cat \(ShellQuote.quote("\(home)/\(directory)/\(id).last")) 2>/dev/null </dev/null"
    }

    public static func runNow(id: String, home: String) -> String? {
        guard TaskID.isValid(id), ShellQuote.isSafePath(home) else { return nil }
        return "/bin/sh \(ShellQuote.quote("\(home)/\(directory)/\(id).sh")) </dev/null >/dev/null 2>&1; echo $?"
    }

    /// Удаление файлов задачи. Каждый путь — полный литерал с проверенным id.
    public static func removeFiles(id: String, home: String) -> String? {
        guard TaskID.isValid(id), ShellQuote.isSafePath(home) else { return nil }
        return ["cmd", "sh", "json", "last", "runs", "out"]
            .map { "rm -f \(ShellQuote.quote("\(home)/\(directory)/\(id).\($0)"))" }
            .joined(separator: "\n")
    }

    // MARK: systemd-таймеры (системные: unit-файлы в /etc/systemd/system, нужен sudo)

    public static func installTimer(meta: ManagedTaskMeta, home: String, login: String, enabled: Bool) -> String? {
        guard TaskID.isValid(meta.id), ShellQuote.isSafePath(home), ShellQuote.isAccountName(login),
              let cal = meta.schedule.onCalendar else { return nil }
        let name = Sanitize.text(meta.name, maxLength: 80)
        let script = "\(home)/\(directory)/\(meta.id).sh"
        let service = """
        [Unit]
        Description=NEXUS: \(name)

        [Service]
        Type=oneshot
        User=\(login)
        ExecStart=/bin/sh \(ShellQuote.quote(script))

        """
        let timer = """
        [Unit]
        Description=NEXUS: \(name) (расписание)

        [Timer]
        OnCalendar=\(cal)
        Persistent=true

        [Install]
        WantedBy=timers.target

        """
        let s64 = Data(service.utf8).base64EncodedString(), t64 = Data(timer.utf8).base64EncodedString()
        let id = meta.id
        return """
        SC="${NEXUS_SYSTEMCTL:-systemctl}"; U="${NEXUS_UNIT_DIR:-/etc/systemd/system}"
        printf %s '\(s64)' | base64 -d > "$U/nexus-\(id).service" || exit 1
        printf %s '\(t64)' | base64 -d > "$U/nexus-\(id).timer" || exit 1
        "$SC" daemon-reload || exit 1
        \(enabled ? "\"$SC\" enable --now \"nexus-\(id).timer\"" : "\"$SC\" disable --now \"nexus-\(id).timer\" 2>/dev/null; true")
        """
    }

    public static func setTimerEnabled(id: String, enabled: Bool) -> String? {
        guard TaskID.isValid(id) else { return nil }
        return "${NEXUS_SYSTEMCTL:-systemctl} \(enabled ? "enable --now" : "disable --now") nexus-\(id).timer"
    }

    public static func removeTimer(id: String) -> String? {
        guard TaskID.isValid(id) else { return nil }
        let t = "nexus-\(id).timer", s = "nexus-\(id).service"
        return """
        SC="${NEXUS_SYSTEMCTL:-systemctl}"; U="${NEXUS_UNIT_DIR:-/etc/systemd/system}"
        "$SC" disable --now "\(t)" 2>/dev/null
        rm -f "$U/\(t)"
        rm -f "$U/\(s)"
        "$SC" daemon-reload
        """
    }
}

public enum SchedulerParser {
    public static func parse(_ output: String) -> SchedulerListing? {
        let s = Sections.parse(output)
        guard s["begin"] != nil, s["end"] != nil else { return nil }
        func line(_ k: String) -> String { (s[k] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        let home = line("home"), login = line("login")
        let systemd = line("systemd") == "yes"
        let table = CronTable(text: s["crontab"] ?? "")
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601

        // История запусков: «##id» и строки «старт|конец|код».
        var runsByID: [String: [TaskRun]] = [:]
        var cur: String?
        for l in (s["runs"] ?? "").split(separator: "\n") {
            if l.hasPrefix("##") { cur = String(l.dropFirst(2)); continue }
            let f = l.split(separator: "|")
            guard let c = cur, f.count == 3, let a = Double(f[0]), let b = Double(f[1]), let rc = Int(f[2]) else { continue }
            runsByID[c, default: []].append(TaskRun(start: Date(timeIntervalSince1970: a), end: Date(timeIntervalSince1970: b), exitCode: rc))
        }
        // Состояние таймеров.
        var timerInfo: [String: [String: String]] = [:]
        cur = nil
        for l in (s["timerinfo"] ?? "").split(separator: "\n") {
            if l.hasPrefix("##") { cur = String(l.dropFirst(2)); continue }
            let p = l.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if let c = cur, p.count == 2 { timerInfo[c, default: [:]][String(p[0])] = String(p[1]) }
        }

        var tasks: [ScheduledTask] = []
        for l in (s["tasks"] ?? "").split(separator: "\n") {
            guard let data = l.data(using: .utf8), let meta = try? dec.decode(ManagedTaskMeta.self, from: data), TaskID.isValid(meta.id) else { continue }
            var enabled = true
            var drift: String?
            var next: Date?
            switch meta.mechanism {
            case .cron:
                if let e = table.isEnabled(id: meta.id) {
                    enabled = e
                    if let expr = table.expression(id: meta.id), expr != meta.schedule.cronExpression {
                        drift = L10n.t("sched.drift.cron", expr)
                    }
                } else { enabled = false; drift = L10n.t("sched.drift.cronMissing") }
                if enabled, let spec = meta.schedule.cronExpression { next = CronNext.next(after: Date(), expression: spec) }
            case .timer:
                if let info = timerInfo[meta.id] {
                    enabled = info["ActiveState"] == "active"
                    if let n = info["NextElapseUSecRealtime"], !n.isEmpty { next = parseSystemdTime(n) }
                } else { enabled = false; drift = L10n.t("sched.drift.timerMissing") }
            }
            tasks.append(ScheduledTask(meta: meta, enabled: enabled, nextRun: next, runs: runsByID[meta.id] ?? [], driftNote: drift))
        }

        var foreign: [ForeignTask] = []
        for e in table.foreignEntries {
            foreign.append(ForeignTask(source: .userCron, schedule: e.schedule, command: e.command, detail: L10n.t("sched.foreign.userCron")))
        }
        for l in (s["systemcron"] ?? "").split(separator: "\n") {
            let tab = l.split(separator: "\t", maxSplits: 1)
            guard tab.count == 2 else { continue }
            let rest = tab[1].trimmingCharacters(in: .whitespaces)
            if rest.range(of: #"^[A-Za-z_][A-Za-z0-9_]*\s*="#, options: .regularExpression) != nil { continue }
            let f = rest.split(separator: " ", maxSplits: 6, omittingEmptySubsequences: true)
            if rest.hasPrefix("@"), f.count >= 3 {
                foreign.append(ForeignTask(source: .systemCron, schedule: String(f[0]), command: f.dropFirst(2).joined(separator: " "), detail: String(tab[0])))
            } else if f.count == 7 {
                foreign.append(ForeignTask(source: .systemCron, schedule: f.prefix(5).joined(separator: " "), command: "\(f[5]) \(f[6])", detail: String(tab[0])))
            }
        }
        for l in (s["timers"] ?? "").split(separator: "\n") {
            var f = l.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
            if let first = f.first, first == "●" || first == "*" { f.removeFirst() }
            guard f.count >= 4, f[0].hasSuffix(".timer") else { continue }
            let name = String(f[0])
            if name.hasPrefix("nexus-") { continue }
            foreign.append(ForeignTask(source: .timer, schedule: name, command: f.count > 4 ? String(f[4]) : "", detail: "\(f[2])/\(f[3])"))
        }
        return SchedulerListing(tasks: tasks.sorted { $0.meta.created < $1.meta.created }, foreign: foreign, systemd: systemd,
                                cronAvailable: line("cronavail") == "yes", crontabChecksum: line("cronsum"), home: home, login: login,
                                crontabText: s["crontab"] ?? "")
    }

    /// «Fri 2026-11-14 03:00:00 UTC» (NextElapseUSecRealtime).
    static func parseSystemdTime(_ s: String) -> Date? {
        let parts = s.split(separator: " ")
        guard parts.count >= 3 else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let tz = parts.count >= 4 ? String(parts[3]) : "UTC"
        f.timeZone = TimeZone(abbreviation: tz) ?? .current
        return f.date(from: "\(parts[1]) \(parts[2])")
    }
}

/// Ближайший запуск по выражению cron (в часовом поясе Mac — приближение: пояс сервера приложению неизвестен).
public enum CronNext {
    public static func next(after date: Date, expression: String, calendar: Calendar = .current, searchDays: Int = 366) -> Date? {
        let e = CronExpression.normalize(expression)
        guard CronExpression.validate(e) == nil else { return nil }
        let f = e.split(separator: " ").map(String.init)
        func set(_ s: String, _ r: ClosedRange<Int>, names: [String: Int]) -> Set<Int> {
            var out = Set<Int>()
            for part in s.split(separator: ",") {
                let st = part.split(separator: "/")
                let step = st.count == 2 ? Int(st[1]) ?? 1 : 1
                let base = String(st[0])
                var lo = r.lowerBound, hi = r.upperBound
                if base != "*" {
                    let ends = base.split(separator: "-").map { Int($0) ?? names[$0.lowercased()] ?? 0 }
                    lo = ends[0]; hi = ends.count == 2 ? ends[1] : (st.count == 2 ? r.upperBound : ends[0])
                }
                var v = lo
                while v <= hi { out.insert(r == 0...6 && v == 7 ? 0 : v); v += step }
            }
            return out
        }
        let mins = set(f[0], 0...59, names: [:]), hours = set(f[1], 0...23, names: [:])
        let doms = set(f[2], 1...31, names: [:]), mons = set(f[3], 1...12, names: CronExpression.months)
        let dows = set(f[4], 0...6, names: CronExpression.days)
        let domStar = f[2] == "*", dowStar = f[4] == "*"
        let cal = calendar
        var t = cal.dateInterval(of: .minute, for: date.addingTimeInterval(60))?.start ?? date.addingTimeInterval(60)
        let end = date.addingTimeInterval(Double(searchDays) * 86400)
        while t <= end {
            let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .weekday], from: t)
            let dow = (c.weekday! + 6) % 7
            let dayOK: Bool = domStar && dowStar ? true : (domStar ? dows.contains(dow) : (dowStar ? doms.contains(c.day!) : (doms.contains(c.day!) || dows.contains(dow))))
            if mons.contains(c.month!), dayOK {
                if hours.contains(c.hour!) {
                    if mins.contains(c.minute!) { return t }
                    t = t.addingTimeInterval(60)
                } else {
                    // Не тот час: прыгаем к началу следующего часа.
                    t = cal.dateInterval(of: .hour, for: t)?.end ?? t.addingTimeInterval(3600)
                }
            } else {
                t = cal.date(bySettingHour: 0, minute: 0, second: 0, of: cal.date(byAdding: .day, value: 1, to: t)!) ?? t.addingTimeInterval(86400)
            }
        }
        return nil
    }
}
