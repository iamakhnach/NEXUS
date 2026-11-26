import Foundation

public struct ProcessRow: Identifiable, Equatable, Sendable {
    public var pid: Int
    public var ppid: Int
    public var name: String
    public var uid: Int
    public var user: String
    /// Процент одного ядра (как в top): у многопоточного процесса может быть больше 100.
    public var cpu: Double
    public var rssBytes: UInt64
    public var threads: Int
    public var elapsed: TimeInterval?
    public var state: Character
    public var id: Int { pid }

    public var stateText: String {
        switch state {
        case "R": return L10n.t("proc.state.R")
        case "S": return L10n.t("proc.state.S")
        case "D": return L10n.t("proc.state.D")
        case "Z": return L10n.t("proc.state.Z")
        case "T", "t": return L10n.t("proc.state.T")
        case "I": return L10n.t("proc.state.I")
        case "X": return L10n.t("proc.state.X")
        default: return String(state)
        }
    }
}

public struct ProcessSnapshot: Equatable, Sendable {
    public var rows: [ProcessRow]
    public var memTotalBytes: UInt64
    public var cpuCount: Int
    /// Процессы текущего SSH-сеанса приложения (цепочка родителей скрипта): их завершение разорвёт подключение.
    public var sessionPIDs: Set<Int>
    public var uptime: TimeInterval?

    public func memoryPercent(_ r: ProcessRow) -> Double {
        memTotalBytes == 0 ? 0 : Double(r.rssBytes) / Double(memTotalBytes) * 100
    }
}

public struct ProcessDetails: Equatable, Sendable {
    public var pid: Int
    public var commandLine: String
    public var executable: String?
    public var workingDirectory: String?
    public var status: [String: String]
    public var openFiles: Int?
    /// Системная служба systemd, которой принадлежит процесс.
    public var service: String?
    /// Служба пользовательского экземпляра systemd (управлять ею из раздела «Службы» нельзя).
    public var userService: String?
    public var cgroup: String?
}

public enum ProcessScript {
    /// Два снимка с паузой: загрузку процессора считает приложение по разности, так что список всегда «живой».
    public static func snapshot(gapSeconds: Double = 1) -> String {
        let gap = String(format: "%.1f", max(0, gapSeconds))
        return #"""
        LC_ALL=C; export LC_ALL
        P="${NEXUS_PROC:-/proc}"; E="${NEXUS_ETC:-/etc}"
        echo "@@begin"
        echo "@@self"
        pid=$$; n=0
        while [ "$pid" -gt 1 ] 2>/dev/null && [ $n -lt 25 ]; do
          echo "$pid"
          pid=$(sed 's/^.*) //' "$P/$pid/stat" 2>/dev/null </dev/null | cut -d' ' -f2)
          n=$((n+1))
        done
        echo "@@ncpu"; grep -c '^processor' "$P/cpuinfo" 2>/dev/null </dev/null
        echo "@@hz"; getconf CLK_TCK 2>/dev/null </dev/null
        echo "@@pagesize"; getconf PAGESIZE 2>/dev/null </dev/null
        echo "@@memtotal"; grep '^MemTotal:' "$P/meminfo" 2>/dev/null </dev/null
        echo "@@uptime"; cat "$P/uptime" 2>/dev/null </dev/null
        echo "@@cpu1"; grep '^cpu ' "$P/stat" 2>/dev/null </dev/null
        echo "@@stat1"; cat "$P"/[0-9]*/stat 2>/dev/null </dev/null
        sleep GAP
        echo "@@cpu2"; grep '^cpu ' "$P/stat" 2>/dev/null </dev/null
        echo "@@stat2"; cat "$P"/[0-9]*/stat 2>/dev/null </dev/null
        echo "@@uids"; grep -H '^Uid:' "$P"/[0-9]*/status 2>/dev/null </dev/null
        echo "@@passwd"; cut -d: -f1,3 "$E/passwd" 2>/dev/null </dev/null
        echo "@@end"

        """#.replacingOccurrences(of: "GAP", with: gap)
    }

    public static func details(pid: Int) -> String {
        #"""
        LC_ALL=C; export LC_ALL
        P="${NEXUS_PROC:-/proc}"; D="$P/PID"
        echo "@@begin"
        echo "@@cmdline"; tr '\0' ' ' < "$D/cmdline" 2>/dev/null
        echo
        echo "@@exe"; readlink "$D/exe" 2>/dev/null </dev/null
        echo "@@cwd"; readlink "$D/cwd" 2>/dev/null </dev/null
        echo "@@status"; grep -E '^(Name|State|Tgid|Ppid|Uid|Gid|Threads|VmSize|VmRSS|VmSwap|voluntary_ctxt_switches|nonvoluntary_ctxt_switches):' "$D/status" 2>/dev/null </dev/null
        echo "@@cgroup"; cat "$D/cgroup" 2>/dev/null </dev/null
        echo "@@fds"; ls "$D/fd" 2>/dev/null </dev/null | wc -l
        echo "@@end"

        """#.replacingOccurrences(of: "PID", with: String(pid))
    }

    /// Завершение: только число и сигнал из списка.
    public static func kill(pid: Int, force: Bool) -> String {
        "kill -s \(force ? "KILL" : "TERM") -- \(pid)"
    }
}

public enum ProcessParser {
    struct Raw { var pid: Int; var name: String; var state: Character; var ppid: Int; var ticks: UInt64; var threads: Int; var start: UInt64; var rssPages: UInt64 }

    static func parseStatLine(_ line: Substring) -> Raw? {
        guard let open = line.firstIndex(of: "("), let close = line.lastIndex(of: ")"), open < close,
              let pid = Int(line[line.startIndex..<open].trimmingCharacters(in: .whitespaces)) else { return nil }
        let name = String(line[line.index(after: open)..<close])
        let rest = line[line.index(after: close)...].split(separator: " ", omittingEmptySubsequences: true)
        guard rest.count >= 22, let st = rest[0].first,
              let ppid = Int(rest[1]), let ut = UInt64(rest[11]), let stm = UInt64(rest[12]),
              let th = Int(rest[17]), let start = UInt64(rest[19]), let rss = Int64(rest[21]) else { return nil }
        return Raw(pid: pid, name: name, state: st, ppid: ppid, ticks: ut &+ stm, threads: th, start: start, rssPages: UInt64(max(0, rss)))
    }

    static func stats(_ text: String?) -> [Int: Raw] {
        var m: [Int: Raw] = [:]
        for l in (text ?? "").split(separator: "\n") { if let r = parseStatLine(l) { m[r.pid] = r } }
        return m
    }

    static func totalJiffies(_ text: String?) -> UInt64? {
        guard let line = text?.split(separator: "\n").first(where: { $0.hasPrefix("cpu") }) else { return nil }
        let parts = line.split(separator: " ", omittingEmptySubsequences: true).dropFirst().compactMap { UInt64($0) }
        guard !parts.isEmpty else { return nil }
        return parts.prefix(8).reduce(0, &+)
    }

    public static func parse(_ output: String) -> ProcessSnapshot? {
        let s = Sections.parse(output)
        guard s["begin"] != nil, s["end"] != nil else { return nil }
        let a = stats(s["stat1"]), b = stats(s["stat2"])
        guard !b.isEmpty else { return nil }
        let ncpu = max(1, Int((s["ncpu"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1)
        let hz = Double(Int((s["hz"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 100)
        let page = UInt64(Int((s["pagesize"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 4096)
        let up = Double((s["uptime"] ?? "").split(separator: " ").first.map(String.init) ?? "")
        var memTotal: UInt64 = 0
        if let l = s["memtotal"]?.split(separator: " ").compactMap({ UInt64($0) }).first { memTotal = l &* 1024 }
        let dTotal: Double = {
            guard let c1 = totalJiffies(s["cpu1"]), let c2 = totalJiffies(s["cpu2"]), c2 > c1 else { return 0 }
            return Double(c2 - c1)
        }()

        var names: [Int: String] = [:]
        for l in (s["passwd"] ?? "").split(separator: "\n") {
            let p = l.split(separator: ":")
            if p.count == 2, let u = Int(p[1]), names[u] == nil { names[u] = String(p[0]) }
        }
        var uids: [Int: Int] = [:]
        for l in (s["uids"] ?? "").split(separator: "\n") {
            // /proc/123/status:Uid:\t1000\t1000\t1000\t1000
            let parts = l.split(separator: ":", maxSplits: 2)
            guard parts.count == 3, let pid = Int(parts[0].split(separator: "/").dropLast().last ?? ""),
                  let uid = parts[2].split(whereSeparator: { $0 == "\t" || $0 == " " }).first.flatMap({ Int($0) }) else { continue }
            uids[pid] = uid
        }

        var rows: [ProcessRow] = []
        rows.reserveCapacity(b.count)
        for (pid, r) in b {
            var cpu = 0.0
            if let prev = a[pid], dTotal > 0, r.ticks >= prev.ticks {
                cpu = Double(r.ticks - prev.ticks) / dTotal * Double(ncpu) * 100
            }
            let uid = uids[pid] ?? -1
            let elapsed = up.map { max(0, $0 - Double(r.start) / hz) }
            rows.append(ProcessRow(pid: pid, ppid: r.ppid, name: Sanitize.text(r.name, maxLength: 64), uid: uid,
                                   user: uid >= 0 ? (names[uid] ?? String(uid)) : "?", cpu: min(cpu, Double(ncpu) * 100),
                                   rssBytes: r.rssPages &* page, threads: r.threads, elapsed: elapsed, state: r.state))
        }
        let session = Set((s["self"] ?? "").split(separator: "\n").compactMap { Int($0) })
        return ProcessSnapshot(rows: rows, memTotalBytes: memTotal, cpuCount: ncpu, sessionPIDs: session, uptime: up)
    }

    public static func parseDetails(_ output: String, pid: Int) -> ProcessDetails? {
        let s = Sections.parse(output)
        guard s["begin"] != nil, s["end"] != nil else { return nil }
        var status: [String: String] = [:]
        for l in (s["status"] ?? "").split(separator: "\n") {
            let p = l.split(separator: ":", maxSplits: 1)
            if p.count == 2 { status[String(p[0])] = p[1].trimmingCharacters(in: .whitespaces) }
        }
        guard !status.isEmpty else { return nil }   // процесс уже завершился
        func line(_ k: String) -> String? {
            let t = (s[k] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        let (system, user, group) = serviceFromCgroup(s["cgroup"] ?? "")
        return ProcessDetails(pid: pid, commandLine: Sanitize.text(line("cmdline") ?? "", maxLength: 4000),
                              executable: line("exe"), workingDirectory: line("cwd"), status: status,
                              openFiles: Int(line("fds") ?? ""), service: system, userService: user, cgroup: group)
    }

    /// Имя systemd-службы из cgroup: «0::/system.slice/nginx.service» → nginx.service.
    public static func serviceFromCgroup(_ text: String) -> (system: String?, user: String?, path: String?) {
        var path: String?
        for l in text.split(separator: "\n") {
            let parts = l.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            let p = String(parts[2])
            if parts[0] == "0" || parts[1] == "name=systemd" || path == nil { path = p; if parts[0] == "0" || parts[1] == "name=systemd" { break } }
        }
        guard let path else { return (nil, nil, nil) }
        let comps = path.split(separator: "/").map(String.init)
        let isUser = comps.contains { $0.hasPrefix("user@") }
        if let svc = comps.last(where: { $0.hasSuffix(".service") && !$0.hasPrefix("user@") }) {
            return isUser ? (nil, svc, path) : (svc, nil, path)
        }
        return (nil, nil, path)
    }
}
