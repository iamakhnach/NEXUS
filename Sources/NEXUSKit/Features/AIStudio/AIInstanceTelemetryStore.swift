import Foundation
import Combine

/// Точка истории процесса экземпляра.
public struct AITelemetryPoint: Equatable, Sendable {
    public var date: Date
    public var rssBytes: UInt64?
    public var anonBytes: UInt64?
    public var fileBytes: UInt64?
    public var swapBytes: UInt64?
    public var vramBytes: UInt64?
}

/// Точка истории телеметрии runtime. Мгновенные скорости — по разности счётчиков (приблизительно), остальное — значения runtime.
public struct AIRuntimePoint: Equatable, Sendable {
    public var date: Date
    public var generationInstant: Double?
    public var promptInstant: Double?
    public var generationAverage: Double?
    public var kvUsagePercent: Double?
    public var activeRequests: Int?
}

/// Наблюдение за экземпляром: память и параметры процесса (ОС, драйвер), последние предупреждения журнала.
/// Опрос идёт только пока открыта диагностика выбранного экземпляра; замеры не накладываются, при медленном сервере интервал увеличивается.
/// Хранилище только наблюдает: оно ничего не запускает, не останавливает и не меняет.
@MainActor
public final class AIInstanceTelemetryStore: ObservableObject {
    @Published public private(set) var details: [String: AIProcessDetail] = [:]
    @Published public private(set) var histories: [String: [AITelemetryPoint]] = [:]
    @Published public private(set) var problems: [String: [AIParser.LogLine]] = [:]
    @Published public private(set) var runtime: [String: AIRuntimeTelemetry] = [:]
    @Published public private(set) var runtimeHistory: [String: [AIRuntimePoint]] = [:]
    @Published public private(set) var issue: String?
    @Published public private(set) var lastUpdate: Date?
    @Published public private(set) var effectiveInterval: TimeInterval = 5
    public private(set) var requestedInterval: TimeInterval = 5
    public var isSlowedDown: Bool { effectiveInterval > requestedInterval }

    let studio: AIStudioStore
    let runner: AdminRunner
    let connection: ServerConnection
    private var loop: Task<Void, Never>?
    private var inFlight = false
    private var lastLogRead: [String: Date] = [:]
    private var previousRuntime: [String: AIRuntimeTelemetry] = [:]
    private var propsCache: [String: (pid: Int, info: AIPropsInfo, date: Date)] = [:]
    public static let maxHistory = 3600

    public init(studio: AIStudioStore, runner: AdminRunner, connection: ServerConnection) { self.studio = studio; self.runner = runner; self.connection = connection }

    public func start(instanceID: @escaping @MainActor () -> String, interval: TimeInterval) {
        requestedInterval = max(1, interval); effectiveInterval = requestedInterval
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let t0 = Date()
                let id = instanceID()
                if !id.isEmpty { await self.refreshOnce(id) }
                let d = Date().timeIntervalSince(t0)
                self.effectiveInterval = d > self.requestedInterval * 0.7 ? min(60, (d / 0.7).rounded(.up)) : self.requestedInterval
                try? await Task.sleep(nanoseconds: UInt64(max(0.2, self.effectiveInterval - d) * 1_000_000_000))
            }
        }
    }

    public func stop() { loop?.cancel(); loop = nil }

    /// Один пакетный замер процесса. Параллельные замеры не запускаются.
    @discardableResult
    public func refreshOnce(_ id: String) async -> AIProcessDetail? {
        guard !inFlight else { return details[id] }
        guard connection.state == .connected, let sp = try? studio.launchSpec(for: id) else {
            issue = connection.state == .connected ? nil : L10n.t("ai.studio.diag.offline", lastUpdate.map { Fmt.dateTime($0) } ?? Fmt.dash)
            return details[id]
        }
        inFlight = true
        defer { inFlight = false }
        do {
            let known = details[id]?.pid
            let needProps = propsCache[id].map { Date().timeIntervalSince($0.date) > 300 || $0.pid != known } ?? true
            let r = try await runner.run(AIScripts.instanceTelemetry(sp.process, includeProps: needProps), timeout: 20)
            guard Sections.parse(r.stdout)["begin"] != nil else { throw AdminError.failed(r.message) }
            issue = nil
            lastUpdate = Date()
            ingestRuntime(id, r.stdout, pid: AIProcessParser.parse(r.stdout)?.pid)
            if let d = AIProcessParser.parse(r.stdout) {
                details[id] = d
                var h = histories[id] ?? []
                h.append(AITelemetryPoint(date: d.date, rssBytes: d.rssBytes, anonBytes: d.rssAnonBytes, fileBytes: d.rssFileBytes, swapBytes: d.swapBytes, vramBytes: d.vramBytes))
                if h.count > Self.maxHistory { h.removeFirst(h.count - Self.maxHistory) }
                histories[id] = h
                await readProblemsIfDue(id, sp)
            } else {
                details[id] = nil     // процесс не найден: старые значения не выдаются за текущие
            }
        } catch is CancellationError {
        } catch {
            issue = L10n.t("ai.studio.diag.error", (error as? LocalizedError)?.errorDescription ?? error.localizedDescription, lastUpdate.map { Fmt.dateTime($0) } ?? Fmt.dash)
        }
        return details[id]
    }

    /// Телеметрия runtime: `/props` кэшируется (медленный уровень), `/metrics` и `/slots` читаются на каждом замере.
    private func ingestRuntime(_ id: String, _ output: String, pid: Int?) {
        guard var t = AIRuntimeTelemetryParser.parse(output) else { return }
        if t.props != nil, let pid { propsCache[id] = (pid, t.props!, t.date) }
        else if t.propsStatus == nil, let c = propsCache[id], c.pid == pid { t.props = c.info; t.propsStatus = .ok }
        previousRuntime[id] = runtime[id]
        runtime[id] = t
        let m = AIRuntimeMetrics.make(current: t, previous: previousRuntime[id], logContext: nil)
        var h = runtimeHistory[id] ?? []
        h.append(AIRuntimePoint(date: t.date, generationInstant: m.generationInstant.value, promptInstant: m.promptInstant.value, generationAverage: m.generationAverage.value,
                                kvUsagePercent: m.kvUsagePercent.value, activeRequests: m.activeRequests.value))
        if h.count > Self.maxHistory { h.removeFirst(h.count - Self.maxHistory) }
        runtimeHistory[id] = h
    }

    /// Показатели runtime с достоверностью и источником.
    public func metrics(_ id: String, logContext: Int?) -> AIRuntimeMetrics {
        AIRuntimeMetrics.make(current: runtime[id], previous: previousRuntime[id], logContext: logContext)
    }

    /// Предупреждения и ошибки из хвоста журнала — не чаще раза в 30 секунд (медленный уровень).
    private func readProblemsIfDue(_ id: String, _ sp: AILaunchSpec) async {
        if let t = lastLogRead[id], Date().timeIntervalSince(t) < 30 { return }
        lastLogRead[id] = Date()
        guard let r = try? await runner.run(AIScripts.logs(sp.process, lines: 400), timeout: 15) else { return }
        problems[id] = Array(AIParser.parseLog(r.stdout).filter { $0.level != .info }.suffix(12))
    }

    public func forget(_ id: String) { details[id] = nil; histories[id] = nil; problems[id] = nil; lastLogRead[id] = nil; runtime[id] = nil; runtimeHistory[id] = nil; previousRuntime[id] = nil; propsCache[id] = nil }
}
