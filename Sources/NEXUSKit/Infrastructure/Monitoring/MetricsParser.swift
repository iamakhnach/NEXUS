import Foundation

/// Очистка текста, полученного с сервера: вывод сервера недоверенный.
public enum Sanitize {
    public static func text(_ s: String, maxLength: Int = 200) -> String {
        var out = ""
        out.reserveCapacity(min(s.count, maxLength))
        for scalar in s.unicodeScalars {
            // Управляющие символы, escape-последовательности и bidi-переопределения.
            if scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format { continue }
            out.unicodeScalars.append(scalar)
            if out.count >= maxLength { break }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Сырые счётчики

public struct CPUCounters: Equatable, Sendable {
    public var user: UInt64 = 0, nice: UInt64 = 0, system: UInt64 = 0, idle: UInt64 = 0
    public var iowait: UInt64 = 0, irq: UInt64 = 0, softirq: UInt64 = 0, steal: UInt64 = 0
    public var total: UInt64 { user &+ nice &+ system &+ idle &+ iowait &+ irq &+ softirq &+ steal }
}

public struct NetCounters: Equatable, Sendable {
    public var rxBytes: UInt64, txBytes: UInt64
    public var rxErrors: UInt64, txErrors: UInt64
    public var rxDropped: UInt64, txDropped: UInt64
}

public struct DiskCounters: Equatable, Sendable {
    public var reads: UInt64, writes: UInt64
    public var sectorsRead: UInt64, sectorsWritten: UInt64
}

/// Разобранный, но ещё не обработанный вывод одного опроса.
public struct RawSample: Sendable {
    public var receivedAt: Date
    public var uptime: Double?
    public var cpuTotal: CPUCounters?
    public var cpuCores: [CPUCounters] = []
    public var memory: MemoryMetrics?
    public var load: (Double, Double, Double)?
    public var net: [String: NetCounters]?
    public var disk: DiskCounters?
    public var filesystems: [FilesystemUsage]?
    public var temperatures: [TemperatureReading]?
    public var cpuFreqMHz: Double?
    public var cpuMaxFreqMHz: Double?
    public var established: Int?
    public var listening: Int?
    public var gpus: [GPUMetrics]?
    public var gpuNote: String?
    public var topCPU: [ProcessEntry]?
    public var topMemory: [ProcessEntry]?
    public var interfaces: [NetworkInterfaceInfo]?
    /// Дошёл ли маркер конца вывода (иначе вывод обрезан).
    public var complete: Bool = false
}

public enum MetricsParser {
    /// Делит вывод на секции по строкам «@@имя».
    public static func sections(_ output: String) -> [String: [String]] {
        var result: [String: [String]] = [:]
        var current: String?
        for rawLine in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if line.hasPrefix("@@") {
                current = String(line.dropFirst(2))
                if result[current!] == nil { result[current!] = [] }
            } else if let c = current {
                result[c, default: []].append(line)
            }
        }
        return result
    }

    private static func u64(_ s: Substring) -> UInt64? { UInt64(s) }
    private static func fields(_ line: String) -> [Substring] {
        line.split(whereSeparator: { $0 == " " || $0 == "\t" })
    }

    // MARK: Статические сведения

    public static func parseStatic(_ output: String) -> SystemInfo {
        let s = sections(output)
        func first(_ key: String) -> String? {
            s[key]?.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }.map { Sanitize.text($0) }
        }
        var release: [String: String] = [:]
        for line in s["osrelease"] ?? [] {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = String(line[..<eq])
            var v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if v.count >= 2, (v.hasPrefix("\"") && v.hasSuffix("\"")) || (v.hasPrefix("'") && v.hasSuffix("'")) {
                v = String(v.dropFirst().dropLast())
            }
            release[k] = Sanitize.text(v)
        }

        // Процессор: сначала lscpu, затем /proc/cpuinfo.
        var model: String?
        var sockets: Int?, coresPerSocket: Int?, cpuCount: Int?
        for line in s["lscpu"] ?? [] {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces)
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch k {
            case "Model name": model = Sanitize.text(v)
            case "Socket(s)": sockets = Int(v)
            case "Core(s) per socket": coresPerSocket = Int(v)
            case "CPU(s)": cpuCount = Int(v)
            default: break
            }
        }
        var processors = 0
        var physical = Set<String>()
        var cpuinfoCores: Int?
        var physId = "0"
        for line in s["cpuinfo"] ?? [] {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces)
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch k {
            case "processor": processors += 1
            case "model name", "Model", "Hardware": if model == nil { model = Sanitize.text(v) }
            case "physical id": physId = v; physical.insert(v)
            case "cpu cores": if let n = Int(v) { cpuinfoCores = n }
            default: break
            }
        }
        _ = physId
        let logical = cpuCount ?? (processors > 0 ? processors : nil)
        var cores: Int?
        if let sk = sockets, let c = coresPerSocket { cores = sk * c }
        else if let c = cpuinfoCores { cores = c * max(physical.count, 1) }

        // Адреса и интерфейсы.
        var addrByIface: [String: [String]] = [:]
        var addresses: [String] = []
        for line in s["ips"] ?? [] {
            let f = fields(line).map(String.init)
            if f.count >= 4, f[2] == "inet" || f[2] == "inet6" {
                let iface = f[1].trimmingCharacters(in: CharacterSet(charactersIn: ":"))
                let addr = f[3].split(separator: "/").first.map(String.init) ?? f[3]
                let scope = f.firstIndex(of: "scope").flatMap { $0 + 1 < f.count ? f[$0 + 1] : nil }
                if iface == "lo" || scope == "host" || scope == "link" { continue }
                addrByIface[iface, default: []].append(Sanitize.text(addr, maxLength: 64))
                addresses.append(Sanitize.text(addr, maxLength: 64))
            } else if f.count >= 1, f.allSatisfy({ $0.contains(".") || $0.contains(":") }) {
                addresses += f.map { Sanitize.text($0, maxLength: 64) }   // вывод `hostname -I`
            }
        }
        // IPv4 показываем раньше IPv6.
        addresses = addresses.filter { !$0.contains(":") } + addresses.filter { $0.contains(":") }

        return SystemInfo(
            os: first("os") ?? "?",
            kernel: first("kernel"),
            architecture: first("arch"),
            hostname: first("hostname"),
            distribution: release["PRETTY_NAME"] ?? release["NAME"],
            cpuModel: model,
            logicalCPUs: logical,
            physicalCores: cores,
            addresses: addresses,
            hasSystemd: first("systemd") == "yes",
            isRoot: first("uid").flatMap { Int($0) }.map { $0 == 0 },
            tools: (s["tools"] ?? []).map { Sanitize.text($0, maxLength: 32) }.filter { !$0.isEmpty },
            interfaces: parseInterfaces(s["ifaces"], addresses: addrByIface) ?? [])
    }

    static func parseInterfaces(_ lines: [String]?, addresses: [String: [String]] = [:]) -> [NetworkInterfaceInfo]? {
        guard let lines else { return nil }
        return lines.compactMap { line in
            let p = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard p.count >= 5, !p[0].isEmpty else { return nil }
            let speed = Int(p[3].trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? $0 : nil }
            return NetworkInterfaceInfo(
                name: Sanitize.text(p[0], maxLength: 32),
                state: p[1].isEmpty ? nil : Sanitize.text(p[1], maxLength: 16),
                mac: p[2].isEmpty ? nil : Sanitize.text(p[2], maxLength: 32),
                speedMbps: speed,
                mtu: Int(p[4].trimmingCharacters(in: .whitespaces)),
                addresses: addresses[p[0]] ?? [])
        }
    }

    // MARK: Динамические данные

    public static func parseSample(_ output: String, at date: Date = Date()) -> RawSample {
        let s = sections(output)
        var r = RawSample(receivedAt: date)
        r.complete = s["end"] != nil

        if let l = s["uptime"]?.first { r.uptime = fields(l).first.flatMap { Double($0) } }

        // /proc/stat
        for line in s["stat"] ?? [] {
            let f = fields(line)
            guard let name = f.first, name.hasPrefix("cpu"), f.count >= 5 else { continue }
            let v = f.dropFirst().map { UInt64($0) ?? 0 }
            func at(_ i: Int) -> UInt64 { i < v.count ? v[i] : 0 }
            let c = CPUCounters(user: at(0), nice: at(1), system: at(2), idle: at(3),
                                iowait: at(4), irq: at(5), softirq: at(6), steal: at(7))
            if name == "cpu" { r.cpuTotal = c } else if Int(name.dropFirst(3)) != nil { r.cpuCores.append(c) }
        }

        // /proc/meminfo (значения в кБ)
        if let lines = s["meminfo"], !lines.isEmpty {
            var m: [String: UInt64] = [:]
            for line in lines {
                let f = fields(line)
                guard f.count >= 2, let v = u64(f[1]) else { continue }
                m[String(f[0].dropLast())] = v &* 1024
            }
            if let total = m["MemTotal"] {
                let free = m["MemFree"] ?? 0
                let buffers = m["Buffers"] ?? 0
                let cached = (m["Cached"] ?? 0) &+ (m["SReclaimable"] ?? 0)
                // Старые ядра без MemAvailable: оцениваем.
                let available = m["MemAvailable"] ?? min(total, free &+ buffers &+ cached)
                r.memory = MemoryMetrics(total: total, free: free, available: available, buffers: buffers,
                                         cached: cached, swapTotal: m["SwapTotal"] ?? 0, swapFree: m["SwapFree"] ?? 0)
            }
        }

        if let l = s["loadavg"]?.first {
            let f = fields(l)
            if f.count >= 3, let a = Double(f[0]), let b = Double(f[1]), let c = Double(f[2]) { r.load = (a, b, c) }
        }

        // /proc/net/dev
        if let lines = s["netdev"], lines.count > 2 {
            var net: [String: NetCounters] = [:]
            for line in lines.dropFirst(2) {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let name = line[..<colon].trimmingCharacters(in: .whitespaces)
                let f = fields(String(line[line.index(after: colon)...]))
                guard !name.isEmpty, f.count >= 12 else { continue }
                let v = f.map { UInt64($0) ?? 0 }
                net[Sanitize.text(name, maxLength: 32)] = NetCounters(
                    rxBytes: v[0], txBytes: v[8], rxErrors: v[2], txErrors: v[10], rxDropped: v[3], txDropped: v[11])
            }
            r.net = net
        }

        // /proc/diskstats — только целые устройства.
        if let lines = s["diskstats"], !lines.isEmpty {
            var d = DiskCounters(reads: 0, writes: 0, sectorsRead: 0, sectorsWritten: 0)
            var any = false
            for line in lines {
                let f = fields(line)
                guard f.count >= 10, isWholeDisk(String(f[2])) else { continue }
                // f[3]=reads f[5]=sectors read f[7]=writes f[9]=sectors written
                guard let rd = u64(f[3]), let sr = u64(f[5]), let wr = u64(f[7]), let sw = u64(f[9]) else { continue }
                d.reads &+= rd; d.sectorsRead &+= sr; d.writes &+= wr; d.sectorsWritten &+= sw
                any = true
            }
            if any { r.disk = d }
        }

        // Файловые системы
        if let df = s["df"], df.count > 1 {
            let types = mountTypes(s["mounts"] ?? [])
            r.filesystems = parseDF(df, types: types)
        }

        // Температуры
        var temps: [TemperatureReading] = []
        var sawThermalSource = false
        if let lines = s["thermal"] {
            for line in lines {
                let p = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                guard p.count >= 2 else { continue }
                sawThermalSource = true
                guard let milli = Double(p[1].trimmingCharacters(in: .whitespaces)) else { continue }
                let label = Sanitize.text(p[0], maxLength: 40)
                if let t = temperature(fromMilli: milli) {
                    temps.append(TemperatureReading(label: label.isEmpty ? "thermal" : label, celsius: t,
                                                    group: classify(chip: label, label: "")))
                }
            }
        }
        if let lines = s["hwmon"] {
            for line in lines {
                let p = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                guard p.count >= 3 else { continue }
                sawThermalSource = true
                guard let milli = Double(p[2].trimmingCharacters(in: .whitespaces)),
                      let t = temperature(fromMilli: milli) else { continue }
                let chip = Sanitize.text(p[0], maxLength: 32), label = Sanitize.text(p[1], maxLength: 32)
                temps.append(TemperatureReading(label: label.isEmpty ? chip : "\(chip) \(label)", celsius: t,
                                                group: classify(chip: chip, label: label)))
            }
        }
        r.temperatures = sawThermalSource ? temps : nil

        // Частоты (кГц)
        if let lines = s["cpufreq"] {
            let vals = lines.compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }.filter { $0 > 0 }
            if !vals.isEmpty { r.cpuFreqMHz = vals.reduce(0, +) / Double(vals.count) / 1000 }
        }
        if let l = s["cpufreqmax"]?.first, let v = Double(l.trimmingCharacters(in: .whitespaces)), v > 0 {
            r.cpuMaxFreqMHz = v / 1000
        }

        if let l = s["conns"]?.first {
            let f = fields(l)
            if f.count >= 2 { r.established = Int(f[0]); r.listening = Int(f[1]) }
        }

        // GPU
        var gpus: [GPUMetrics] = []
        var gpuSeen = false
        if let lines = s["nvidia"] {
            gpuSeen = true
            gpus += parseNvidia(lines)
            applyUtilizationFallback(&gpus, lines: s["nvidia_q"] ?? [])
            let rc = s.keys.first { $0.hasPrefix("nvidia_rc") }.flatMap { Int($0.dropFirst("nvidia_rc".count).trimmingCharacters(in: .whitespaces)) }
            if let rc, rc != 0 { r.gpuNote = L10n.t("dashboard.gpu.nvidiaFailed") }
        }
        if let lines = s["amdgpu"] {
            let amd = parseAMD(lines, startIndex: gpus.count)
            if !amd.isEmpty { gpuSeen = true; gpus += amd }
        }
        // nil — не удалось узнать; [] — опрос завершён и видеокарт нет.
        if r.gpuNote != nil && gpus.isEmpty { r.gpus = nil }
        else { r.gpus = (r.complete || !gpus.isEmpty) ? gpus : nil }
        _ = gpuSeen

        if let lines = s["ps_cpu"] { r.topCPU = parsePS(lines) }
        if let lines = s["ps_mem"] { r.topMemory = parsePS(lines) }
        if let lines = s["ifaces"] { r.interfaces = parseInterfaces(lines) }
        return r
    }

    // MARK: Вспомогательные разборы

    static func isWholeDisk(_ name: String) -> Bool {
        let patterns = [#"^sd[a-z]+$"#, #"^vd[a-z]+$"#, #"^xvd[a-z]+$"#, #"^hd[a-z]+$"#,
                        #"^nvme\d+n\d+$"#, #"^mmcblk\d+$"#]
        return patterns.contains { name.range(of: $0, options: .regularExpression) != nil }
    }

    static func mountTypes(_ lines: [String]) -> [String: String] {
        var map: [String: String] = [:]
        for line in lines {
            let f = fields(line)
            guard f.count >= 3 else { continue }
            let mount = unescapeMount(String(f[1]))
            map[mount] = String(f[2])
        }
        return map
    }

    static func unescapeMount(_ s: String) -> String {
        s.replacingOccurrences(of: "\\040", with: " ").replacingOccurrences(of: "\\011", with: "\t")
            .replacingOccurrences(of: "\\134", with: "\\")
    }

    static let pseudoTypes: Set<String> = [
        "tmpfs", "devtmpfs", "squashfs", "proc", "sysfs", "cgroup", "cgroup2", "devpts", "securityfs",
        "debugfs", "tracefs", "configfs", "fusectl", "pstore", "bpf", "autofs", "mqueue", "hugetlbfs",
        "efivarfs", "ramfs", "binfmt_misc", "nsfs", "overlay", "iso9660", "fuse.lxcfs", "fuse.gvfsd-fuse"
    ]

    static func parseDF(_ lines: [String], types: [String: String]) -> [FilesystemUsage] {
        guard let re = try? NSRegularExpression(pattern: #"^(\S+)\s+(\d+)\s+(\d+)\s+(\d+)\s+\d+%\s+(.+)$"#) else { return [] }
        var result: [FilesystemUsage] = []
        var seenDevices = Set<String>()
        for line in lines.dropFirst() {
            let range = NSRange(line.startIndex..., in: line)
            guard let m = re.firstMatch(in: line, range: range), m.numberOfRanges == 6 else { continue }
            func g(_ i: Int) -> String { Range(m.range(at: i), in: line).map { String(line[$0]) } ?? "" }
            let device = g(1), mount = g(5)
            guard let total = UInt64(g(2)), let used = UInt64(g(3)), let avail = UInt64(g(4)) else { continue }
            let type = types[mount]
            let isReal = device.hasPrefix("/") || ["zfs", "btrfs", "nfs", "nfs4", "cifs", "ceph", "glusterfs"].contains(type ?? "")
                || (mount == "/" && type == "overlay")
            if let t = type, pseudoTypes.contains(t), !(mount == "/" && t == "overlay") { continue }
            guard isReal, total > 0, !seenDevices.contains(device + mount) else { continue }
            seenDevices.insert(device + mount)
            result.append(FilesystemUsage(
                device: Sanitize.text(device, maxLength: 80), mountPoint: Sanitize.text(mount, maxLength: 120),
                type: type.map { Sanitize.text($0, maxLength: 24) },
                totalBytes: total &* 1024, usedBytes: used &* 1024, availableBytes: avail &* 1024))
        }
        // Одно устройство, смонтированное в нескольких местах (bind), показываем один раз.
        var byDevice: [String: FilesystemUsage] = [:]
        var ordered: [FilesystemUsage] = []
        for fs in result where fs.device.hasPrefix("/") {
            if let existing = byDevice[fs.device] {
                if fs.mountPoint.count < existing.mountPoint.count {
                    byDevice[fs.device] = fs
                    if let i = ordered.firstIndex(where: { $0.device == fs.device }) { ordered[i] = fs }
                }
            } else { byDevice[fs.device] = fs; ordered.append(fs) }
        }
        return ordered + result.filter { !$0.device.hasPrefix("/") }
    }

    static func temperature(fromMilli v: Double) -> Double? {
        let c = v / 1000
        return (-40...150).contains(c) ? c : nil
    }

    static func classify(chip: String, label: String) -> TemperatureReading.Group {
        let c = chip.lowercased(), l = label.lowercased()
        let gpuChips = ["nouveau", "amdgpu", "radeon", "nvidia"]
        if gpuChips.contains(where: { c.contains($0) }) { return .gpu }
        let cpuChips = ["coretemp", "k10temp", "zenpower", "x86_pkg_temp", "cpu-thermal", "cpu_thermal",
                        "soc_thermal", "soc-thermal", "cpu"]
        if cpuChips.contains(where: { c.contains($0) }) { return .cpu }
        if ["package", "tctl", "tdie", "cpu"].contains(where: { l.contains($0) }) { return .cpu }
        return .other
    }

    static func parseNvidia(_ lines: [String]) -> [GPUMetrics] {
        func num(_ s: String) -> Double? {
            let t = s.trimmingCharacters(in: .whitespaces)
            return t.hasPrefix("[") ? nil : Double(t)
        }
        return lines.compactMap { line in
            let p = line.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard p.count >= 10, let idx = Int(p[0]) else { return nil }
            return GPUMetrics(
                index: idx, vendor: "NVIDIA", name: Sanitize.text(p[1], maxLength: 80),
                utilization: num(p[2]),
                vramUsed: num(p[3]).flatMap { ($0 * 1_048_576).safeUInt64 },
                vramTotal: num(p[4]).flatMap { ($0 * 1_048_576).safeUInt64 },
                temperature: num(p[5]), powerWatts: num(p[6]), powerLimitWatts: num(p[7]),
                clockMHz: num(p[8]), memoryClockMHz: num(p[9]))
        }
    }

    /// Загрузка из `nvidia-smi -q -d UTILIZATION` («Gpu : 17 %») для видеокарт, у которых табличный запрос дал [N/A].
    static func applyUtilizationFallback(_ gpus: inout [GPUMetrics], lines: [String]) {
        for line in lines {
            let p = line.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            guard p.count == 2, let idx = Int(p[0].trimmingCharacters(in: .whitespaces)),
                  let i = gpus.firstIndex(where: { $0.index == idx && $0.vendor == "NVIDIA" && $0.utilization == nil }) else { continue }
            let digits = p[1].split(separator: ":", maxSplits: 1).last.map { String($0).filter { $0.isNumber || $0 == "." } } ?? ""
            if let v = Double(digits), (0...100).contains(v) { gpus[i].utilization = v }
        }
    }

    static func parseAMD(_ lines: [String], startIndex: Int) -> [GPUMetrics] {
        var result: [GPUMetrics] = []
        for line in lines {
            let p = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard p.count >= 6, !p[0].isEmpty else { continue }
            result.append(GPUMetrics(
                index: startIndex + result.count, vendor: "AMD", name: "AMD GPU (\(Sanitize.text(p[0], maxLength: 16)))",
                utilization: Double(p[1].trimmingCharacters(in: .whitespaces)),
                vramUsed: UInt64(p[2].trimmingCharacters(in: .whitespaces)),
                vramTotal: UInt64(p[3].trimmingCharacters(in: .whitespaces)),
                temperature: Double(p[4].trimmingCharacters(in: .whitespaces)).flatMap { temperature(fromMilli: $0) },
                powerWatts: Double(p[5].trimmingCharacters(in: .whitespaces)).map { $0 / 1_000_000 },
                powerLimitWatts: nil, clockMHz: nil, memoryClockMHz: nil))
        }
        return result
    }

    /// pid user pcpu pmem rss etimes stat comm
    static func parsePS(_ lines: [String]) -> [ProcessEntry]? {
        var result: [ProcessEntry] = []
        for line in lines {
            let f = fields(line)
            guard f.count >= 8, let pid = Int(f[0]), let cpu = Double(f[2]), let mem = Double(f[3]),
                  let rss = UInt64(f[4]) else { continue }
            result.append(ProcessEntry(
                pid: pid, user: Sanitize.text(String(f[1]), maxLength: 32), cpu: cpu, memory: mem,
                rssBytes: rss &* 1024, elapsedSeconds: Int(f[5]),
                state: Sanitize.text(String(f[6]), maxLength: 8),
                command: Sanitize.text(f[7...].joined(separator: " "), maxLength: 80)))
        }
        // Пустой результат = ps не поддерживается (на живой системе процессы всегда есть).
        return result.isEmpty ? nil : result
    }
}
