import Foundation

/// Сведения о процессе экземпляра из ОС и драйверов. Память процесса — отдельно от системной памяти.
public struct AIProcessDetail: Equatable, Sendable {
    public var pid: Int
    public var startTime: String
    /// Из `/proc/PID/status`: VmRSS = RssAnon + RssFile + RssShmem. RssFile у llama.cpp — страницы модели, отображённой через mmap.
    public var rssBytes: UInt64?
    public var peakRSSBytes: UInt64?
    public var rssAnonBytes: UInt64?
    public var rssFileBytes: UInt64?
    public var rssShmemBytes: UInt64?
    public var swapBytes: UInt64?
    /// Число потоков процесса в ОС (не равно `-t` runtime: включает служебные потоки).
    public var osThreads: Int?
    public var exePath: String?
    public var arguments: [String]
    /// VRAM процесса: NVIDIA — `nvidia-smi --query-compute-apps`; AMD — fdinfo драйвера amdgpu (если ядро отдаёт).
    public var nvidiaVRAMBytes: UInt64?
    public var amdVRAMBytes: UInt64?
    public var amdGTTBytes: UInt64?
    /// Размер файла модели из аргумента `-m` (stat на сервере): работает и для процесса, запущенного не из NEXUS.
    public var modelFileBytes: UInt64?
    public var date: Date

    public init(pid: Int, startTime: String, rssBytes: UInt64? = nil, peakRSSBytes: UInt64? = nil, rssAnonBytes: UInt64? = nil, rssFileBytes: UInt64? = nil, rssShmemBytes: UInt64? = nil,
                swapBytes: UInt64? = nil, osThreads: Int? = nil, exePath: String? = nil, arguments: [String] = [], nvidiaVRAMBytes: UInt64? = nil, amdVRAMBytes: UInt64? = nil,
                amdGTTBytes: UInt64? = nil, date: Date = Date()) {
        self.pid = pid; self.startTime = startTime; self.rssBytes = rssBytes; self.peakRSSBytes = peakRSSBytes; self.rssAnonBytes = rssAnonBytes; self.rssFileBytes = rssFileBytes
        self.rssShmemBytes = rssShmemBytes; self.swapBytes = swapBytes; self.osThreads = osThreads; self.exePath = exePath; self.arguments = arguments
        self.nvidiaVRAMBytes = nvidiaVRAMBytes; self.amdVRAMBytes = amdVRAMBytes; self.amdGTTBytes = amdGTTBytes; self.date = date
    }

    /// Значение аргумента запуска («-t 6» → "6", «--port=9931» → "9931").
    public func argValue(_ flags: String...) -> String? {
        for (i, a) in arguments.enumerated() {
            for f in flags {
                if a == f, i + 1 < arguments.count { return arguments[i + 1] }
                if a.hasPrefix(f + "=") { return String(a.dropFirst(f.count + 1)) }
            }
        }
        return nil
    }

    public var modelPathArgument: String? { argValue("-m", "--model") }
    public var vramBytes: UInt64? { nvidiaVRAMBytes ?? amdVRAMBytes }
}

public enum AIProcessParser {
    private static func kb(_ line: Substring) -> UInt64? {
        let f = line.split(separator: ":", maxSplits: 1)
        guard f.count == 2 else { return nil }
        let t = f[1].split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard let n = t.first.flatMap({ UInt64($0) }) else { return nil }
        return n &* 1024
    }

    /// Разбор ответа `AIScripts.processDetail`. nil — процесс не найден или ответ непонятен.
    public static func parse(_ output: String, now: Date = Date()) -> AIProcessDetail? {
        let s = Sections.parse(output)
        guard s["begin"] != nil, s["end"] != nil else { return nil }
        let st = (s["state"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard st.count >= 3, st[0] == "running", let pid = Int(st[1]) else { return nil }
        var d = AIProcessDetail(pid: pid, startTime: st[2], date: now)
        for l in (s["status"] ?? "").split(separator: "\n") {
            if l.hasPrefix("VmRSS:") { d.rssBytes = kb(l) }
            else if l.hasPrefix("VmHWM:") { d.peakRSSBytes = kb(l) }
            else if l.hasPrefix("RssAnon:") { d.rssAnonBytes = kb(l) }
            else if l.hasPrefix("RssFile:") { d.rssFileBytes = kb(l) }
            else if l.hasPrefix("RssShmem:") { d.rssShmemBytes = kb(l) }
            else if l.hasPrefix("VmSwap:") { d.swapBytes = kb(l) }
            else if l.hasPrefix("Threads:") { d.osThreads = l.split(separator: ":", maxSplits: 1).last.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } }
        }
        let exe = (s["exe"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        d.exePath = exe.isEmpty ? nil : Sanitize.text(exe, maxLength: 400)
        // Аргументы: секреты маскируются (ключ API процессу передаётся только файлом, но на всякий случай).
        var args = (s["cmdline"] ?? "").split(separator: "\n", omittingEmptySubsequences: true).map { AIRedactor.clean(String($0), maxLength: 400) }
        for (i, a) in args.enumerated() where (a == "--api-key" || a == "-k") && i + 1 < args.count { args[i + 1] = "••••" }
        d.arguments = Array(args.prefix(80))
        d.modelFileBytes = UInt64((s["modelsize"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        // NVIDIA: сумма по строкам процесса (МиБ).
        var nv: Double?
        for l in (s["gpuapps"] ?? "").split(separator: "\n") {
            let p = l.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if p.count >= 2, Int(p[0]) == pid, let v = AIParser.num(p[1]) { nv = (nv ?? 0) + v }
        }
        d.nvidiaVRAMBytes = nv.flatMap { ($0 * 1_048_576).safeUInt64 }
        // AMD: fdinfo, блоки через «--», один клиент считается один раз.
        var perClient: [String: (vram: UInt64, gtt: UInt64)] = [:]
        var sawAny = false
        var block: [Substring] = []
        func flush() {
            defer { block = [] }
            guard !block.isEmpty else { return }
            var id = "?", vram: UInt64 = 0, gtt: UInt64 = 0, hasMem = false
            for l in block {
                let parts = l.split(separator: ":", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let v = parts[1].split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                if parts[0] == "drm-client-id", let x = v.first { id = x }
                else if parts[0] == "drm-memory-vram" || parts[0] == "drm-memory-gtt", let n = v.first.flatMap({ UInt64($0) }) {
                    let unit = v.count > 1 ? v[1] : "B"
                    let mult: UInt64 = unit == "KiB" ? 1024 : unit == "MiB" ? 1_048_576 : unit == "GiB" ? 1_073_741_824 : 1
                    if parts[0] == "drm-memory-vram" { vram = n &* mult } else { gtt = n &* mult }
                    hasMem = true
                }
            }
            if hasMem { sawAny = true; let o = perClient[id]; perClient[id] = (max(o?.vram ?? 0, vram), max(o?.gtt ?? 0, gtt)) }
        }
        for l in (s["fdinfo"] ?? "").split(separator: "\n") { if l == "--" { flush() } else { block.append(l) } }
        flush()
        if sawAny { d.amdVRAMBytes = perClient.values.map(\.vram).reduce(0, +); d.amdGTTBytes = perClient.values.map(\.gtt).reduce(0, +) }
        return d
    }
}

extension AIScripts {
    /// Память и параметры процесса экземпляра из `/proc` и драйверов: легко читается на каждом обновлении.
    /// Процесс проверяется так же, как при остановке (PID, время старта, исполняемый файл, порт, владелец).
    public static func processDetail(_ p: AIModelProfile) -> String {
        prelude(p) + """

        P="${NEXUS_PROC:-/proc}"
        echo "@@begin"
        read_state
        if [ -z "$PID" ] || ! ident_ok "$PID" "$PST"; then echo "@@state"; echo "none"; echo "@@end"; exit 0; fi
        echo "@@state"; echo "running|$PID|$PST"
        echo "@@status"; grep -E '^(VmRSS|VmHWM|RssAnon|RssFile|RssShmem|VmSwap|Threads):' "$P/$PID/status" 2>/dev/null
        echo "@@exe"; readlink "$P/$PID/exe" 2>/dev/null
        echo "@@cmdline"; tr '\\0' '\\n' < "$P/$PID/cmdline" 2>/dev/null | head -n 80
        echo "@@modelsize"; _m=$(tr '\\0' '\\n' < "$P/$PID/cmdline" 2>/dev/null | awk 'p{print; exit} $0=="-m"||$0=="--model"{p=1}'); if [ -n "$_m" ] && [ -f "$_m" ]; then stat -c %s "$_m" 2>/dev/null; fi
        echo "@@gpuapps"; if command -v nvidia-smi >/dev/null 2>&1; then nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader,nounits 2>/dev/null </dev/null; fi
        echo "@@fdinfo"; for _f in "$P/$PID"/fdinfo/*; do [ -r "$_f" ] || continue; grep -hE '^drm-(client-id|memory-vram|memory-gtt)' "$_f" 2>/dev/null && echo "--"; done | head -n 400
        echo "@@end"

        """
    }
}
