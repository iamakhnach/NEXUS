import Foundation
import Combine

/// Точка истории ресурсов сервера. Значения устройств хранятся отдельно по идентификатору устройства.
public struct AIServerHistoryPoint: Equatable, Sendable {
    public struct Device: Equatable, Sendable {
        public var utilization: Double?
        public var vramPercent: Double?
        public var temperature: Double?
        public var powerWatts: Double?
    }
    public var date: Date
    public var cpu: Double?
    public var ramPercent: Double?
    public var swapPercent: Double?
    public var rxBytesPerSecond: Double?
    public var txBytesPerSecond: Double?
    public var cpuTemperature: Double?
    public var devices: [String: Device]
}

/// Опрос ресурсов выбранного сервера: один пакетный SSH-запрос на замер, история в памяти, настраиваемый интервал.
/// Параллельные запросы не запускаются; при недоступном сервере показываются последние данные с пометкой.
@MainActor
public final class AIServerMonitorStore: ObservableObject {
    public static let maxHistory = 3600

    @Published public private(set) var snapshot: AIServerSnapshot?
    @Published public private(set) var history: [AIServerHistoryPoint] = []
    @Published public private(set) var issue: String?
    @Published public private(set) var staticInfo: AIServerStatic?
    @Published public private(set) var lastUpdate: Date?

    let runner: AdminRunner
    let connection: ServerConnection
    private var loop: Task<Void, Never>?
    private var inFlight = false
    private var interval: TimeInterval = 5
    /// Фактический интервал: удлиняется, если замер занимает больше 70 % интервала (запросы не копятся).
    @Published public private(set) var effectiveInterval: TimeInterval = 5
    @Published public private(set) var lastDuration: TimeInterval?
    public var isSlowedDown: Bool { effectiveInterval > interval }

    public init(runner: AdminRunner, connection: ServerConnection) { self.runner = runner; self.connection = connection }

    public func start(interval: TimeInterval) {
        self.interval = max(1, interval)
        effectiveInterval = self.interval
        loop?.cancel()
        loop = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let t0 = Date()
                await self.refreshOnce(includeStatic: self.staticInfo == nil, gap: min(1, self.interval * 0.4))
                let d = Date().timeIntervalSince(t0)
                self.lastDuration = d
                // Следующий замер — только после завершения предыдущего; медленный сервер получает более редкий опрос.
                self.effectiveInterval = d > self.interval * 0.7 ? min(60, (d / 0.7).rounded(.up)) : self.interval
                try? await Task.sleep(nanoseconds: UInt64(max(0.2, self.effectiveInterval - d) * 1_000_000_000))
            }
        }
    }

    public func stop() { loop?.cancel(); loop = nil }

    @discardableResult
    public func refreshOnce(includeStatic: Bool = false, gap: Double = 1) async -> AIServerSnapshot? {
        guard !inFlight else { return snapshot }
        guard connection.state == .connected else {
            issue = L10n.t("ai.studio.diag.offline", lastUpdate.map { Fmt.dateTime($0) } ?? Fmt.dash)
            return snapshot
        }
        inFlight = true
        defer { inFlight = false }
        do {
            let r = try await runner.run(AIScripts.serverMonitor(gapSeconds: gap, includeStatic: includeStatic || staticInfo == nil), timeout: 30)
            if r.stdout.contains("@@lscpu") || r.stdout.contains("@@lspci") { staticInfo = AIServerParser.parseStatic(r.stdout) }
            guard var s = AIServerParser.parse(r.stdout, gap: gap, staticInfo: staticInfo) else { throw AdminError.failed(r.message) }
            s.base.date = Date()
            snapshot = s
            lastUpdate = s.date
            issue = nil
            append(s)
            return s
        } catch is CancellationError {
            return snapshot
        } catch {
            issue = L10n.t("ai.studio.diag.error", (error as? LocalizedError)?.errorDescription ?? error.localizedDescription, lastUpdate.map { Fmt.dateTime($0) } ?? Fmt.dash)
            return snapshot
        }
    }

    private func append(_ s: AIServerSnapshot) {
        var devices: [String: AIServerHistoryPoint.Device] = [:]
        for g in s.base.gpus { devices["nv\(g.index)"] = .init(utilization: g.loadPercent, vramPercent: g.memoryPercent, temperature: g.temperature, powerWatts: g.powerWatts) }
        for g in s.otherGPUs { devices[g.id] = .init(utilization: g.loadPercent, vramPercent: g.vramPercent, temperature: g.temperature, powerWatts: g.powerWatts) }
        let m = s.base.memory
        let swap: Double? = (m?.swapTotal ?? 0) > 0 ? Double(m!.swapUsed) / Double(m!.swapTotal) * 100 : nil
        history.append(AIServerHistoryPoint(date: s.date, cpu: s.base.cpuTotal, ramPercent: m?.usedPercent, swapPercent: swap,
                                            rxBytesPerSecond: s.network.isEmpty ? nil : s.network.map(\.rxBytesPerSecond).reduce(0, +),
                                            txBytesPerSecond: s.network.isEmpty ? nil : s.network.map(\.txBytesPerSecond).reduce(0, +), cpuTemperature: s.cpuTemperature, devices: devices))
        if history.count > Self.maxHistory { history.removeFirst(history.count - Self.maxHistory) }
    }

    public func clearHistory() { history = [] }
}
