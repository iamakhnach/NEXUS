import Foundation

public enum ReportDetail: String, Codable, Sendable { case brief, full }

/// Диагностический отчёт о сервере. Собирается только из данных мониторинга и
/// публичных полей профиля: пароли, пути к ключам, заметки и параметры ssh
/// в отчёт не попадают. Для процессов берётся только имя (comm), без аргументов,
/// где могут быть секреты.
public struct ServerReport: Codable, Equatable, Sendable {
    public struct ServerSection: Codable, Equatable, Sendable {
        public var name: String
        public var address: String
        public var port: Int
        public var sshUser: String
    }

    public var generatedAt: Date
    public var generator: String
    public var detail: ReportDetail
    public var server: ServerSection
    public var system: SystemInfo
    public var metrics: MetricSnapshot
    public var unavailable: [String]
}

public enum ReportBuilder {
    public static func make(profile: ServerProfile, info: SystemInfo, snapshot: MetricSnapshot,
                            detail: ReportDetail, now: Date = Date()) -> ServerReport {
        var system = info
        var metrics = snapshot
        if detail == .brief {
            metrics.topCPU = metrics.topCPU.map { Array($0.prefix(3)) }
            metrics.topMemory = nil
            metrics.interfaces = nil
            metrics.cpu?.perCore = []
            system.interfaces = []
        }
        return ServerReport(
            generatedAt: now, generator: "NEXUS", detail: detail,
            server: .init(name: profile.name, address: profile.host, port: profile.port, sshUser: profile.username),
            system: system, metrics: metrics, unavailable: unavailableMetrics(snapshot))
    }

    /// Какие показатели получить не удалось (ТЗ: «указать недоступные показатели»).
    static func unavailableMetrics(_ s: MetricSnapshot) -> [String] {
        var out: [String] = []
        if s.cpu == nil { out.append("CPU") }
        else if s.cpu?.usage == nil { out.append("Загрузка CPU (нужно два замера)") }
        if s.memory == nil { out.append("Память") }
        if s.network == nil { out.append("Сеть") }
        if s.disk == nil { out.append("Диски") }
        else if s.disk?.readRate == nil { out.append("Скорость дисков (нужно два замера)") }
        if s.gpus == nil { out.append("GPU" + (s.gpuNote.map { " (\($0))" } ?? "")) }
        if s.temperatures == nil { out.append("Температуры (датчики недоступны)") }
        else if s.cpuTemperature == nil { out.append("Температура CPU") }
        if s.topCPU == nil { out.append("Список процессов") }
        if s.cpu?.frequencyMHz == nil { out.append("Частота CPU") }
        return out
    }

    public static func json(_ r: ServerReport) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return try e.encode(r)
    }

    // MARK: Текст

    public static func text(_ r: ServerReport) -> String {
        var l: [String] = []
        let s = r.metrics, sys = r.system
        func section(_ t: String) { l.append(""); l.append("== \(t) ==") }
        func row(_ k: String, _ v: String) { l.append("\(k): \(v)") }

        l.append("ДИАГНОСТИЧЕСКИЙ ОТЧЁТ NEXUS (\(r.detail == .full ? "полный" : "краткий"))")
        row("Время", Fmt.dateTime(r.generatedAt))
        row("Сервер", "\(r.server.name) (\(r.server.sshUser)@\(r.server.address):\(r.server.port))")

        section("Система")
        row("Хост", sys.hostname ?? Fmt.dash)
        row("ОС", sys.distribution ?? sys.os)
        row("Ядро", sys.kernel ?? Fmt.dash)
        row("Архитектура", sys.architecture ?? Fmt.dash)
        row("Адреса", sys.addresses.isEmpty ? Fmt.dash : sys.addresses.joined(separator: ", "))
        row("Время работы", Fmt.duration(s.uptime))
        row("systemd", sys.hasSystemd ? "да" : "нет")

        section("CPU")
        row("Модель", sys.cpuModel ?? Fmt.dash)
        row("Ядра / потоки", "\(sys.physicalCores.map(String.init) ?? Fmt.dash) / \(sys.logicalCPUs.map(String.init) ?? Fmt.dash)")
        if let c = s.cpu {
            row("Загрузка", Fmt.percent(c.usage))
            if r.detail == .full {
                row("User / System / IOwait / Steal",
                    [c.user, c.system, c.iowait, c.steal].map { Fmt.percent($0) }.joined(separator: " / "))
                if !c.perCore.isEmpty {
                    row("По ядрам", c.perCore.enumerated().map { "\($0.offset): \(Fmt.percent($0.element))" }.joined(separator: ", "))
                }
            }
            row("Load Average (1/5/15)", [c.load1, c.load5, c.load15].map { Fmt.decimal($0) }.joined(separator: " / "))
            row("Частота", Fmt.frequency(mhz: c.frequencyMHz))
        } else { row("Данные", "недоступны") }
        row("Температура", Fmt.temperature(s.cpuTemperature))

        section("Память")
        if let m = s.memory {
            row("Всего", Fmt.bytes(m.total))
            row("Используется", "\(Fmt.bytes(m.used)) (\(Fmt.percent(m.usedFraction * 100)))")
            row("Доступно", Fmt.bytes(m.available))
            if r.detail == .full {
                row("Свободно", Fmt.bytes(m.free))
                row("Кэш", Fmt.bytes(m.cached))
                row("Буферы", Fmt.bytes(m.buffers))
            }
            row("Swap", m.swapTotal == 0 ? "нет" : "\(Fmt.bytes(m.swapUsed)) из \(Fmt.bytes(m.swapTotal))")
        } else { row("Данные", "недоступны") }

        section("GPU")
        if let gpus = s.gpus {
            if gpus.isEmpty { l.append("Видеокарты не обнаружены") }
            for g in gpus {
                l.append("#\(g.index) \(g.name)")
                row("  Загрузка", Fmt.percent(g.loadPercent) + (g.loadFromVRAM ? " (по занятой VRAM)" : ""))
                row("  VRAM", g.vramTotal == nil ? Fmt.dash : "\(Fmt.bytes(g.vramUsed)) из \(Fmt.bytes(g.vramTotal))")
                row("  Температура", Fmt.temperature(g.temperature))
                row("  Питание", g.powerLimitWatts == nil ? Fmt.power(g.powerWatts) : "\(Fmt.power(g.powerWatts)) / \(Fmt.power(g.powerLimitWatts))")
                if r.detail == .full {
                    row("  Частоты (ядро / память)", "\(Fmt.frequency(mhz: g.clockMHz)) / \(Fmt.frequency(mhz: g.memoryClockMHz))")
                }
            }
        } else { l.append("Данные недоступны" + (s.gpuNote.map { ": \($0)" } ?? "")) }

        section("Диски")
        if let d = s.disk {
            for fs in d.filesystems {
                l.append("\(fs.mountPoint)  [\(fs.device)\(fs.type.map { ", \($0)" } ?? "")]  \(Fmt.bytes(fs.usedBytes)) из \(Fmt.bytes(fs.totalBytes)) (\(Fmt.percent(fs.usedFraction * 100))), свободно \(Fmt.bytes(fs.availableBytes))")
            }
            if d.filesystems.isEmpty { l.append("Файловые системы не определены") }
            row("Чтение", Fmt.rate(d.readRate))
            row("Запись", Fmt.rate(d.writeRate))
            if r.detail == .full { row("IOPS", Fmt.decimal(d.iops, decimals: 0)) }
        } else { l.append("Данные недоступны") }

        section("Сеть")
        if let n = s.network {
            row("Входящая скорость", Fmt.rate(n.rxRate))
            row("Исходящая скорость", Fmt.rate(n.txRate))
            row("Получено / передано", "\(Fmt.bytes(n.rxTotal)) / \(Fmt.bytes(n.txTotal))")
            row("Активные соединения", n.establishedConnections.map(String.init) ?? Fmt.dash)
            if r.detail == .full {
                row("Слушающие сокеты", n.listeningSockets.map(String.init) ?? Fmt.dash)
                for i in n.interfaces {
                    let info = (s.interfaces ?? sys.interfaces).first { $0.name == i.name }
                    var line = "\(i.name): ↓ \(Fmt.rate(i.rxRate)) ↑ \(Fmt.rate(i.txRate)), всего \(Fmt.bytes(i.rxBytes)) / \(Fmt.bytes(i.txBytes)), ошибки \(i.rxErrors)/\(i.txErrors), потери \(i.rxDropped)/\(i.txDropped)"
                    if let info {
                        line += ", \(info.state ?? Fmt.dash)"
                        if let sp = info.speedMbps { line += ", \(sp) Мбит/с" }
                        if let mac = info.mac { line += ", \(mac)" }
                        if !info.addresses.isEmpty { line += ", \(info.addresses.joined(separator: " "))" }
                    }
                    l.append(line)
                }
            }
        } else { l.append("Данные недоступны") }

        section("Температуры")
        if let t = s.temperatures {
            let list = r.detail == .full ? t : t.filter { $0.group != .other }
            if list.isEmpty { l.append("Датчики не найдены") }
            for x in list { row(x.label, Fmt.temperature(x.celsius)) }
        } else { l.append("Датчики недоступны") }

        section(r.detail == .full ? "Процессы (по CPU)" : "Нагруженные процессы")
        processes(s.topCPU, &l)
        if r.detail == .full {
            section("Процессы (по памяти)")
            processes(s.topMemory, &l)
        }

        section("Недоступные показатели")
        if r.unavailable.isEmpty { l.append("Все показатели получены") }
        else { r.unavailable.forEach { l.append("- \($0)") } }

        if r.detail == .full {
            l.append("")
            l.append("Примечание: CPU процессов — среднее за время жизни (как в ps), не мгновенное значение.")
        }
        return l.joined(separator: "\n") + "\n"
    }

    private static func processes(_ list: [ProcessEntry]?, _ l: inout [String]) {
        guard let list else { l.append("Данные недоступны"); return }
        if list.isEmpty { l.append("Нет данных"); return }
        for p in list {
            l.append(String(format: "%7d  %-12@  CPU %@  RAM %@ (%@)  %@",
                            p.pid, Sanitize.text(p.user, maxLength: 12) as NSString,
                            Fmt.percent(p.cpu), Fmt.percent(p.memory), Fmt.bytes(p.rssBytes), p.command))
        }
    }
}
