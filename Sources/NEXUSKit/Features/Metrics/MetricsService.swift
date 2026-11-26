import Foundation

/// Загрузка истории метрик с агента для экрана «Метрики».
@MainActor
public final class MetricsService: ObservableObject {
    public enum Phase: Equatable {
        case idle
        case loading
        case ready
        case noAgent
        case failed(String)
    }

    public enum Range: Equatable, Sendable {
        case preset(TimeInterval)
        case custom(Date, Date)
    }

    public struct SeriesResult: Equatable, Sendable {
        public var points: [AgentHistoryPoint]
        public var tier: String
        public var bucketMs: Int64
    }

    nonisolated public static let presets: [TimeInterval] = [300, 900, 3600, 6 * 3600, 12 * 3600, 24 * 3600, 7 * 86400, 30 * 86400]
    nonisolated public static let refreshChoices: [Int] = [0, 5, 10, 30, 60]

    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var available: [AgentMetricInfo] = []
    @Published public private(set) var data: [SeriesKey: SeriesResult] = [:]
    @Published public private(set) var errors: [SeriesKey: String] = [:]
    @Published public private(set) var lastLoaded: Date?
    @Published public private(set) var window: TimeSpan
    @Published public private(set) var range: Range = .preset(3600)
    /// Сдвиг окна назад от «сейчас» (только для фиксированных интервалов).
    @Published public private(set) var offset: TimeInterval = 0

    public let agent: AgentManager
    private var generation = 0
    private var loadTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var lastKeys: Set<SeriesKey> = []
    private var lastMaxPoints = 600
    private let clock: () -> Date

    public init(agent: AgentManager, clock: @escaping () -> Date = Date.init) {
        self.agent = agent
        self.clock = clock
        let now = clock()
        window = TimeSpan(from: now.addingTimeInterval(-3600), to: now)
    }

    public var isLive: Bool { if case .preset = range { return offset == 0 } else { return false } }

    private func computeWindow() -> TimeSpan {
        switch range {
        case .preset(let s):
            let to = clock().addingTimeInterval(-offset)
            return TimeSpan(from: to.addingTimeInterval(-s), to: to)
        case .custom(let a, let b):
            return TimeSpan(from: a, to: b)
        }
    }

    // MARK: Управление диапазоном

    public func setPreset(_ seconds: TimeInterval) {
        range = .preset(seconds)
        offset = 0
        window = computeWindow()
    }

    public func setCustom(from: Date, to: Date) {
        guard to.timeIntervalSince(from) >= 10 else { return }   // не короче 10 секунд
        range = .custom(from, to)
        window = computeWindow()
    }

    /// Масштабирование выделенной областью.
    public func zoom(to span: TimeSpan) { setCustom(from: span.from, to: span.to) }

    /// Сдвиг на долю окна: отрицательное — в прошлое.
    public func pan(fraction: Double) {
        let w = window
        let delta = w.duration * fraction
        switch range {
        case .preset:
            offset = max(0, offset - delta)
            window = computeWindow()
        case .custom(let a, let b):
            let now = clock()
            var shift = delta
            if b.addingTimeInterval(shift) > now { shift = now.timeIntervalSince(b) }
            range = .custom(a.addingTimeInterval(shift), b.addingTimeInterval(shift))
            window = computeWindow()
        }
    }

    /// Возврат к «последним N» с текущим масштабом.
    public func goLive() {
        let d = max(window.duration, 60)
        let preset = Self.presets.min { abs($0 - d) < abs($1 - d) } ?? 3600
        setPreset(preset)
    }

    // MARK: Загрузка

    public func reloadCatalog() async {
        guard let client = await agent.historyClient() else {
            phase = .noAgent
            available = []
            return
        }
        do {
            available = try await client.metrics()
        } catch {
            phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Загружает ряды для текущего окна. Новый вызов отменяет предыдущий.
    public func load(_ keys: Set<SeriesKey>, maxPoints: Int = 600) {
        lastKeys = keys
        lastMaxPoints = maxPoints
        generation += 1
        let gen = generation
        loadTask?.cancel()
        loadTask = Task { await self.performLoad(keys, maxPoints: maxPoints, generation: gen) }
    }

    /// Для проверок и повторной загрузки: дожидается завершения.
    public func loadAndWait(_ keys: Set<SeriesKey>, maxPoints: Int = 600) async {
        load(keys, maxPoints: maxPoints)
        await loadTask?.value
    }

    public func reload() { load(lastKeys, maxPoints: lastMaxPoints) }

    private func performLoad(_ keys: Set<SeriesKey>, maxPoints: Int, generation gen: Int) async {
        guard let client = await agent.historyClient() else {
            if gen == generation { phase = .noAgent }
            return
        }
        if case .preset = range { window = computeWindow() }
        let span = window
        if phase != .ready { phase = .loading }
        var results: [SeriesKey: SeriesResult] = [:]
        var failures: [SeriesKey: String] = [:]
        let list = Array(keys)
        // Не больше шести запросов одновременно: канал к серверу один.
        var index = 0
        while index < list.count {
            let chunk = list[index..<min(index + 6, list.count)]
            index += 6
            await withTaskGroup(of: (SeriesKey, Result<AgentHistory, Error>).self) { group in
                for k in chunk {
                    group.addTask {
                        do { return (k, .success(try await client.history(metric: k.name, label: k.label, from: span.from, to: span.to, maxPoints: maxPoints))) }
                        catch { return (k, .failure(error)) }
                    }
                }
                for await (k, r) in group {
                    switch r {
                    case .success(let h): results[k] = SeriesResult(points: h.points, tier: h.tier, bucketMs: h.bucketMs)
                    case .failure(let e): failures[k] = (e as? LocalizedError)?.errorDescription ?? e.localizedDescription
                    }
                }
            }
            if Task.isCancelled || gen != generation { return }
        }
        guard gen == generation, !Task.isCancelled else { return }
        data = results
        errors = failures
        lastLoaded = clock()
        if !list.isEmpty && results.isEmpty { phase = .failed(failures.values.first ?? "") } else { phase = .ready }
    }

    // MARK: Автообновление

    public func setAutoRefresh(seconds: Int) {
        refreshTask?.cancel()
        refreshTask = nil
        guard seconds > 0 else { return }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                // Окно «последние N» сдвигается вместе со временем; прошлое не перегружаем.
                if self.isLive { self.reload() }
            }
        }
    }

    public func stop() {
        refreshTask?.cancel(); refreshTask = nil
        loadTask?.cancel(); loadTask = nil
    }
}

/// Настройки экрана «Метрики», сохраняемые между запусками.
@MainActor
public final class MetricsStore: ObservableObject {
    public struct Persisted: Codable, Equatable {
        public var group: MetricGroup = .cpu
        public var presetSeconds: Double = 3600
        public var refreshSeconds: Int = 10
        public init() {}

        enum CodingKeys: String, CodingKey { case group, presetSeconds, refreshSeconds }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Persisted()
            group = (try? c.decodeIfPresent(MetricGroup.self, forKey: .group)) ?? d.group
            let p = try c.decodeIfPresent(Double.self, forKey: .presetSeconds) ?? d.presetSeconds
            presetSeconds = MetricsService.presets.contains(p) ? p : d.presetSeconds
            let r = try c.decodeIfPresent(Int.self, forKey: .refreshSeconds) ?? d.refreshSeconds
            refreshSeconds = MetricsService.refreshChoices.contains(r) ? r : d.refreshSeconds
        }
    }

    @Published public var settings: Persisted { didSet { save() } }
    private let store: JSONFileStore<Persisted>

    public init(store: JSONFileStore<Persisted>? = nil) {
        let s = store ?? JSONFileStore<Persisted>(fileName: "metrics.json")
        self.store = s
        settings = s.loadOrNil() ?? Persisted()
    }

    private func save() {
        do { try store.save(settings) } catch { Log.storage.error("\(error.localizedDescription, privacy: .public)") }
    }
}
