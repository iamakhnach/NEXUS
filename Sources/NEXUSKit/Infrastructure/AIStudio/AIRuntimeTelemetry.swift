import Foundation

public struct AISlotInfo: Equatable, Sendable, Identifiable {
    public var id: Int
    public var contextSize: Int?
    public var isProcessing: Bool?
    /// Токены в контексте слота, если эта версия runtime отдаёт такое поле (`n_past`, `n_tokens`).
    public var usedTokens: Int?
}

public struct AIPropsInfo: Equatable, Sendable {
    public var modelPath: String?
    public var contextSize: Int?
    public var totalSlots: Int?
    public var buildInfo: String?
}

/// Ответ runtime на опрос телеметрии: что включено и что отдано. Ничего не вычисляется за runtime.
public struct AIRuntimeTelemetry: Equatable, Sendable {
    public enum EndpointStatus: Equatable, Sendable {
        case ok, notEnabled, unauthorized, unreachable
        case error(Int)
    }
    public var metricsStatus: EndpointStatus
    public var slotsStatus: EndpointStatus
    public var propsStatus: EndpointStatus?
    /// Счётчики и датчики Prometheus (без префикса `llamacpp:`).
    public var counters: [String: Double]
    public var slots: [AISlotInfo]
    public var props: AIPropsInfo?
    public var date: Date
}

public enum AIRuntimeTelemetryParser {
    private static func status(_ code: Int) -> AIRuntimeTelemetry.EndpointStatus {
        switch code {
        case 200: return .ok
        case 0: return .unreachable
        case 401, 403: return .unauthorized
        case 404, 501: return .notEnabled
        default: return .error(code)
        }
    }

    public static func parseCounters(_ text: String) -> [String: Double] {
        var out: [String: Double] = [:]
        for l in text.split(separator: "\n") where !l.hasPrefix("#") {
            let f = l.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count >= 2, f[0].hasPrefix("llamacpp:"), let v = Double(f[1]), v.isFinite else { continue }
            out[String(f[0].dropFirst(9))] = v
        }
        return out
    }

    public static func parse(_ output: String, now: Date = Date()) -> AIRuntimeTelemetry? {
        let s = Sections.parse(output)
        guard s["begin"] != nil, s["end"] != nil, s["metrics"] != nil || s["slots"] != nil else { return nil }
        let (mc, _) = AIParser.meta(s["metrics"]), (sc, _) = AIParser.meta(s["slots"])
        var t = AIRuntimeTelemetry(metricsStatus: status(mc), slotsStatus: status(sc), propsStatus: nil, counters: [:], slots: [], props: nil, date: now)
        if t.metricsStatus == .ok { t.counters = parseCounters(s["metricsbody"] ?? "") }
        if t.slotsStatus == .ok, let d = (s["slotsbody"] ?? "").data(using: .utf8), let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] {
            t.slots = arr.enumerated().map { i, j in
                AISlotInfo(id: (j["id"] as? Int) ?? i, contextSize: (j["n_ctx"] as? NSNumber)?.intValue, isProcessing: (j["is_processing"] as? Bool) ?? (j["state"] as? Int).map { $0 != 0 },
                           usedTokens: ((j["n_past"] ?? j["n_tokens"]) as? NSNumber)?.intValue)
            }
        }
        if s["props"] != nil {
            let (pc, _) = AIParser.meta(s["props"])
            t.propsStatus = status(pc)
            if t.propsStatus == .ok, let d = (s["propsbody"] ?? "").data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                var info = AIPropsInfo()
                info.modelPath = (j["model_path"] as? String).map { Sanitize.text($0, maxLength: 400) }
                info.totalSlots = (j["total_slots"] as? NSNumber)?.intValue
                info.buildInfo = (j["build_info"] as? String).map { Sanitize.text($0, maxLength: 120) }
                if let g = j["default_generation_settings"] as? [String: Any] { info.contextSize = (g["n_ctx"] as? NSNumber)?.intValue }
                t.props = info
            }
        }
        return t
    }
}

/// Показатели runtime для показа: каждый с достоверностью и источником. Мгновенная скорость — по разности счётчиков runtime между
/// двумя опросами (приблизительно); средняя и всё остальное — значения, которые прислал сам runtime.
public struct AIRuntimeMetrics: Equatable, Sendable {
    public var generationInstant: AIMetric<Double>
    public var promptInstant: AIMetric<Double>
    public var generationAverage: AIMetric<Double>
    public var promptAverage: AIMetric<Double>
    public var kvUsagePercent: AIMetric<Double>
    public var activeRequests: AIMetric<Int>
    public var queueLength: AIMetric<Int>
    public var contextCapacity: AIMetric<Int>
    public var contextUsed: AIMetric<Int>
    public var totalSlots: AIMetric<Int>
    public var buildInfo: AIMetric<String>
    public var metricsEnabled: Bool

    static func reason(_ s: AIRuntimeTelemetry.EndpointStatus, endpoint: String) -> String {
        switch s {
        case .ok: return L10n.t("ai.studio.rt.noField", endpoint)
        case .notEnabled: return endpoint == "/metrics" ? L10n.t("ai.studio.rt.needMetrics") : L10n.t("ai.studio.rt.notEnabled", endpoint)
        case .unauthorized: return L10n.t("ai.studio.rt.unauthorized", endpoint)
        case .unreachable: return L10n.t("ai.studio.rt.unreachable")
        case .error(let c): return L10n.t("ai.studio.rt.httpError", endpoint, c)
        }
    }

    /// - Parameters:
    ///   - previous: предыдущий успешный опрос (для скорости по разности счётчиков).
    ///   - logContext: контекст из журнала запуска — запасной источник ёмкости.
    public static func make(current c: AIRuntimeTelemetry?, previous p: AIRuntimeTelemetry?, logContext: Int?, now: Date = Date()) -> AIRuntimeMetrics {
        guard let c else {
            let u = AIMetric<Double>.unavailable(L10n.t("ai.studio.rt.noData"))
            return AIRuntimeMetrics(generationInstant: u, promptInstant: u, generationAverage: u, promptAverage: u, kvUsagePercent: u, activeRequests: .unavailable(L10n.t("ai.studio.rt.noData")),
                                    queueLength: .unavailable(L10n.t("ai.studio.rt.noData")), contextCapacity: logContext.map { .confirmed($0, .runtimeLog) } ?? .unavailable(L10n.t("ai.studio.rt.noData")),
                                    contextUsed: .unavailable(L10n.t("ai.studio.rt.noData")), totalSlots: .unavailable(L10n.t("ai.studio.rt.noData")), buildInfo: .unavailable(L10n.t("ai.studio.rt.noData")), metricsEnabled: false)
        }
        let m = c.metricsStatus == .ok
        let mReason = reason(c.metricsStatus, endpoint: "/metrics")
        func counter(_ k: String) -> Double? { c.counters[k] }
        func gauge(_ k: String) -> AIMetric<Double> { counter(k).map { .confirmed($0, .runtimeAPI, at: c.date) } ?? .unavailable(m ? L10n.t("ai.studio.rt.noField", k) : mReason) }

        // Мгновенная скорость: Δтокенов / Δсекунд счётчиков runtime. Нет прироста (нет генерации) или счётчик сбросился — значения нет.
        func rate(_ tokens: String, _ seconds: String) -> AIMetric<Double> {
            guard m else { return .unavailable(mReason) }
            guard let p, p.metricsStatus == .ok, let t1 = c.counters[tokens], let s1 = c.counters[seconds], let t0 = p.counters[tokens], let s0 = p.counters[seconds] else { return .unavailable(L10n.t("ai.studio.rt.needTwo")) }
            guard t1 >= t0, s1 >= s0 else { return .unavailable(L10n.t("ai.studio.rt.counterReset")) }
            guard s1 - s0 > 0.0001, t1 - t0 > 0 else { return .unavailable(L10n.t("ai.studio.rt.idle")) }
            return .approximate((t1 - t0) / (s1 - s0), .runtimeAPI, at: c.date, note: L10n.t("ai.studio.rt.deltaNote"))
        }

        let activeFromSlots = c.slotsStatus == .ok ? c.slots.compactMap(\.isProcessing) : []
        let active: AIMetric<Int>
        if let v = counter("requests_processing") { active = .confirmed(Int(v), .runtimeAPI, at: c.date) }
        else if c.slotsStatus == .ok, !activeFromSlots.isEmpty { active = .confirmed(activeFromSlots.filter { $0 }.count, .runtimeAPI, at: c.date, note: "/slots") }
        else { active = .unavailable(m ? L10n.t("ai.studio.rt.noField", "requests_processing") : (c.slotsStatus == .ok ? L10n.t("ai.studio.rt.noField", "is_processing") : mReason)) }
        let queue: AIMetric<Int> = counter("requests_deferred").map { .confirmed(Int($0), .runtimeAPI, at: c.date) } ?? .unavailable(m ? L10n.t("ai.studio.rt.noField", "requests_deferred") : mReason)

        var kv: AIMetric<Double> = .unavailable(m ? L10n.t("ai.studio.rt.noField", "kv_cache_usage_ratio") : mReason)
        if let r = counter("kv_cache_usage_ratio") { kv = .confirmed(r * 100, .runtimeAPI, at: c.date) }

        let propCtx = c.props?.contextSize, slotCtx = c.slots.compactMap(\.contextSize).first
        let capacity: AIMetric<Int>
        if let v = propCtx { capacity = .confirmed(v, .runtimeAPI, at: c.date, note: "/props") }
        else if let v = slotCtx { capacity = .confirmed(v, .runtimeAPI, at: c.date, note: "/slots") }
        else if let v = logContext { capacity = .confirmed(v, .runtimeLog) }
        else { capacity = .unavailable(L10n.t("ai.studio.rt.noCtx")) }

        let used: AIMetric<Int>
        let usedSlots = c.slots.compactMap(\.usedTokens)
        if let t = counter("kv_cache_tokens") { used = .confirmed(Int(t), .runtimeAPI, at: c.date) }
        else if !usedSlots.isEmpty { used = .confirmed(usedSlots.reduce(0, +), .runtimeAPI, at: c.date, note: "/slots") }
        else { used = .unavailable(L10n.t("ai.studio.rt.noUsed")) }

        let slots: AIMetric<Int> = c.props?.totalSlots.map { .confirmed($0, .runtimeAPI, at: c.date) } ?? (c.slotsStatus == .ok && !c.slots.isEmpty ? .confirmed(c.slots.count, .runtimeAPI, at: c.date, note: "/slots") : .unavailable(L10n.t("ai.studio.rt.noCtx")))
        let build: AIMetric<String> = c.props?.buildInfo.map { .confirmed($0, .runtimeAPI, at: c.date) } ?? .unavailable(L10n.t("ai.studio.rt.noProps"))
        return AIRuntimeMetrics(generationInstant: rate("tokens_predicted_total", "tokens_predicted_seconds_total"), promptInstant: rate("prompt_tokens_total", "prompt_seconds_total"),
                                generationAverage: gauge("predicted_tokens_seconds"), promptAverage: gauge("prompt_tokens_seconds"), kvUsagePercent: kv, activeRequests: active, queueLength: queue,
                                contextCapacity: capacity, contextUsed: used, totalSlots: slots, buildInfo: build, metricsEnabled: m)
    }
}

extension AIScripts {
    /// Один пакетный опрос экземпляра: процесс (если он наш) и конечные точки runtime (`/metrics`, `/slots`, при необходимости `/props`).
    /// Запросы короткие (2 секунды, без повторов), ключ читается на сервере из файла и никуда не передаётся.
    public static func instanceTelemetry(_ p: AIModelProfile, includeProps: Bool) -> String {
        prelude(p) + """

        P="${NEXUS_PROC:-/proc}"
        T=$(mktemp) || exit 1; E=$(mktemp) || exit 1
        trap 'rm -f "$T" "$E"' EXIT
        _get() { _m=$(KEYHDR | curl -sS -m 2 -H @- -o "$T" -w '%{http_code}|%{time_total}' "$BASE$1" 2>"$E"); echo "@@$2"; echo "${_m:-000|0}"; echo "@@$2body"; head -c "$3" "$T"; echo; }
        echo "@@begin"
        read_state
        if [ -n "$PID" ] && ident_ok "$PID" "$PST"; then
          echo "@@state"; echo "running|$PID|$PST"
          \(processSections)
        else echo "@@state"; echo "none"; fi
        _get /metrics metrics 65536
        _get /slots slots 32768
        \(includeProps ? "_get /props props 16384" : "")
        echo "@@end"

        """
    }

    static let processSections = """
    echo "@@status"; grep -E '^(VmRSS|VmHWM|RssAnon|RssFile|RssShmem|VmSwap|Threads):' "$P/$PID/status" 2>/dev/null
          echo "@@exe"; readlink "$P/$PID/exe" 2>/dev/null
          echo "@@cmdline"; tr '\\0' '\\n' < "$P/$PID/cmdline" 2>/dev/null | head -n 80
          echo "@@gpuapps"; if command -v nvidia-smi >/dev/null 2>&1; then nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader,nounits 2>/dev/null </dev/null; fi
          echo "@@fdinfo"; for _f in "$P/$PID"/fdinfo/*; do [ -r "$_f" ] || continue; grep -hE '^drm-(client-id|memory-vram|memory-gtt)' "$_f" 2>/dev/null && echo "--"; done | head -n 400
    """
}
