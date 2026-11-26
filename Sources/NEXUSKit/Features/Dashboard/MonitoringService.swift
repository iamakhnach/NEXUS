import Foundation

/// Что нужно сервису мониторинга от соединения. Реализует `ServerConnection`;
/// в проверках подставляется исполнитель на фикстурах.
@MainActor
public protocol RemoteExecutor: AnyObject {
    var isReadyForCommands: Bool { get }
    func exec(_ command: String, timeout: TimeInterval) async throws -> ExecResult
    /// Команда с данными в stdin (загрузка файла).
    func exec(_ command: String, input: Data?, timeout: TimeInterval) async throws -> ExecResult
    /// Долгоживущий процесс с постоянными stdin/stdout (диалог с агентом).
    func openStream(_ command: String) async throws -> AgentTransport
}

extension RemoteExecutor {
    public func exec(_ command: String, input: Data?, timeout: TimeInterval) async throws -> ExecResult {
        guard input == nil else { throw SSHError.failed("передача данных не поддерживается") }
        return try await exec(command, timeout: timeout)
    }

    public func openStream(_ command: String) async throws -> AgentTransport {
        throw SSHError.failed("потоковый режим не поддерживается")
    }
}

extension ServerConnection: RemoteExecutor {
    public var isReadyForCommands: Bool { state == .connected }
}

/// Опрос метрик сервера через SSH для Dashboard (до появления агента, этап 4).
/// Опрос идёт только пока экран открыт: скрытый раздел не нагружает сервер и сеть.
@MainActor
public final class MonitoringService: ObservableObject {
    public enum Phase: Equatable {
        case idle
        case loading
        case running
        case unsupported(String)
        case failed(String)
    }

    nonisolated public static let maxHistory = 300
    nonisolated public static let intervals: [Double] = [1, 2, 5, 10, 30]

    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var info: SystemInfo?
    @Published public private(set) var snapshot: MetricSnapshot?
    @Published public private(set) var history: [HistoryPoint] = []
    @Published public private(set) var lastUpdate: Date?
    @Published public private(set) var isStale = false
    @Published public private(set) var lastError: String?
    @Published public private(set) var dataSource: DataSource = .ssh

    public enum DataSource: Equatable {
        case ssh                 // опрос скриптом через SSH
        case agent(String)       // живой поток от агента (версия)
    }

    private let executor: RemoteExecutor
    private let agent: AgentManager?
    private var task: Task<Void, Never>?
    private var previous: RawSample?
    private var interval: Double = 2
    private var tickCount = 0
    private var failures = 0
    private var lastProcesses: (cpu: [ProcessEntry]?, mem: [ProcessEntry]?) = (nil, nil)

    public init(executor: RemoteExecutor, agent: AgentManager? = nil) {
        self.executor = executor
        self.agent = agent
    }

    public var isPolling: Bool { task != nil }

    // MARK: Управление

    public func start(interval: Double) {
        self.interval = max(1, interval)
        guard task == nil else { return }
        if phase == .idle || isUnsupportedOrFailed { phase = snapshot == nil ? .loading : .running }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let started = Date()
                await self.cycle()
                if case .unsupported = self.phase { self.task = nil; return }
                let wait = max(0.2, self.interval - Date().timeIntervalSince(started))
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
    }

    public func setInterval(_ seconds: Double) { interval = max(1, seconds) }

    public func stop() {
        task?.cancel()
        task = nil
        if let agent {
            Task { if let c = await agent.liveClient() { _ = try? await c.raw("unsubscribe") } }
        }
    }

    private var isUnsupportedOrFailed: Bool {
        if case .unsupported = phase { return true }
        if case .failed = phase { return true }
        return false
    }

    // MARK: Источники данных

    /// Один цикл: если есть работающий агент — слушаем его поток, иначе опрашиваем скриптом.
    private func cycle() async {
        if let agent {
            if agent.needsCheck { await agent.refresh() }
            if let client = await agent.liveClient() {
                await runAgentSession(client, agent: agent)
                return
            }
        }
        dataSource = .ssh
        await tick()
    }

    private func runAgentSession(_ client: AgentClient, agent: AgentManager) async {
        do {
            if info == nil { info = try await client.info() }
            guard info?.isLinux == true else { phase = .unsupported(info?.os ?? "?"); return }
            dataSource = .agent(agent.installedVersion ?? "")
            await seedHistory(client)
            let stream = try await client.subscribe(intervalMs: 1000)
            for await event in stream {
                if Task.isCancelled { return }
                apply(event)
            }
            if !Task.isCancelled {
                // Поток закончился сам: соединение или агент пропали.
                isStale = snapshot != nil
                lastError = L10n.t("agent.error.connectionLost")
                agent.streamEnded()
            }
        } catch is CancellationError {
        } catch {
            isStale = snapshot != nil
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if snapshot == nil { phase = .failed(lastError ?? "") }
            agent.streamEnded()
        }
    }

    private func apply(_ event: AgentSampleEvent) {
        var snap = event.snapshot
        snap.interfaces = info?.interfaces
        snapshot = snap
        history.append(MetricsComputer.historyPoint(snap))
        if history.count > Self.maxHistory { history.removeFirst(history.count - Self.maxHistory) }
        lastUpdate = snap.timestamp
        isStale = false
        lastError = nil
        phase = .running
    }

    /// Подставляет в графики последние минуты истории, накопленной агентом на сервере.
    private func seedHistory(_ client: AgentClient) async {
        guard history.isEmpty else { return }
        let to = Date(), from = to.addingTimeInterval(-300)
        var byTime: [Int64: HistoryPoint] = [:]
        func load(_ metric: String, label: String = "", _ set: (inout HistoryPoint, Double) -> Void) async {
            guard let h = try? await client.history(metric: metric, label: label, from: from, to: to, maxPoints: 150) else { return }
            for p in h.points {
                var hp = byTime[p.t] ?? HistoryPoint(date: Date(timeIntervalSince1970: Double(p.t) / 1000))
                set(&hp, p.v)
                byTime[p.t] = hp
            }
        }
        await load("cpu.usage") { $0.cpu = $1 }
        await load("mem.usedPct") { $0.memory = $1 }
        await load("net.rx") { $0.rx = $1 }
        await load("net.tx") { $0.tx = $1 }
        await load("disk.read") { $0.diskRead = $1 }
        await load("disk.write") { $0.diskWrite = $1 }
        await load("gpu.util", label: "0") { $0.gpu = $1 }
        await load("temp.cpu") { $0.cpuTemp = $1 }
        history = byTime.sorted { $0.key < $1.key }.map(\.value)
    }

    // MARK: Опрос

    private func fetchStaticInfo() async throws -> SystemInfo {
        let r = try await executor.exec(MetricsScript.remoteCommand(for: MetricsScript.staticScript()), timeout: 25)
        guard r.succeeded || !r.stdout.isEmpty else {
            throw SSHError.failed(Sanitize.text(r.stderr, maxLength: 200))
        }
        return MetricsParser.parseStatic(r.stdoutString)
    }

    private func fetchSample(_ options: MetricsScript.Options) async throws -> RawSample {
        let r = try await executor.exec(MetricsScript.remoteCommand(for: MetricsScript.sampleScript(options)),
                                          timeout: 25)
        return MetricsParser.parseSample(r.stdoutString, at: Date())
    }

    private func tick() async {
        guard executor.isReadyForCommands else {
            isStale = snapshot != nil
            previous = nil
            return
        }
        do {
            if info == nil {
                let i = try await fetchStaticInfo()
                guard i.isLinux else {
                    info = i
                    phase = .unsupported(i.os)
                    return
                }
                info = i
            }
            tickCount += 1
            let processEvery = interval < 2 ? 3 : 1
            let withProcesses = (tickCount - 1) % processEvery == 0
            let raw = try await fetchSample(.init(includeProcesses: withProcesses))
            guard raw.complete || raw.cpuTotal != nil || raw.memory != nil else {
                throw SSHError.failed(L10n.t("dashboard.error.incomplete"))
            }
            var snap = MetricsComputer.snapshot(previous: previous, current: raw)
            if withProcesses { lastProcesses = (snap.topCPU, snap.topMemory) }
            else { snap.topCPU = lastProcesses.cpu; snap.topMemory = lastProcesses.mem }
            snap.interfaces = info?.interfaces
            previous = raw
            snapshot = snap
            history.append(MetricsComputer.historyPoint(snap))
            if history.count > Self.maxHistory { history.removeFirst(history.count - Self.maxHistory) }
            lastUpdate = snap.timestamp
            isStale = false
            lastError = nil
            failures = 0
            phase = .running
        } catch is CancellationError {
        } catch let e as SSHError where e == .notConnected {
            isStale = snapshot != nil
        } catch {
            failures += 1
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            isStale = snapshot != nil
            if snapshot == nil { phase = .failed(lastError ?? "") }
        }
    }

    // MARK: Полный снимок для отчёта

    /// Свежие данные для диагностического отчёта: с процессами и интерфейсами.
    public func collectForReport() async throws -> (SystemInfo, MetricSnapshot) {
        guard executor.isReadyForCommands else { throw SSHError.notConnected }
        // Агент считает скорости непрерывно: свежий снимок готов сразу, без ожидания второго замера.
        if case .agent = dataSource, let info, let snap = snapshot, Date().timeIntervalSince(snap.timestamp) < 15 {
            return (info, snap)
        }
        let i: SystemInfo
        if let known = info { i = known } else { i = try await fetchStaticInfo(); info = i }
        guard i.isLinux else { throw SSHError.failed(L10n.t("dashboard.unsupported.message", i.os)) }
        let opts = MetricsScript.Options(includeProcesses: true, includeInterfaces: true)
        let first = try await fetchSample(opts)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let second = try await fetchSample(opts)
        var snap = MetricsComputer.snapshot(previous: first, current: second)
        snap.interfaces = second.interfaces ?? i.interfaces
        return (i, snap)
    }
}
