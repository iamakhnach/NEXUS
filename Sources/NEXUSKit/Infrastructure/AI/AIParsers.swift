import Foundation

// MARK: - Скрытие секретов

/// Убирает ключи и токены из любого текста, который попадает в интерфейс, журналы приложения и отчёты.
public enum AIRedactor {
    static let patterns: [(String, String)] = [
        (#"(?i)(--api-key(?:-file)?)(?:=|\s+)(\S+)"#, "$1 ••••"),
        (#"(?i)(authorization\s*[:=]\s*)(?:bearer\s+)?\S+"#, "$1••••"),
        (#"(?i)\bbearer\s+[A-Za-z0-9._~+/=-]{8,}"#, "Bearer ••••"),
        (#"(?i)((?:api[-_ ]?key|apikey|access[-_ ]?token|secret|password|passwd|token)\s*[=:]\s*)\S+"#, "$1••••"),
        (#"\bsk-[A-Za-z0-9_-]{12,}"#, "••••"),
    ]

    public static func redact(_ text: String) -> String {
        var t = text
        for (p, r) in patterns {
            guard let re = try? NSRegularExpression(pattern: p) else { continue }
            t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: r)
        }
        return t
    }

    /// Очистка вывода сервера: управляющие символы убираются, секреты скрываются.
    public static func clean(_ text: String, maxLength: Int = 4000) -> String {
        redact(Sanitize.text(text, maxLength: maxLength))
    }
}

// MARK: - Разбор снимка

public enum AIParser {
    static func num(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.isEmpty || t.hasPrefix("[") || t.lowercased() == "n/a" { return nil }
        return Double(t)
    }

    /// «[[дд-]чч:]мм:сс» → секунды.
    public static func etimeSeconds(_ s: String) -> Int? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        var days = 0
        var rest = Substring(t)
        if let d = t.firstIndex(of: "-") { days = Int(t[..<d]) ?? 0; rest = t[t.index(after: d)...] }
        let parts = rest.split(separator: ":").compactMap { Int($0) }
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        var sec = 0
        for p in parts { sec = sec * 60 + p }
        return days * 86400 + sec
    }

    static func cpuLines(_ text: String?) -> [String: (idle: UInt64, total: UInt64)] {
        var m: [String: (UInt64, UInt64)] = [:]
        for l in (text ?? "").split(separator: "\n") where l.hasPrefix("cpu") {
            let f = l.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count >= 5 else { continue }
            let v = f.dropFirst().compactMap { UInt64($0) }
            guard v.count >= 4 else { continue }
            let idle = v[3] &+ (v.count > 4 ? v[4] : 0)
            m[String(f[0])] = (idle, v.prefix(8).reduce(0, &+))
        }
        return m
    }

    public static func gpus(_ text: String?) -> (list: [AIGPUSample], problem: String?) {
        var list: [AIGPUSample] = []
        var problem: String?
        for l in (text ?? "").split(separator: "\n") {
            if l.hasPrefix("ERR|") {
                let p = l.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
                problem = p.count > 1 && p[1] == "nocmd" ? L10n.t("ai.gpu.noSmi") : L10n.t("ai.gpu.smiFailed", AIRedactor.clean(p.count > 2 ? String(p[2]) : "", maxLength: 160))
                continue
            }
            let f = l.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard f.count >= 12, let idx = Int(f[0]) else { continue }
            let tail = Array(f[(f.count - 10)...])
            let name = f[1..<(f.count - 10)].joined(separator: ", ")
            list.append(AIGPUSample(index: idx, name: Sanitize.text(name, maxLength: 80), utilization: num(tail[0]), memoryUtilization: num(tail[1]),
                                    memoryUsedMiB: num(tail[2]), memoryTotalMiB: num(tail[3]), temperature: num(tail[4]), powerWatts: num(tail[5]),
                                    powerLimitWatts: num(tail[6]), graphicsClockMHz: num(tail[7]), memoryClockMHz: num(tail[8]),
                                    pState: tail[9].isEmpty || tail[9].hasPrefix("[") ? nil : tail[9]))
        }
        return (list, problem)
    }

    public static func parseSnapshot(_ output: String, at date: Date = Date()) -> AISnapshot? {
        let s = Sections.parse(output)
        guard s["begin"] != nil, s["end"] != nil else { return nil }
        func line(_ k: String) -> String { (s[k] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

        // Состояние управляемого процесса.
        let st = line("state").split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        let state = st.first ?? "none"
        let pid = st.count > 1 ? Int(st[1]) : nil
        let ext = st.count > 2 ? Int(st[2]) : nil

        // CPU по двум замерам.
        let c1 = cpuLines(s["cpu1"]), c2 = cpuLines(s["cpu2"])
        func busy(_ key: String) -> Double? {
            guard let a = c1[key], let b = c2[key], b.total > a.total else { return nil }
            let dT = Double(b.total - a.total), dI = Double(b.idle >= a.idle ? b.idle - a.idle : 0)
            return max(0, min(100, (1 - dI / dT) * 100))
        }
        var perCore: [(Int, Double)] = []
        for k in c2.keys where k != "cpu" {
            if let i = Int(k.dropFirst(3)), let v = busy(k) { perCore.append((i, v)) }
        }
        let cores = perCore.sorted { $0.0 < $1.0 }.map(\.1)

        // Процесс.
        var proc: AIProcessInfo?
        if state == "running", let pid {
            let f = line("proc").split(separator: " ", omittingEmptySubsequences: true)
            var cpu: Double?
            if let t1 = ProcessParser.stats(s["pticks1"])[pid], let t2 = ProcessParser.stats(s["pticks2"])[pid],
               let a = c1["cpu"], let b = c2["cpu"], b.total > a.total, t2.ticks >= t1.ticks {
                cpu = Double(t2.ticks - t1.ticks) / Double(b.total - a.total) * Double(max(cores.count, 1)) * 100
            }
            proc = AIProcessInfo(pid: pid, uptimeSeconds: f.first.flatMap { etimeSeconds(String($0)) },
                                 rssBytes: f.count > 1 ? UInt64(f[1]).map { $0 &* 1024 } : nil, cpuPercent: cpu,
                                 threads: Int(line("pthreads")))
        }

        // Память.
        var m: [String: UInt64] = [:]
        for l in (s["mem"] ?? "").split(separator: "\n") {
            let p = l.split(separator: " ", omittingEmptySubsequences: true)
            if p.count >= 2, let v = UInt64(p[1]) { m[String(p[0].dropLast())] = v &* 1024 }
        }
        var mem: AIMemorySample?
        if let total = m["MemTotal"], total > 0 {
            let free = m["MemFree"] ?? 0
            // На старых ядрах без MemAvailable доступное оценивается как свободное + буферы + кэш.
            let avail = m["MemAvailable"] ?? (free &+ (m["Buffers"] ?? 0) &+ (m["Cached"] ?? 0))
            mem = AIMemorySample(total: total, free: free, available: min(avail, total), buffers: m["Buffers"] ?? 0,
                                 cached: (m["Cached"] ?? 0) &+ (m["SReclaimable"] ?? 0), swapTotal: m["SwapTotal"] ?? 0, swapFree: m["SwapFree"] ?? 0)
        }

        var load: (Double, Double, Double)?
        let lf = line("load").split(separator: " ")
        if lf.count >= 3, let a = Double(lf[0]), let b = Double(lf[1]), let c = Double(lf[2]) { load = (a, b, c) }

        let freqs = (s["freq"] ?? "").split(separator: "\n").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        let freq = freqs.isEmpty ? nil : freqs.reduce(0, +) / Double(freqs.count) / 1000

        let g = gpus(s["gpu"])
        var gpuMiB: Double?
        if let pid {
            for l in (s["gpuapps"] ?? "").split(separator: "\n") {
                let p = l.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if p.count >= 2, Int(p[0]) == pid, let v = num(p[1]) { gpuMiB = (gpuMiB ?? 0) + v }
            }
        }

        let code = Int(line("health")) ?? 0
        let health: AIHealth = code == 200 ? .ok : code == 503 ? .loading : (code == 401 || code == 403) ? .unauthorized : code == 0 ? .unreachable : .error(code)

        return AISnapshot(date: date, cpuTotal: busy("cpu"), cpuPerCore: cores, loadAverage: load, cpuFrequencyMHz: freq, memory: mem,
                          gpus: g.list, gpuProblem: g.list.isEmpty ? (g.problem ?? L10n.t("ai.gpu.none")) : nil,
                          process: proc, processVRAMMiB: gpuMiB, managedPID: state == "running" ? pid : (state == "stale" ? pid : nil),
                          externalPID: ext, portListening: line("port") == "listening", health: health,
                          uptimeSeconds: Double(line("uptime").split(separator: " ").first.map(String.init) ?? ""),
                          logTail: (s["logtail"] ?? "").split(separator: "\n").map { AIRedactor.clean(String($0), maxLength: 300) })
    }

    /// Признак: скрипт сообщил, что запись PID устарела (процесс исчез без команды остановки).
    public static func isStale(_ output: String) -> Bool {
        (Sections.parse(output)["state"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("stale")
    }

    // MARK: Сведения о процессоре (lscpu)

    public struct CPUInfo: Equatable, Sendable {
        public var model: String
        public var sockets: Int
        public var coresPerSocket: Int
        public var threadsPerCore: Int
        public var logical: Int
        public var maxMHz: Double?
        public var physicalCores: Int { sockets * coresPerSocket }
    }

    public static func parseLscpu(_ text: String?) -> CPUInfo? {
        var d: [String: String] = [:]
        for l in (text ?? "").split(separator: "\n") {
            let p = l.split(separator: ":", maxSplits: 1)
            if p.count == 2 { d[p[0].trimmingCharacters(in: .whitespaces)] = p[1].trimmingCharacters(in: .whitespaces) }
        }
        guard let model = d["Model name"] else { return nil }
        let sockets = Int(d["Socket(s)"] ?? "") ?? 1
        let cps = Int(d["Core(s) per socket"] ?? "") ?? 1
        let tpc = Int(d["Thread(s) per core"] ?? "") ?? 1
        return CPUInfo(model: Sanitize.text(model, maxLength: 80), sockets: sockets, coresPerSocket: cps, threadsPerCore: tpc,
                       logical: Int(d["CPU(s)"] ?? "") ?? sockets * cps * tpc, maxMHz: Double(d["CPU max MHz"] ?? ""))
    }

    // MARK: Проверки перед запуском

    public static func parsePreflight(_ output: String) -> [AIPreflightCheck] {
        var out: [AIPreflightCheck] = []
        for l in output.split(separator: "\n") where l.hasPrefix("CHECK|") {
            let p = l.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard p.count == 4, let st = AIPreflightCheck.Status(rawValue: p[2]) else { continue }
            let detail = AIRedactor.clean(p[3], maxLength: 160)
            let key = p[1]
            var msg: String
            switch (key, st) {
            case ("binary", .ok): msg = L10n.t("ai.check.binary.ok")
            case ("binary", _): msg = L10n.t(detail == "notexec" ? "ai.check.binary.notexec" : "ai.check.binary.missing")
            case ("model", .ok): msg = L10n.t("ai.check.model.ok", Fmt.bytes(UInt64(detail) ?? 0))
            case ("model", _): msg = L10n.t(detail == "unreadable" ? "ai.check.model.unreadable" : "ai.check.model.missing")
            case ("modeldir", .ok): msg = L10n.t("ai.check.modeldir.ok")
            case ("modeldir", _): msg = L10n.t("ai.check.modeldir.missing")
            case ("apikey", .ok): msg = L10n.t("ai.check.apikey.ok")
            case ("apikey", .warn): msg = L10n.t("ai.check.apikey.perms", detail.replacingOccurrences(of: "perms:", with: ""))
            case ("apikey", _): msg = L10n.t("ai.check.apikey.\(["empty", "unreadable"].contains(detail) ? detail : "missing")")
            case ("statedir", .ok): msg = L10n.t("ai.check.statedir.ok")
            case ("statedir", _): msg = L10n.t("ai.check.statedir.fail")
            case ("instance", .ok): msg = L10n.t("ai.check.instance.ok")
            case ("instance", _): msg = detail.hasPrefix("external:") ? L10n.t("ai.check.instance.external", detail.dropFirst(9).description) : L10n.t("ai.check.instance.running", detail.dropFirst(8).description)
            case ("port", .ok): msg = L10n.t("ai.check.port.ok")
            case ("port", _): msg = L10n.t("ai.check.port.busy", detail)
            case ("gpu", .ok): msg = L10n.t("ai.check.gpu.ok", detail)
            case ("gpu", _): msg = detail == "nocmd" ? L10n.t("ai.check.gpu.nocmd") : L10n.t("ai.check.gpu.fail", detail)
            default: msg = detail
            }
            out.append(AIPreflightCheck(key: key, status: st, message: msg))
        }
        return out
    }

    /// Проверки «GPU» не мешают запуску, если слои на видеокарту не выгружаются (-ngl 0).
    public static func adjustForGPULayers(_ checks: [AIPreflightCheck], gpuLayers: Int) -> [AIPreflightCheck] {
        checks.map { c in
            var c = c
            if c.key == "gpu", c.status == .fail, gpuLayers == 0 { c.status = .warn }
            return c
        }
    }

    // MARK: Запуск и остановка

    public enum StartOutcome: Equatable, Sendable {
        case started(pid: Int)
        case failed(code: String, detail: String, log: [String])
    }

    public static func parseStart(_ output: String, exitCode: Int32) -> StartOutcome {
        var logLines: [String] = []
        var result: StartOutcome?
        for l in output.split(separator: "\n") {
            let p = l.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            if p.first == "OK", p.count >= 2, let pid = Int(p[1]) { result = .started(pid: pid) }
            else if p.first == "ERR", p.count >= 2 { result = .failed(code: p[1], detail: p.count > 2 ? AIRedactor.clean(p[2], maxLength: 160) : "", log: []) }
            else if p.first == "LOG", p.count >= 2 { logLines.append(AIRedactor.clean(p[1...].joined(separator: "|"), maxLength: 300)) }
        }
        if case .failed(let c, let d, _)? = result { return .failed(code: c, detail: d, log: logLines) }
        return result ?? .failed(code: "UNKNOWN", detail: "код \(exitCode)", log: logLines)
    }

    public static func startErrorMessage(code: String, detail: String) -> String {
        switch code {
        case "ALREADY": return L10n.t("ai.start.error.already", detail)
        case "EXTERNAL": return L10n.t("ai.start.error.external", detail)
        case "LOCKED": return L10n.t("ai.start.error.locked")
        case "PORT_BUSY": return L10n.t("ai.start.error.portBusy", detail)
        case "NOBIN": return L10n.t("ai.start.error.nobin")
        case "NOMODEL": return L10n.t("ai.start.error.nomodel")
        case "NOKEY": return L10n.t("ai.start.error.nokey")
        case "NODIR": return L10n.t("ai.start.error.nodir")
        case "STATEDIR": return L10n.t("ai.start.error.statedir")
        case "EXITED": return L10n.t("ai.start.error.exited")
        default: return L10n.t("ai.start.error.unknown", detail)
        }
    }

    public enum StopOutcome: Equatable, Sendable { case none, sent(pid: Int), foreign(pid: Int), gone, failed }

    public static func parseStop(_ output: String) -> StopOutcome {
        for l in output.split(separator: "\n") {
            let p = l.split(separator: "|").map(String.init)
            switch p.first {
            case "NONE": return .none
            case "SENT": return .sent(pid: p.count > 1 ? Int(p[1]) ?? 0 : 0)
            case "FOREIGN": return .foreign(pid: p.count > 1 ? Int(p[1]) ?? 0 : 0)
            case "GONE": return .gone
            case "FAIL": return .failed
            default: continue
            }
        }
        return .failed
    }

    // MARK: Журнал

    public struct LogLine: Identifiable, Equatable, Sendable {
        public enum Level: Sendable { case info, warning, error }
        public var id: Int
        public var text: String
        public var level: Level
    }

    public static func parseLog(_ text: String) -> [LogLine] {
        text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { i, l in
            let s = AIRedactor.clean(String(l), maxLength: 600)
            let low = s.lowercased()
            let level: LogLine.Level = low.contains("error") || low.contains("failed") || low.contains("fatal") || low.contains("out of memory") || low.contains("cuda error") ? .error
                : (low.contains("warn") ? .warning : .info)
            return LogLine(id: i, text: s, level: level)
        }
    }

    // MARK: API

    public struct HealthReport: Equatable, Sendable {
        public var healthCode: Int
        public var healthSeconds: Double
        public var healthBody: String
        public var modelsCode: Int
        public var modelsSeconds: Double
        public var models: [String]
        public var error: String?
        /// Ответ /props (llama.cpp): путь к загруженной модели и размер контекста, если сервер их отдаёт.
        public var loadedModelPath: String?
        public var loadedContext: Int?
    }

    static func meta(_ s: String?) -> (Int, Double) {
        let p = (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|")
        return (Int(p.first ?? "") ?? 0, Double(p.count > 1 ? p[1] : "") ?? 0)
    }

    public static func parseHealth(_ output: String) -> HealthReport? {
        let s = Sections.parse(output)
        guard s["begin"] != nil, s["end"] != nil else { return nil }
        let (hc, ht) = meta(s["health"]), (mc, mt) = meta(s["models"])
        var ids: [String] = []
        if let d = (s["modelsbody"] ?? "").data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            if let data = j["data"] as? [[String: Any]] { ids = data.compactMap { $0["id"] as? String } }
            else if let models = j["models"] as? [[String: Any]] { ids = models.compactMap { ($0["model"] ?? $0["name"]) as? String } }
        }
        let err = [s["healtherr"], s["modelserr"]].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        var loadedPath: String?, loadedCtx: Int?
        if meta(s["props"]).0 == 200, let d = (s["propsbody"] ?? "").data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            loadedPath = (j["model_path"] as? String).map { Sanitize.text($0, maxLength: 400) }
            if let g = j["default_generation_settings"] as? [String: Any] { loadedCtx = g["n_ctx"] as? Int }
        }
        return HealthReport(healthCode: hc, healthSeconds: ht, healthBody: AIRedactor.clean(s["healthbody"] ?? "", maxLength: 300), modelsCode: mc, modelsSeconds: mt,
                            models: ids.map { Sanitize.text($0, maxLength: 120) }, error: err.map { AIRedactor.clean($0, maxLength: 300) },
                            loadedModelPath: loadedPath, loadedContext: loadedCtx)
    }

    /// Тело запроса /v1/chat/completions. `cache_prompt: false` — чтобы повторный запрос реально обрабатывал промпт заново.
    public static func chatRequestBody(prompt: String, maxTokens: Int, temperature: Double = 0.2, model: String = "local") throws -> Data {
        let body: [String: Any] = ["model": model, "messages": [["role": "user", "content": prompt]], "max_tokens": maxTokens,
                                   "temperature": temperature, "stream": false, "cache_prompt": false]
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    public static func parseChat(_ output: String) -> AITestResult? {
        let s = Sections.parse(output)
        guard s["begin"] != nil, s["end"] != nil else { return nil }
        let (code, seconds) = meta(s["meta"])
        let bodyText = (s["body"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let curlErr = (s["err"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var r = AITestResult(ok: false, httpCode: code, totalSeconds: seconds, promptTokens: nil, completionTokens: nil, promptPerSecond: nil,
                             generationPerSecond: nil, finishReason: nil, content: "", reasoning: "", error: nil)
        guard code != 0 else {
            r.error = curlErr.isEmpty ? L10n.t("ai.api.unreachable") : AIRedactor.clean(curlErr, maxLength: 300)
            return r
        }
        let json = bodyText.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        guard code == 200, let j = json else {
            let msg = ((json?["error"] as? [String: Any])?["message"] as? String) ?? (json?["error"] as? String) ?? bodyText
            r.error = L10n.t("ai.api.httpError", code, AIRedactor.clean(msg, maxLength: 300))
            return r
        }
        let choice = (j["choices"] as? [[String: Any]])?.first
        let message = choice?["message"] as? [String: Any]
        r.content = AIRedactor.clean((message?["content"] as? String) ?? "", maxLength: 6000)
        r.reasoning = AIRedactor.clean((message?["reasoning_content"] as? String) ?? (message?["reasoning"] as? String) ?? "", maxLength: 6000)
        r.finishReason = choice?["finish_reason"] as? String
        let usage = j["usage"] as? [String: Any]
        r.promptTokens = (usage?["prompt_tokens"] as? NSNumber)?.intValue
        r.completionTokens = (usage?["completion_tokens"] as? NSNumber)?.intValue
        let t = j["timings"] as? [String: Any]
        r.promptPerSecond = (t?["prompt_per_second"] as? NSNumber)?.doubleValue
        r.generationPerSecond = (t?["predicted_per_second"] as? NSNumber)?.doubleValue
        if r.promptTokens == nil { r.promptTokens = (t?["prompt_n"] as? NSNumber)?.intValue }
        if r.completionTokens == nil { r.completionTokens = (t?["predicted_n"] as? NSNumber)?.intValue }
        // Если сервер не прислал timings, скорость оценивается по общему времени (с запасом на обработку промпта).
        if r.generationPerSecond == nil, let n = r.completionTokens, seconds > 0 { r.generationPerSecond = Double(n) / seconds }
        r.ok = true
        return r
    }

    // MARK: Процессы ИИ

    public struct AIProcessRow: Identifiable, Equatable, Sendable {
        public var pid: Int
        public var ppid: Int
        public var user: String
        public var name: String
        public var cpu: Double?
        public var rssBytes: UInt64
        public var vramMiB: Double?
        public var uptimeSeconds: Int?
        public var threads: Int?
        public var command: String
        public var id: Int { pid }
    }

    public static func parseAIProcesses(_ output: String) -> [AIProcessRow]? {
        let s = Sections.parse(output)
        guard s["begin"] != nil, s["end"] != nil else { return nil }
        let hz = Double(Int((s["hz"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 100)
        func ticks(_ t: String?) -> [Int: UInt64] {
            var m: [Int: UInt64] = [:]
            for l in (t ?? "").split(separator: "\n") {
                // «<pid> <содержимое stat>»
                guard let sp = l.firstIndex(of: " "), let pid = Int(l[..<sp]), let r = ProcessParser.parseStatLine(l[l.index(after: sp)...]) else { continue }
                m[pid] = r.ticks
            }
            return m
        }
        let t1 = ticks(s["ticks1"]), t2 = ticks(s["ticks2"])
        var threads: [Int: Int] = [:]
        for l in (s["threads"] ?? "").split(separator: "\n") {
            let p = l.split(separator: " ")
            if p.count == 2, let a = Int(p[0]), let b = Int(p[1]), b > 0 { threads[a] = b }
        }
        var vram: [Int: Double] = [:]
        for l in (s["gpuapps"] ?? "").split(separator: "\n") {
            let p = l.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if p.count >= 2, let pid = Int(p[0]), let v = num(p[1]) { vram[pid, default: 0] += v }
        }
        var rows: [AIProcessRow] = []
        for l in (s["procs"] ?? "").split(separator: "\n") {
            let f = l.split(separator: " ", maxSplits: 6, omittingEmptySubsequences: true).map(String.init)
            guard f.count >= 7, let pid = Int(f[0]), let ppid = Int(f[1]) else { continue }
            var cpu: Double? = Double(f[3])
            if let a = t1[pid], let b = t2[pid], b >= a { cpu = Double(b - a) / hz * 100 }   // за 1 секунду: 100 % = одно ядро
            let cmd = f[6]
            let argv0 = cmd.split(separator: " ", maxSplits: 1).first.map(String.init) ?? cmd
            rows.append(AIProcessRow(pid: pid, ppid: ppid, user: Sanitize.text(f[2], maxLength: 32), name: Sanitize.text((argv0 as NSString).lastPathComponent, maxLength: 48),
                                     cpu: cpu, rssBytes: (UInt64(f[4]) ?? 0) &* 1024, vramMiB: vram[pid], uptimeSeconds: etimeSeconds(f[5]),
                                     threads: threads[pid], command: AIRedactor.clean(cmd, maxLength: 600)))
        }
        return rows.sorted { ($0.cpu ?? 0) > ($1.cpu ?? 0) }
    }

    public struct ThreadRow: Identifiable, Equatable, Sendable {
        public var tid: Int
        public var name: String
        public var state: Character
        public var cpu: Double
        public var id: Int { tid }
    }

    public static func parseThreads(_ output: String) -> [ThreadRow]? {
        let s = Sections.parse(output)
        guard s["begin"] != nil, s["end"] != nil else { return nil }
        let hz = Double(Int((s["hz"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 100)
        let a = ProcessParser.stats(s["t1"]), b = ProcessParser.stats(s["t2"])
        return b.values.map { r in
            let prev = a[r.pid]?.ticks ?? r.ticks
            return ThreadRow(tid: r.pid, name: Sanitize.text(r.name, maxLength: 32), state: r.state, cpu: r.ticks >= prev ? Double(r.ticks - prev) / hz * 100 : 0)
        }.sorted { $0.cpu > $1.cpu }
    }

    // MARK: Графические устройства

    public struct DevicesReport: Equatable, Sendable {
        public var pci: [String]
        public var nvidia: [String]
        public var llamaDevices: [String]
        public var vulkan: [String]
        public var backends: [String]
        public var versionLine: String
        public var notes: [String]
    }

    public static func parseDevices(_ output: String) -> DevicesReport? {
        let s = Sections.parse(output)
        guard s["begin"] != nil, s["end"] != nil else { return nil }
        func lines(_ k: String) -> [String] {
            (s[k] ?? "").split(separator: "\n").map { AIRedactor.clean(String($0), maxLength: 200) }.filter { !$0.isEmpty && $0 != "NOCMD" }
        }
        func missing(_ k: String) -> Bool { (s[k] ?? "").contains("NOCMD") }
        var notes: [String] = []
        if missing("lspci") { notes.append(L10n.t("ai.devices.noLspci")) }
        if missing("nvidia") { notes.append(L10n.t("ai.devices.noNvidia")) }
        if missing("devices") { notes.append(L10n.t("ai.devices.noCli")) }
        if missing("version") { notes.append(L10n.t("ai.devices.noServer")) }
        let llama = lines("devices").compactMap { l -> String? in
            // «  CUDA0: NVIDIA GeForce RTX 3050 Laptop GPU (3902 MiB, 3500 MiB free)»
            guard let re = try? NSRegularExpression(pattern: #"^\s*([A-Za-z]+[0-9]+):\s*(.+)$"#),
                  let m = re.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)), m.numberOfRanges == 3,
                  let a = Range(m.range(at: 1), in: l), let b = Range(m.range(at: 2), in: l) else { return nil }
            return "\(l[a]): \(l[b])"
        }
        let blob = (lines("version") + lines("devices") + lines("vulkan")).joined(separator: "\n").lowercased()
        var backends: [String] = []
        for (needle, title) in [("cuda", "CUDA"), ("vulkan", "Vulkan"), ("rocm", "ROCm"), ("hip", "HIP"), ("sycl", "SYCL"), ("metal", "Metal"), ("opencl", "OpenCL"), ("blas", "BLAS")]
        where blob.contains(needle) && !backends.contains(title) { backends.append(title) }
        let versionLine = lines("version").first { $0.lowercased().contains("version") } ?? lines("version").first ?? ""
        let vk = lines("vulkan").filter { $0.contains("deviceName") }.map { $0.replacingOccurrences(of: "deviceName", with: "").trimmingCharacters(in: CharacterSet(charactersIn: " =:")) }
        return DevicesReport(pci: lines("lspci"), nvidia: lines("nvidia"), llamaDevices: llama, vulkan: vk, backends: backends, versionLine: versionLine, notes: notes)
    }
}

// MARK: - Тесты производительности

public enum AIBenchmark {
    /// Промпт заданного приблизительного размера. Первая строка уникальна, чтобы кэш промпта сервера не искажал результат.
    public static func prompt(approxTokens: Int, salt: String = UUID().uuidString) -> String {
        let sentence = "The quick brown fox jumps over the lazy dog while the engineer measures prompt processing speed. "
        let perSentence = 20   // ≈ токенов в предложении
        let n = max(1, approxTokens / perSentence)
        return "Run \(salt). Read the following text and then reply with one short sentence.\n" + String(repeating: sentence, count: n)
    }

    public static let generationPrompt = "Write a long, detailed story about a lighthouse keeper who discovers a mysterious signal. Keep writing until you are stopped."

    public static func percentDifference(_ new: Double, _ base: Double) -> Double? { base > 0 ? (new - base) / base * 100 : nil }

    /// Максимумы по снимкам во время теста.
    public struct Peaks: Equatable, Sendable {
        public var vramMiB: Double?
        public var ramBytes: UInt64?
        public var processRSS: UInt64?
        public var gpuTemperature: Double?

        public init() {}

        public mutating func add(_ s: AISnapshot) {
            if let v = s.gpus.compactMap(\.memoryUsedMiB).max() { vramMiB = max(vramMiB ?? 0, v) }
            if let m = s.memory { ramBytes = max(ramBytes ?? 0, m.used) }
            if let r = s.process?.rssBytes { processRSS = max(processRSS ?? 0, r) }
            if let t = s.gpus.compactMap(\.temperature).max() { gpuTemperature = max(gpuTemperature ?? 0, t) }
        }
    }

    /// Результат теста по ответу API и пикам ресурсов.
    public static func result(profile: AIModelProfile, response: AITestResult, rawTimings: (promptSeconds: Double?, generationSeconds: Double?), peaks: Peaks, note: String) -> AIBenchmarkResult {
        var r = AIBenchmarkResult(profileName: profile.name, parameters: profile.benchmarkParameters, note: note, ok: response.ok)
        r.error = response.error
        r.promptTokens = response.promptTokens
        r.generatedTokens = response.completionTokens
        r.promptPerSecond = response.promptPerSecond
        r.generationPerSecond = response.generationPerSecond
        r.promptSeconds = rawTimings.promptSeconds
        r.generationSeconds = rawTimings.generationSeconds
        r.totalSeconds = response.totalSeconds
        r.peakVRAMMiB = peaks.vramMiB
        r.peakRAMBytes = peaks.ramBytes
        r.peakProcessRSSBytes = peaks.processRSS
        r.maxGPUTemperature = peaks.gpuTemperature
        return r
    }

    /// Времена обработки промпта и генерации из timings ответа (мс → с).
    public static func timings(_ output: String) -> (promptSeconds: Double?, generationSeconds: Double?) {
        let s = Sections.parse(output)
        guard let d = (s["body"] ?? "").data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let t = j["timings"] as? [String: Any] else { return (nil, nil) }
        return ((t["prompt_ms"] as? NSNumber).map { $0.doubleValue / 1000 }, (t["predicted_ms"] as? NSNumber).map { $0.doubleValue / 1000 })
    }
}
