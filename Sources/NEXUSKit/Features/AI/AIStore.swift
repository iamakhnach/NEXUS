import Foundation
import Combine

/// Точка графика: показатели в момент опроса.
public struct AIHistoryPoint: Identifiable, Equatable, Sendable {
    public var date: Date
    public var cpu: Double?
    public var gpu: Double?
    public var ramPercent: Double?
    public var vramPercent: Double?
    public var gpuTemperature: Double?
    public var id: Date { date }
}

/// Сохраняемые данные раздела для одного сервера: профили, выбранный профиль, настройки обновления и результаты тестов.
struct AIPersisted: Codable {
    var profiles: [AIModelProfile]
    var selectedID: String
    var autoRefresh: Bool
    var interval: Double
    var benchmarks: [AIBenchmarkResult]
}

/// Управление локальной моделью на сервере и её диагностика. Всё идёт через общий `AdminRunner` (SSH-мастер приложения):
/// ни одно действие не блокирует интерфейс, а данные мониторинга собираются одним запросом.
@MainActor
public final class AIStore: ObservableObject {
    public enum Phase: Equatable {
        case idle, checking, starting, stopping, restarting
        public var title: String {
            switch self {
            case .idle: return ""
            case .checking: return L10n.t("ai.phase.checking")
            case .starting: return L10n.t("ai.phase.starting")
            case .stopping: return L10n.t("ai.phase.stopping")
            case .restarting: return L10n.t("ai.phase.restarting")
            }
        }
    }

    // Профили и настройки.
    @Published public private(set) var profiles: [AIModelProfile]
    @Published public var selectedID: String { didSet { if oldValue != selectedID { reset(); persist() } } }
    @Published public var autoRefresh = true { didSet { persist(); restartLoop() } }
    @Published public var interval: Double = 3 { didSet { persist(); restartLoop() } }
    public static let intervals: [Double] = [2, 3, 5, 10, 30, 60]

    // Состояние.
    @Published public private(set) var state: AIModelState = .stopped
    @Published public private(set) var snapshot: AISnapshot?
    @Published public private(set) var lastUpdate: Date?
    @Published public private(set) var connectionIssue: String?
    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var preflight: [AIPreflightCheck] = []
    @Published public private(set) var startLog: [String] = []
    @Published public private(set) var cpuInfo: AIParser.CPUInfo?
    @Published public private(set) var history: [AIHistoryPoint] = []
    @Published public var notice: String?
    /// Остановка не завершилась за отведённое время: интерфейс предлагает принудительное завершение.
    @Published public var offerForceStop = false

    // API, журнал, процессы, устройства.
    @Published public private(set) var health: AIParser.HealthReport?
    @Published public private(set) var testResult: AITestResult?
    @Published public private(set) var heavyBusy: String?
    @Published public private(set) var logLines: [AIParser.LogLine] = []
    @Published public private(set) var logLoading = false
    @Published public private(set) var processes: [AIParser.AIProcessRow] = []
    @Published public private(set) var threads: [AIParser.ThreadRow] = []
    @Published public private(set) var devices: AIParser.DevicesReport?
    @Published public private(set) var catalogResults: [String: AICatalogResult] = [:]

    // Тесты производительности.
    @Published public private(set) var benchmarks: [AIBenchmarkResult]
    @Published public private(set) var benchStatus: String?
    @Published public private(set) var benchRunning = false

    public let connection: ServerConnection
    let runner: AdminRunner
    let privileged: PrivilegedExecutor
    private let persistence: JSONFileStore<AIPersisted>
    private var loop: Task<Void, Never>?
    private var inFlight = false
    private var running = false
    private var startingSince: Date?
    private var lastStartError: String?
    private var heavyAt: [String: Date] = [:]
    private var benchCancelled = false
    private var staticLoaded = false

    public init(runner: AdminRunner, privileged: PrivilegedExecutor, connection: ServerConnection) {
        self.runner = runner; self.privileged = privileged; self.connection = connection
        let store = JSONFileStore<AIPersisted>(fileName: "ai-\(connection.id.uuidString.lowercased()).json")
        persistence = store
        if let p = store.loadOrNil(), !p.profiles.isEmpty {
            profiles = p.profiles
            selectedID = p.profiles.contains { $0.id == p.selectedID } ? p.selectedID : p.profiles[0].id
            autoRefresh = p.autoRefresh
            interval = AIStore.intervals.contains(p.interval) ? p.interval : 3
            benchmarks = p.benchmarks
        } else {
            let d = AIModelProfile(host: connection.profile.host)
            profiles = [d]; selectedID = d.id; benchmarks = []
        }
    }

    public var profile: AIModelProfile { profiles.first { $0.id == selectedID } ?? profiles[0] }
    public var isBusy: Bool { phase != .idle || benchRunning }

    private func persist() {
        try? persistence.save(AIPersisted(profiles: profiles, selectedID: selectedID, autoRefresh: autoRefresh, interval: interval, benchmarks: benchmarks))
    }

    private func reset() {
        state = .stopped; snapshot = nil; health = nil; testResult = nil; preflight = []; startLog = []; logLines = []; processes = []; threads = []
        history = []; startingSince = nil; lastStartError = nil; connectionIssue = nil; staticLoaded = false
        restartLoop()
    }

    // MARK: Профили

    @discardableResult
    public func saveProfile(_ p: AIModelProfile) -> String? {
        if let e = p.validationError { return e }
        if let other = profiles.first(where: { $0.id != p.id && $0.port == p.port && $0.host == p.host }) { return L10n.t("ai.profile.error.portUsed", other.name) }
        if let i = profiles.firstIndex(where: { $0.id == p.id }) { profiles[i] = p } else { profiles.append(p) }
        persist()
        return nil
    }

    public func deleteProfile(_ id: String) {
        guard profiles.count > 1, !isBusy else { return }
        profiles.removeAll { $0.id == id }
        if selectedID == id { selectedID = profiles[0].id }
        persist()
    }

    public func newProfileID() -> String {
        var i = 2
        while profiles.contains(where: { $0.id == "model-\(i)" }) { i += 1 }
        return "model-\(i)"
    }

    // MARK: Опрос

    /// Опрос идёт только пока раздел открыт и автообновление включено.
    public func start() {
        running = true
        restartLoop()
    }

    public func stop() {
        running = false
        loop?.cancel(); loop = nil
    }

    private func restartLoop() {
        loop?.cancel(); loop = nil
        guard running else { return }
        loop = Task { [weak self] in
            guard let self else { return }
            await self.refreshOnce(includeStatic: !self.staticLoaded)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(self.interval * 1_000_000_000))
                if Task.isCancelled { return }
                if self.autoRefresh, self.phase == .idle, !self.benchRunning { await self.refreshOnce() }
            }
        }
    }

    /// Один запрос: процесс, API, CPU по ядрам, RAM, нагрузка, GPU. Параллельные опросы не запускаются.
    @discardableResult
    public func refreshOnce(includeStatic: Bool = false, gap: Double = 1) async -> AISnapshot? {
        guard !inFlight else { return snapshot }
        guard connection.state == .connected else {
            connectionIssue = L10n.t("ai.connection.lost", lastUpdate.map { Fmt.dateTime($0) } ?? "—")
            return snapshot
        }
        inFlight = true
        defer { inFlight = false }
        let p = profile
        do {
            let r = try await runner.run(AIScripts.snapshot(p, gapSeconds: gap, includeStatic: includeStatic), timeout: 25)
            guard var s = AIParser.parseSnapshot(r.stdout) else { throw AdminError.failed(r.message) }
            if includeStatic {
                cpuInfo = AIParser.parseLscpu(Sections.parse(r.stdout)["lscpu"])
                staticLoaded = true
            }
            if p.id != profile.id { return nil }   // профиль сменили во время запроса
            s.date = Date()
            snapshot = s
            lastUpdate = s.date
            connectionIssue = nil
            let isStale = AIParser.isStale(r.stdout)
            state = resolve(s, stale: isStale, profile: p)
            appendHistory(s)
            return s
        } catch is CancellationError {
            return snapshot
        } catch {
            connectionIssue = L10n.t("ai.connection.error", (error as? LocalizedError)?.errorDescription ?? error.localizedDescription, lastUpdate.map { Fmt.dateTime($0) } ?? "—")
            return snapshot
        }
    }

    private func appendHistory(_ s: AISnapshot) {
        let g = s.gpus.first
        history.append(AIHistoryPoint(date: s.date, cpu: s.cpuTotal, gpu: g?.loadPercent, ramPercent: s.memory?.usedPercent, vramPercent: g?.memoryPercent, gpuTemperature: g?.temperature))
        if history.count > 3600 { history.removeFirst(history.count - 3600) }
    }

    /// Состояние модели по снимку: «Работает» — процесс жив и API отвечает; «Запускается» — процесс жив, но API ещё грузит модель;
    /// «Ошибка» — процесс исчез без команды остановки или API не отвечает дольше времени ожидания.
    func resolve(_ s: AISnapshot, stale: Bool, profile p: AIModelProfile) -> AIModelState {
        if let pid = s.process?.pid {
            switch s.health {
            case .ok, .unauthorized: startingSince = nil; lastStartError = nil; return .running
            case .loading, .unreachable, .error:
                let age = startingSince.map { Date().timeIntervalSince($0) } ?? Double(s.process?.uptimeSeconds ?? 0)
                if age < Double(p.startTimeoutSeconds) { return .starting }
                _ = pid
                return .error(L10n.t("ai.error.apiSilent", p.startTimeoutSeconds))
            }
        }
        if let ext = s.externalPID { return .external(pid: ext) }
        if stale || s.managedPID != nil {
            return .error(L10n.t("ai.error.crashed") + (s.logTail.last.map { "\n" + $0 } ?? ""))
        }
        if let e = lastStartError { return .error(e) }
        return .stopped
    }

    // MARK: Запуск

    private func fail(_ message: String, log: [String] = []) {
        lastStartError = message
        startLog = log
        state = .error(message)
        phase = .idle
        notice = message
    }

    /// Запуск: проверки → запуск в отдельной сессии → ожидание готовности API → результат.
    public func startModel(override: AIModelProfile? = nil) async -> Bool {
        guard phase == .idle else { return false }
        let p = override ?? profile
        guard connection.state == .connected else { notice = L10n.t("ai.error.notConnected"); return false }
        if let e = p.validationError { notice = e; return false }
        lastStartError = nil; startLog = []; offerForceStop = false

        // 1–5. Проверки.
        phase = .checking
        do {
            let r = try await runner.run(AIScripts.preflight(p), timeout: 30)
            preflight = AIParser.adjustForGPULayers(AIParser.parsePreflight(r.stdout), gpuLayers: p.gpuLayers)
        } catch { fail((error as? LocalizedError)?.errorDescription ?? error.localizedDescription); return false }
        if let bad = preflight.first(where: { $0.status == .fail }) { fail(bad.message); return false }

        // 6. Запуск.
        phase = .starting
        startingSince = Date()
        do {
            let r = try await runner.run(AIScripts.start(p), timeout: 40)
            switch AIParser.parseStart(r.stdout, exitCode: r.exitCode) {
            case .started: break
            case .failed(let code, let detail, let log): fail(AIParser.startErrorMessage(code: code, detail: detail), log: log); return false
            }
        } catch { fail((error as? LocalizedError)?.errorDescription ?? error.localizedDescription); return false }

        // 7. Ожидание готовности API: процесс жив, /health возвращает 200.
        let deadline = Date().addingTimeInterval(Double(p.startTimeoutSeconds))
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled { phase = .idle; return false }
            guard let s = await refreshOnce(gap: 0.3) else { continue }
            if s.health == .ok { phase = .idle; notice = L10n.t("ai.start.ready", p.name); return true }
            if s.process == nil {
                let tail = s.logTail.isEmpty ? await recentLog(p) : s.logTail
                fail(L10n.t("ai.start.error.exited"), log: tail)
                return false
            }
        }
        // Процесс жив, но API не ответил вовремя: не убиваем, объясняем.
        phase = .idle
        let tail = await recentLog(p)
        startLog = tail
        lastStartError = L10n.t("ai.start.timeout", p.startTimeoutSeconds)
        state = .error(lastStartError ?? "")
        notice = lastStartError
        return false
    }

    private func recentLog(_ p: AIModelProfile) async -> [String] {
        guard let r = try? await runner.run(AIScripts.logs(p, lines: 15), timeout: 15) else { return [] }
        return r.stdout.split(separator: "\n").map { AIRedactor.clean(String($0), maxLength: 300) }
    }

    // MARK: Остановка

    /// Остановка: SIGTERM управляемому процессу, ожидание, при таймауте — предложение принудительного завершения.
    @discardableResult
    public func stopModel(restartAfter: Bool = false) async -> Bool {
        guard phase == .idle || phase == .restarting else { return false }
        let p = profile
        if phase == .idle { phase = .stopping }
        offerForceStop = false
        do {
            let r = try await runner.run(AIScripts.stop(p, force: false), timeout: 20)
            switch AIParser.parseStop(r.stdout) {
            case .none: notice = L10n.t("ai.stop.notRunning"); phase = .idle; await refreshOnce(gap: 0.3); return true
            case .foreign(let pid): notice = L10n.t("ai.stop.foreign", pid); phase = .idle; await refreshOnce(gap: 0.3); return true
            case .gone: break
            case .failed: notice = L10n.t("ai.stop.failed"); phase = .idle; return false
            case .sent: break
            }
        } catch { notice = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription; phase = .idle; return false }
        return await waitUntilStopped(p, seconds: p.stopTimeoutSeconds, allowForce: true)
    }

    private func waitUntilStopped(_ p: AIModelProfile, seconds: Int, allowForce: Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(seconds))
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let s = await refreshOnce(gap: 0.2) else { continue }
            if s.process == nil && s.externalPID == nil && s.managedPID == nil {
                _ = try? await runner.run(AIScripts.release(p), timeout: 15)
                state = .stopped; lastStartError = nil; startingSince = nil
                if phase == .stopping { phase = .idle; notice = L10n.t("ai.stop.done") }
                return true
            }
            if s.process == nil, s.managedPID != nil {   // процесс исчез: запись PID устарела
                _ = try? await runner.run(AIScripts.release(p), timeout: 15)
                state = .stopped
                if phase == .stopping { phase = .idle; notice = L10n.t("ai.stop.done") }
                return true
            }
        }
        if allowForce { offerForceStop = true }
        if phase == .stopping { phase = .idle }
        notice = L10n.t("ai.stop.timeout", seconds)
        return false
    }

    /// Принудительное завершение (SIGKILL) — только после явного подтверждения пользователя и только управляемого процесса.
    public func forceStop() async {
        guard phase == .idle else { return }
        phase = .stopping
        offerForceStop = false
        let p = profile
        if let r = try? await runner.run(AIScripts.stop(p, force: true), timeout: 20), case .failed = AIParser.parseStop(r.stdout) {
            notice = L10n.t("ai.stop.failed"); phase = .idle; return
        }
        _ = await waitUntilStopped(p, seconds: 15, allowForce: false)
        if phase == .stopping { phase = .idle }
    }

    /// Перезапуск: остановка (с ожиданием) и новый запуск с сохранённым профилем.
    public func restartModel() async {
        guard phase == .idle else { return }
        phase = .restarting
        let stopped = await stopModel(restartAfter: true)
        guard stopped else { phase = .idle; return }
        phase = .idle
        _ = await startModel()
    }

    public func adoptExternal() async {
        guard phase == .idle else { return }
        if let r = try? await runner.run(AIScripts.adopt(profile), timeout: 15), r.stdout.contains("OK|") {
            notice = L10n.t("ai.adopt.done")
        } else { notice = L10n.t("ai.adopt.none") }
        await refreshOnce(gap: 0.3)
    }

    public func createKey() async {
        do {
            let r = try await runner.run(AIScripts.createKey(profile), timeout: 15)
            notice = r.stdout.contains("CREATED") ? L10n.t("ai.key.created") : (r.stdout.contains("EXISTS") ? L10n.t("ai.key.exists") : L10n.t("ai.key.failed"))
        } catch { notice = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
    }

    public func runPreflight() async {
        guard phase == .idle else { return }
        phase = .checking
        defer { phase = .idle }
        if let r = try? await runner.run(AIScripts.preflight(profile), timeout: 30) {
            preflight = AIParser.adjustForGPULayers(AIParser.parsePreflight(r.stdout), gpuLayers: profile.gpuLayers)
        }
    }

    // MARK: Журнал

    public func loadLogs(lines: Int, previous: Bool = false) async {
        guard !logLoading else { return }
        logLoading = true
        defer { logLoading = false }
        guard connection.state == .connected else { return }
        if let r = try? await runner.run(AIScripts.logs(profile, lines: lines, previous: previous), timeout: 20) {
            let parsed = AIParser.parseLog(r.stdout)
            logLines = parsed.last?.text.isEmpty == true ? Array(parsed.dropLast()) : parsed
        }
    }

    // MARK: Тяжёлые запросы (по запросу пользователя, не чаще раза в несколько секунд)

    private func guardHeavy(_ key: String, minInterval: TimeInterval = 4) -> Bool {
        if heavyBusy != nil { return false }
        if let t = heavyAt[key], Date().timeIntervalSince(t) < minInterval { return false }
        heavyAt[key] = Date()
        return true
    }

    public func checkAPI() async {
        guard guardHeavy("health", minInterval: 2) else { return }
        heavyBusy = L10n.t("ai.api.checking")
        defer { heavyBusy = nil }
        if let r = try? await runner.run(AIScripts.health(profile), timeout: 25) { health = AIParser.parseHealth(r.stdout) }
    }

    /// Тест генерации: один запрос в /v1/chat/completions. Одновременно выполняется не более одного тяжёлого запроса.
    @discardableResult
    public func runGenerationTest(prompt: String, maxTokens: Int) async -> AITestResult? {
        guard guardHeavy("chat", minInterval: 1) else { notice = L10n.t("ai.heavy.busy"); return nil }
        heavyBusy = L10n.t("ai.test.running")
        defer { heavyBusy = nil }
        do {
            let body = try AIParser.chatRequestBody(prompt: prompt, maxTokens: maxTokens)
            let r = try await runner.run(AIScripts.chat(profile, requestBody: body, timeoutSeconds: 300), timeout: 330)
            let result = AIParser.parseChat(r.stdout) ?? AITestResult(ok: false, httpCode: 0, totalSeconds: 0, error: r.message)
            testResult = result
            return result
        } catch {
            let result = AITestResult(ok: false, httpCode: 0, totalSeconds: 0, error: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            testResult = result
            return result
        }
    }

    public func loadProcesses() async {
        guard guardHeavy("procs", minInterval: 3) else { return }
        heavyBusy = L10n.t("ai.procs.loading")
        defer { heavyBusy = nil }
        let extra = [(profile.binaryPath as NSString).lastPathComponent, (profile.cliPath as NSString).lastPathComponent]
        if let r = try? await runner.run(AIScripts.aiProcesses(extraNames: extra), timeout: 25), let rows = AIParser.parseAIProcesses(r.stdout) { processes = rows }
    }

    public func loadThreads(pid: Int) async {
        guard guardHeavy("threads", minInterval: 2) else { return }
        heavyBusy = L10n.t("ai.threads.loading")
        defer { heavyBusy = nil }
        if let r = try? await runner.run(AIScripts.threads(pid: pid), timeout: 20), let t = AIParser.parseThreads(r.stdout) { threads = t }
    }

    public func loadDevices() async {
        guard guardHeavy("devices", minInterval: 5) else { return }
        heavyBusy = L10n.t("ai.devices.loading")
        defer { heavyBusy = nil }
        if let r = try? await runner.run(AIScripts.devices(profile), timeout: 90) { devices = AIParser.parseDevices(r.stdout) }
    }

    // MARK: Каталог команд

    public func runCatalog(_ c: AICatalogCommand) async {
        guard catalogResults[c.id]?.running != true else { return }
        catalogResults[c.id] = AICatalogResult(running: true, output: "", exitCode: nil, date: Date())
        do {
            let out: AdminOutput
            if c.sudo {
                out = try await privileged.runAndWait(title: L10n.t("ai.catalog.sudo", c.title), script: c.command)
            } else {
                out = try await runner.run(c.command, timeout: 60)
            }
            let text = (out.stdout + (out.stderr.isEmpty ? "" : (out.stdout.isEmpty || out.stdout.hasSuffix("\n") ? "" : "\n") + out.stderr))
            catalogResults[c.id] = AICatalogResult(running: false, output: AIRedactor.clean(text, maxLength: 60_000), exitCode: Int(out.exitCode), date: Date(),
                                                   hint: out.exitCode == 127 ? L10n.t("ai.catalog.notInstalled") : nil)
        } catch {
            catalogResults[c.id] = AICatalogResult(running: false, output: "", exitCode: nil, date: Date(), error: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    // MARK: Тесты производительности

    public func deleteBenchmarks(_ ids: Set<UUID>) {
        benchmarks.removeAll { ids.contains($0.id) }
        persist()
    }

    public func addNote(_ id: UUID, note: String) {
        guard let i = benchmarks.firstIndex(where: { $0.id == id }) else { return }
        benchmarks[i].note = String(note.prefix(200))
        persist()
    }

    public func cancelBenchmark() { benchCancelled = true }

    /// Один тест текущей работающей конфигурации: промпт ≈ `promptTokens`, генерация до `generateTokens`.
    /// Пока идёт запрос, раз в секунду снимаются показатели: берутся пики VRAM, RAM и температуры.
    @discardableResult
    public func runBenchmark(promptTokens: Int, generateTokens: Int, note: String = "", using p: AIModelProfile? = nil) async -> AIBenchmarkResult? {
        let prof = p ?? profile
        guard let result = await benchmarkOnce(prof, promptTokens: promptTokens, generateTokens: generateTokens, note: note) else { return nil }
        benchmarks.insert(result, at: 0)
        persist()
        return result
    }

    private func benchmarkOnce(_ prof: AIModelProfile, promptTokens: Int, generateTokens: Int, note: String) async -> AIBenchmarkResult? {
        guard !benchRunning else { return nil }
        guard state == .running else { notice = L10n.t("ai.bench.needRunning"); return nil }
        benchRunning = true
        benchStatus = L10n.t("ai.bench.running")
        defer { benchRunning = false; benchStatus = nil }
        var peaks = AIBenchmark.Peaks()
        if let s = snapshot { peaks.add(s) }
        let sampler = Task { [weak self] in
            while !Task.isCancelled {
                if let s = await self?.refreshOnce(gap: 0.4) { peaks.add(s) }
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
        }
        defer { sampler.cancel() }
        do {
            let prompt = AIBenchmark.prompt(approxTokens: promptTokens) + "\nThen write a long story."
            let body = try AIParser.chatRequestBody(prompt: prompt, maxTokens: generateTokens, temperature: 0)
            let r = try await runner.run(AIScripts.chat(prof, requestBody: body, timeoutSeconds: 900), timeout: 930)
            let resp = AIParser.parseChat(r.stdout) ?? AITestResult(ok: false, httpCode: 0, totalSeconds: 0, error: r.message)
            sampler.cancel()
            if let s = await refreshOnce(gap: 0.3) { peaks.add(s) }
            return AIBenchmark.result(profile: prof, response: resp, rawTimings: AIBenchmark.timings(r.stdout), peaks: peaks, note: note)
        } catch {
            var r = AIBenchmarkResult(profileName: prof.name, parameters: prof.benchmarkParameters, note: note, ok: false)
            r.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return r
        }
    }

    /// Перебор значений одного параметра: для каждого значения модель ЯВНО перезапускается с изменённым профилем,
    /// выполняется тест и сохраняется результат. Сохранённый профиль не меняется. В конце, если модель работала до теста,
    /// она перезапускается с исходными параметрами. Тяжёлые тесты идут строго по одному.
    public func runSweep(flag: String, values: [String], promptTokens: Int, generateTokens: Int) async {
        guard !isBusy, state == .running || state == .stopped else { return }
        let base = profile
        let wasRunning = state == .running
        benchCancelled = false
        benchRunning = true
        defer { benchRunning = false; benchStatus = nil }
        for (i, v) in values.enumerated() {
            if benchCancelled { break }
            guard let variant = base.with(flag: flag, value: v) else {
                var r = AIBenchmarkResult(profileName: base.name, parameters: base.benchmarkParameters.merging([flag: v]) { $1 }, note: L10n.t("ai.bench.sweep.note", flag, v), ok: false)
                r.error = L10n.t("ai.bench.sweep.invalid", flag, v)
                benchmarks.insert(r, at: 0)
                continue
            }
            benchStatus = L10n.t("ai.bench.sweep.step", i + 1, values.count, flag, v)
            benchRunning = false
            // Явный перезапуск с параметрами варианта.
            if state != .stopped { _ = await stopModel(); if state != .stopped { break } }
            let ok = await startModel(override: variant)
            benchRunning = true
            var result: AIBenchmarkResult?
            if ok {
                benchRunning = false
                result = await benchmarkOnce(variant, promptTokens: promptTokens, generateTokens: generateTokens, note: L10n.t("ai.bench.sweep.note", flag, v))
                benchRunning = true
            } else {
                var r = AIBenchmarkResult(profileName: variant.name, parameters: variant.benchmarkParameters, note: L10n.t("ai.bench.sweep.note", flag, v), ok: false)
                r.error = lastStartError ?? L10n.t("ai.error.crashed")
                result = r
            }
            if let result { benchmarks.insert(result, at: 0) }
            persist()
        }
        // Возвращаем исходное состояние.
        benchRunning = false
        benchStatus = L10n.t("ai.bench.sweep.restore")
        if state != .stopped { _ = await stopModel() }
        if wasRunning { _ = await startModel(override: base) }
        benchStatus = nil
        persist()
        notice = benchCancelled ? L10n.t("ai.bench.sweep.cancelled") : L10n.t("ai.bench.sweep.done")
    }
}

// MARK: - Каталог команд

public struct AICatalogResult: Equatable, Sendable {
    public var running: Bool
    public var output: String
    public var exitCode: Int?
    public var date: Date
    public var error: String?
    public var hint: String?

    public init(running: Bool, output: String, exitCode: Int?, date: Date, error: String? = nil, hint: String? = nil) {
        self.running = running; self.output = output; self.exitCode = exitCode; self.date = date; self.error = error; self.hint = hint
    }
}

public struct AICatalogCommand: Identifiable, Equatable, Sendable {
    public enum Group: String, CaseIterable, Sendable { case llama, gpu, cpu, ram, disks, build }
    public var id: String
    public var group: Group
    public var title: String
    public var description: String
    /// Точный текст команды: он же показывается пользователю и копируется.
    public var command: String
    /// Интерактивная или бесконечная команда: открывается в терминале, а не в окне результата.
    public var interactive: Bool
    public var sudo: Bool
}

public enum AICatalog {
    /// Каталог для профиля: пути и порт подставляются из настроек и экранируются.
    public static func commands(for p: AIModelProfile) -> [AICatalogCommand] {
        func c(_ id: String, _ g: AICatalogCommand.Group, _ cmd: String, interactive: Bool = false, sudo: Bool = false) -> AICatalogCommand {
            AICatalogCommand(id: id, group: g, title: L10n.t("ai.catalog.\(id).title"), description: L10n.t("ai.catalog.\(id).desc"), command: cmd, interactive: interactive, sudo: sudo)
        }
        let model = RemotePath.shell(p.modelDir), root = RemotePath.shell(p.modelsRoot)
        let bin = RemotePath.shell(p.binaryPath), cli = RemotePath.shell(p.cliPath)
        return [
            c("pgrep", .llama, "pgrep -af llama-server"),
            c("psgrep", .llama, "ps aux | grep '[l]lama'"),
            c("ss", .llama, "ss -lntp | grep \(p.port)"),
            c("lsof", .llama, "lsof -i :\(p.port)", sudo: true),
            c("smi", .gpu, "nvidia-smi"),
            c("smiL", .gpu, "nvidia-smi -L"),
            c("smiQ", .gpu, "nvidia-smi -q"),
            c("dmon", .gpu, "nvidia-smi dmon -s pucm -d 1", interactive: true),
            c("smiClock", .gpu, "nvidia-smi -q -d CLOCK,POWER,TEMPERATURE"),
            c("htop", .cpu, "htop", interactive: true),
            c("lscpu", .cpu, "lscpu"),
            c("mpstat", .cpu, "mpstat -P ALL 1", interactive: true),
            c("uptime", .cpu, "uptime"),
            c("free", .ram, "free -h"),
            c("watchFree", .ram, "watch -n 1 free -h", interactive: true),
            c("df", .disks, "df -h"),
            c("duModel", .disks, "du -sh \(model)"),
            c("findGguf", .disks, "find \(root) -type f -name '*.gguf' -exec ls -lh {} \\;"),
            c("duTop", .disks, "du -ah \(root) | sort -rh | head -20"),
            c("version", .build, "\(bin) --version"),
            c("help", .build, "\(bin) --help"),
            c("listDevices", .build, "\(cli) --list-devices"),
        ]
    }
}
