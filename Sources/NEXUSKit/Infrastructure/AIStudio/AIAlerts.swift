import Foundation

/// Основа системы предупреждений. Предупреждения — только наблюдение: приложение сообщает о проблеме и её источнике,
/// но не меняет параметры запуска, не перезапускает экземпляры и не управляет конфигурацией модели.
public struct AIAlert: Identifiable, Equatable, Sendable {
    public enum Severity: Int, Comparable, Sendable, Codable {
        case info = 0, warning, critical
        public static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
        public var title: String { L10n.t("ai.alert.severity.\(self)") }
    }
    public enum Category: String, Sendable, Codable, CaseIterable {
        case hardware, memory, process, api
        public var title: String { L10n.t("ai.alert.category.\(rawValue)") }
    }
    /// Стабильный ключ: пока условие держится, это одно и то же предупреждение (время «с» не сбрасывается).
    public var id: String
    public var severity: Severity
    public var category: Category
    public var title: String
    public var detail: String
    public var source: AIMetricSource
    public var instanceID: String?

    public init(id: String, severity: Severity, category: Category, title: String, detail: String, source: AIMetricSource, instanceID: String?) {
        self.id = id; self.severity = severity; self.category = category; self.title = title; self.detail = detail; self.source = source; self.instanceID = instanceID
    }
}

/// Пороги предупреждений. Значения по умолчанию — осторожные, редактируются в настройках.
public struct AIAlertThresholds: Codable, Equatable, Sendable {
    public var gpuTempWarn = 80.0, gpuTempCritical = 90.0
    public var cpuTempWarn = 85.0, cpuTempCritical = 95.0
    public var vramWarnPercent = 90.0, vramCriticalPercent = 97.0
    public var ramAvailableWarnPercent = 10.0, ramAvailableCriticalPercent = 4.0
    public var kvWarnPercent = 90.0
    public var contextWarnPercent = 90.0
    /// Данные считаются устаревшими, если не обновлялись дольше этого числа интервалов опроса.
    public var staleIntervals = 3.0
    public init() {}
}

/// Входные данные для оценки одного экземпляра.
public struct AIAlertInput: Sendable {
    public var instanceID: String
    public var instanceName: String
    public var status: AIInstanceStatus
    public var health: AIHealth?
    public var process: AIProcessDetail?
    public var layout: AILaunchLayout?
    public var requestedGPULayers: Int?
    public var runtime: AIRuntimeMetrics?
    public var runtimeMetricsStatus: AIRuntimeTelemetry.EndpointStatus?
    public var logProblems: [String]
    /// Возраст последних данных опроса, секунды.
    public var dataAge: TimeInterval?
    public var pollInterval: TimeInterval

    public init(instanceID: String, instanceName: String, status: AIInstanceStatus, health: AIHealth?, process: AIProcessDetail?, layout: AILaunchLayout?, requestedGPULayers: Int?,
                runtime: AIRuntimeMetrics?, runtimeMetricsStatus: AIRuntimeTelemetry.EndpointStatus?, logProblems: [String], dataAge: TimeInterval?, pollInterval: TimeInterval) {
        self.instanceID = instanceID; self.instanceName = instanceName; self.status = status; self.health = health; self.process = process; self.layout = layout
        self.requestedGPULayers = requestedGPULayers; self.runtime = runtime; self.runtimeMetricsStatus = runtimeMetricsStatus; self.logProblems = logProblems
        self.dataAge = dataAge; self.pollInterval = pollInterval
    }
}

public enum AIAlertEvaluator {
    private static let oomMarkers = ["out of memory", "failed to allocate", "cudamalloc failed", "cuda error", "unable to allocate", "ggml_cuda_host_malloc", "killed"]

    /// Оценка по ресурсам сервера: устройства и память (одинаково для любого производителя GPU).
    public static func evaluate(server s: AIServerSnapshot?, thresholds t: AIAlertThresholds = AIAlertThresholds()) -> [AIAlert] {
        guard let s else { return [] }
        var out: [AIAlert] = []
        func gpu(_ key: String, _ name: String, temp: Double?, vramPercent: Double?, source: AIMetricSource) {
            if let v = temp {
                if v >= t.gpuTempCritical { out.append(AIAlert(id: "hw.temp.\(key)", severity: .critical, category: .hardware, title: L10n.t("ai.alert.gpuTemp", name), detail: L10n.t("ai.alert.gpuTemp.detail", Fmt.temperature(v), Fmt.temperature(t.gpuTempCritical)), source: source, instanceID: nil)) }
                else if v >= t.gpuTempWarn { out.append(AIAlert(id: "hw.temp.\(key)", severity: .warning, category: .hardware, title: L10n.t("ai.alert.gpuTemp", name), detail: L10n.t("ai.alert.gpuTemp.detail", Fmt.temperature(v), Fmt.temperature(t.gpuTempWarn)), source: source, instanceID: nil)) }
            }
            if let v = vramPercent {
                if v >= t.vramCriticalPercent { out.append(AIAlert(id: "mem.vram.\(key)", severity: .critical, category: .memory, title: L10n.t("ai.alert.vram", name), detail: L10n.t("ai.alert.vram.detail", Fmt.percent(v)), source: source, instanceID: nil)) }
                else if v >= t.vramWarnPercent { out.append(AIAlert(id: "mem.vram.\(key)", severity: .warning, category: .memory, title: L10n.t("ai.alert.vram", name), detail: L10n.t("ai.alert.vram.detail", Fmt.percent(v)), source: source, instanceID: nil)) }
            }
        }
        for g in s.base.gpus { gpu("nv\(g.index)", g.name, temp: g.temperature, vramPercent: g.memoryPercent, source: .driver) }
        for g in s.otherGPUs { gpu(g.id, g.title, temp: g.temperature, vramPercent: g.vramPercent, source: .driver) }
        if let c = s.cpuTemperature {
            if c >= t.cpuTempCritical { out.append(AIAlert(id: "hw.temp.cpu", severity: .critical, category: .hardware, title: L10n.t("ai.alert.cpuTemp"), detail: L10n.t("ai.alert.gpuTemp.detail", Fmt.temperature(c), Fmt.temperature(t.cpuTempCritical)), source: .os, instanceID: nil)) }
            else if c >= t.cpuTempWarn { out.append(AIAlert(id: "hw.temp.cpu", severity: .warning, category: .hardware, title: L10n.t("ai.alert.cpuTemp"), detail: L10n.t("ai.alert.gpuTemp.detail", Fmt.temperature(c), Fmt.temperature(t.cpuTempWarn)), source: .os, instanceID: nil)) }
        }
        if let m = s.base.memory, m.total > 0 {
            let avail = Double(m.available) / Double(m.total) * 100
            if avail <= t.ramAvailableCriticalPercent { out.append(AIAlert(id: "mem.ram", severity: .critical, category: .memory, title: L10n.t("ai.alert.ram"), detail: L10n.t("ai.alert.ram.detail", Fmt.percent(avail), Fmt.bytes(m.available)), source: .os, instanceID: nil)) }
            else if avail <= t.ramAvailableWarnPercent { out.append(AIAlert(id: "mem.ram", severity: .warning, category: .memory, title: L10n.t("ai.alert.ram"), detail: L10n.t("ai.alert.ram.detail", Fmt.percent(avail), Fmt.bytes(m.available)), source: .os, instanceID: nil)) }
        }
        return out.sorted { $0.severity > $1.severity }
    }

    /// Оценка экземпляра: процесс, API, память процесса, runtime.
    public static func evaluate(_ i: AIAlertInput, thresholds t: AIAlertThresholds = AIAlertThresholds()) -> [AIAlert] {
        var out: [AIAlert] = []
        func add(_ key: String, _ sev: AIAlert.Severity, _ cat: AIAlert.Category, _ title: String, _ detail: String, _ src: AIMetricSource) {
            out.append(AIAlert(id: "\(key).\(i.instanceID)", severity: sev, category: cat, title: title, detail: detail, source: src, instanceID: i.instanceID))
        }
        let name = i.instanceName
        // Процесс.
        if case .error(let m) = i.status { add("proc.error", .critical, .process, L10n.t("ai.alert.procError", name), AIRedactor.clean(m, maxLength: 240), .os) }
        for line in i.logProblems.suffix(20) where oomMarkers.contains(where: { line.lowercased().contains($0) }) {
            add("proc.oom", .critical, .memory, L10n.t("ai.alert.oom", name), AIRedactor.clean(line, maxLength: 240), .runtimeLog); break
        }
        if let l = i.layout, let g = l.gpuLayers, let req = i.requestedGPULayers, let total = l.totalLayers, req >= 0, req < total, g != req {
            add("proc.layers", .info, .process, L10n.t("ai.alert.layers", name), L10n.t("ai.studio.layers.mismatch.ngl", req, g), .runtimeLog)
        }
        // API.
        if i.process != nil || i.status == .running || i.status == .starting {
            switch i.health {
            case .unreachable?: if i.status != .starting { add("api.down", .warning, .api, L10n.t("ai.alert.apiDown", name), L10n.t("ai.alert.apiDown.detail"), .runtimeAPI) }
            case .unauthorized?: add("api.auth", .warning, .api, L10n.t("ai.alert.apiAuth", name), L10n.t("ai.alert.apiAuth.detail"), .runtimeAPI)
            case .error(let c)?: add("api.http", .warning, .api, L10n.t("ai.alert.apiHttp", name, c), L10n.t("ai.alert.apiDown.detail"), .runtimeAPI)
            default: break
            }
        }
        // Память процесса.
        if let p = i.process {
            if let swap = p.swapBytes, swap > 0 { add("mem.swap", .warning, .memory, L10n.t("ai.alert.procSwap", name), L10n.t("ai.alert.procSwap.detail", Fmt.bytes(swap)), .os) }
        }
        // Runtime.
        if let r = i.runtime {
            if let kv = r.kvUsagePercent.value, kv >= t.kvWarnPercent { add("rt.kv", .warning, .memory, L10n.t("ai.alert.kv", name), L10n.t("ai.alert.kv.detail", Fmt.percent(kv)), .runtimeAPI) }
            if let u = r.contextUsed.value, let c = r.contextCapacity.value, c > 0, Double(u) / Double(c) * 100 >= t.contextWarnPercent {
                add("rt.ctx", .warning, .memory, L10n.t("ai.alert.ctx", name), L10n.t("ai.alert.ctx.detail", u, c), .runtimeAPI)
            }
            if let q = r.queueLength.value, q > 0 { add("rt.queue", .info, .process, L10n.t("ai.alert.queue", name), L10n.t("ai.alert.queue.detail", q), .runtimeAPI) }
        }
        if i.status == .running, i.runtimeMetricsStatus == .notEnabled { add("rt.nometrics", .info, .api, L10n.t("ai.alert.noMetrics", name), L10n.t("ai.studio.rt.needMetrics"), .runtimeAPI) }
        // Устаревшие данные: показатели нельзя выдавать за текущие.
        if let age = i.dataAge, age > i.pollInterval * t.staleIntervals + 2, i.status != .stopped {
            add("data.stale", .warning, .process, L10n.t("ai.alert.stale", name), L10n.t("ai.alert.stale.detail", Int(age)), .app)
        }
        return out.sorted { $0.severity > $1.severity }
    }
}
