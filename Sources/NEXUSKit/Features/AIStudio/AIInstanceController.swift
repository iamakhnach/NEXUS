import Foundation
import Combine

/// Состояние экземпляра. «Неизвестно» — данных ещё нет или нет связи с сервером: приложение не выдумывает состояние.
public enum AIInstanceStatus: Equatable, Sendable {
    case stopped, starting, running, stopping, unknown
    case error(String)
    /// Процесс с тем же файлом и портом, запущенный не приложением.
    case external(pid: Int)

    public var title: String {
        switch self {
        case .stopped: return L10n.t("ai.state.stopped")
        case .starting: return L10n.t("ai.state.starting")
        case .running: return L10n.t("ai.state.running")
        case .stopping: return L10n.t("ai.studio.state.stopping")
        case .unknown: return L10n.t("ai.studio.state.unknown")
        case .error: return L10n.t("ai.state.error")
        case .external: return L10n.t("ai.state.external")
        }
    }

    /// Состояние по снимку. «Работает» — процесс жив и API отвечает; «Запускается» — процесс жив, но API ещё грузит модель;
    /// «Ошибка» — процесс исчез без команды остановки либо API молчит дольше времени ожидания.
    static func resolve(_ s: AISnapshot, stale: Bool, startTimeout: Int, startingSince: Date?, lastStartError: String?, now: Date = Date()) -> AIInstanceStatus {
        if s.process?.pid != nil {
            switch s.health {
            case .ok, .unauthorized: return .running
            case .loading, .unreachable, .error:
                let age = startingSince.map { now.timeIntervalSince($0) } ?? Double(s.process?.uptimeSeconds ?? 0)
                return age < Double(startTimeout) ? .starting : .error(L10n.t("ai.error.apiSilent", startTimeout))
            }
        }
        if let ext = s.externalPID { return .external(pid: ext) }
        if stale || s.managedPID != nil { return .error(L10n.t("ai.error.crashed") + (s.logTail.last.map { "\n" + $0 } ?? "")) }
        if let e = lastStartError { return .error(e) }
        return .stopped
    }
}

public struct AIInstanceInfo: Equatable, Sendable {
    public var status: AIInstanceStatus = .unknown
    public var snapshot: AISnapshot?
    public var lastUpdate: Date?
    public var preflight: [AIPreflightCheck] = []
    public var startLog: [String] = []
    public var offerForceStop = false
    /// Идёт операция управления (запуск, остановка, проверка): повторные нажатия игнорируются.
    public var operation: String?

    public var pid: Int? { snapshot?.process?.pid }
    public var uptimeSeconds: Int? { snapshot?.process?.uptimeSeconds }
    public var rssBytes: UInt64? { snapshot?.process?.rssBytes }
    public var vramMiB: Double? { snapshot?.processVRAMMiB }
    public var apiHealth: AIHealth? { snapshot?.health }
}

/// Управление несколькими экземплярами одного сервера. Запуск и остановка — по проверенным скриптам (замок, подтверждение
/// принадлежности процесса, SIGTERM; SIGKILL только по явной команде). Контроллер ничего не знает о конкретном runtime:
/// он работает с описанием запуска `AILaunchSpec`.
@MainActor
public final class AIInstanceController: ObservableObject {
    @Published public private(set) var info: [String: AIInstanceInfo] = [:]
    @Published public var notice: String?
    @Published public private(set) var connectionIssue: String?

    public let studio: AIStudioStore
    /// История запусков (распределение слоёв и буферов по каждому запуску). Задаётся владельцем контроллера.
    public var launches: AILaunchStore?
    let runner: AdminRunner
    let connection: ServerConnection
    private var startingSince: [String: Date] = [:]
    private var lastStartError: [String: String] = [:]
    private var polling: Task<Void, Never>?
    private var inFlight = Set<String>()
    /// Время загрузки модели, измеренное приложением: от команды запуска до первого ответа /health = 200.
    @Published public private(set) var startupDurations: [String: TimeInterval] = [:]

    public init(studio: AIStudioStore, runner: AdminRunner, connection: ServerConnection) {
        self.studio = studio; self.runner = runner; self.connection = connection
    }

    public func status(_ id: String) -> AIInstanceInfo { info[id] ?? AIInstanceInfo() }

    private func update(_ id: String, _ f: (inout AIInstanceInfo) -> Void) {
        var i = info[id] ?? AIInstanceInfo()
        f(&i)
        info[id] = i
    }

    private func spec(_ id: String) -> AILaunchSpec? {
        do { return try studio.launchSpec(for: id) } catch {
            notice = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            update(id) { $0.status = .error(notice ?? "") }
            return nil
        }
    }

    private var connected: Bool { connection.state == .connected }

    // MARK: Опрос

    public func startPolling(interval: TimeInterval = 5) {
        polling?.cancel()
        polling = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshAll()
                try? await Task.sleep(nanoseconds: UInt64(max(2, interval) * 1_000_000_000))
            }
        }
    }

    public func stopPolling() { polling?.cancel(); polling = nil }

    public func refreshAll() async {
        guard connected else {
            connectionIssue = L10n.t("ai.studio.connection.lost")
            for id in studio.registry.instances.map(\.id) { update(id) { if $0.operation == nil { $0.status = .unknown } } }
            return
        }
        connectionIssue = nil
        for inst in studio.registry.instances { await refresh(inst.id) }
    }

    /// Один лёгкий запрос на экземпляр. Параллельные опросы одного экземпляра не запускаются.
    @discardableResult
    public func refresh(_ id: String) async -> AISnapshot? {
        guard connected, !inFlight.contains(id), let sp = try? studio.launchSpec(for: id) else { return info[id]?.snapshot }
        inFlight.insert(id)
        defer { inFlight.remove(id) }
        do {
            let r = try await runner.run(AIScripts.status(sp.process), timeout: 20)
            guard var s = AIParser.parseSnapshot(r.stdout) else { throw AdminError.failed(r.message) }
            s.date = Date()
            connectionIssue = nil
            let stale = AIParser.isStale(r.stdout)
            update(id) { i in
                i.snapshot = s; i.lastUpdate = s.date
                if i.operation == nil || i.operation == "starting" {
                    let resolved = AIInstanceStatus.resolve(s, stale: stale, startTimeout: sp.startTimeoutSeconds, startingSince: self.startingSince[id], lastStartError: self.lastStartError[id])
                    if i.operation == "starting", resolved == .stopped { i.status = .starting } else { i.status = resolved }
                }
                if case .running = i.status { self.startingSince[id] = nil; self.lastStartError[id] = nil }
            }
            return s
        } catch is CancellationError {
            return info[id]?.snapshot
        } catch {
            connectionIssue = L10n.t("ai.studio.connection.error", (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            update(id) { if $0.operation == nil { $0.status = .unknown } }
            return info[id]?.snapshot
        }
    }

    // MARK: Запуск

    private func begin(_ id: String, _ op: String) -> Bool {
        guard info[id]?.operation == nil else { return false }
        update(id) { $0.operation = op }
        return true
    }

    private func end(_ id: String) { update(id) { $0.operation = nil } }

    private func fail(_ id: String, _ message: String, log: [String] = []) {
        lastStartError[id] = message
        update(id) { $0.startLog = log; $0.status = .error(message); $0.operation = nil }
        notice = message
    }

    /// Запуск: проверки → запуск в отдельной сессии → ожидание готовности API. Повторный вызов во время операции игнорируется,
    /// второй процесс на том же порту невозможен (замок и проверка порта на сервере).
    @discardableResult
    public func start(_ id: String) async -> Bool {
        guard connected else { notice = L10n.t("ai.error.notConnected"); return false }
        guard let sp = spec(id), begin(id, "starting") else { return false }
        // Порт не должен принадлежать другому зарегистрированному экземпляру (на случай ручного изменения реестра).
        if let inst = studio.instance(id), let other = studio.portConflict(host: inst.host, port: inst.port, excluding: id) {
            fail(id, L10n.t("ai.studio.error.portUsed", other.name)); return false
        }
        let began = Date()   // момент команды запуска: от него считается время загрузки модели
        lastStartError[id] = nil
        update(id) { $0.startLog = []; $0.offerForceStop = false; $0.status = .starting }
        let p = sp.process
        do {
            let r = try await runner.run(AIScripts.preflight(p), timeout: 30)
            let checks = AIParser.adjustForGPULayers(AIParser.parsePreflight(r.stdout), gpuLayers: p.gpuLayers)
            update(id) { $0.preflight = checks }
            if let bad = checks.first(where: { $0.status == .fail }) { fail(id, bad.message); return false }
        } catch { fail(id, (error as? LocalizedError)?.errorDescription ?? error.localizedDescription); return false }

        startingSince[id] = Date()
        do {
            let r = try await runner.run(AIScripts.start(p), timeout: 40)
            if case .failed(let code, let detail, let log) = AIParser.parseStart(r.stdout, exitCode: r.exitCode) {
                fail(id, AIParser.startErrorMessage(code: code, detail: detail), log: log); return false
            }
        } catch { fail(id, (error as? LocalizedError)?.errorDescription ?? error.localizedDescription); return false }

        let deadline = Date().addingTimeInterval(Double(p.startTimeoutSeconds))
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if Task.isCancelled { end(id); return false }
            guard let s = await refresh(id) else { continue }
            if s.health == .ok {
                end(id); update(id) { $0.status = .running }; notice = L10n.t("ai.start.ready", p.name)
                startupDurations[id] = Date().timeIntervalSince(began)
                _ = await captureLaunch(id)
                return true
            }
            if s.process == nil {
                fail(id, L10n.t("ai.start.error.exited"), log: s.logTail.isEmpty ? await recentLog(p) : s.logTail)
                return false
            }
        }
        let tail = await recentLog(p)
        let msg = L10n.t("ai.start.timeout", p.startTimeoutSeconds)
        lastStartError[id] = msg
        update(id) { $0.startLog = tail; $0.status = .error(msg); $0.operation = nil }
        notice = msg
        return false
    }

    private func recentLog(_ p: AIModelProfile) async -> [String] {
        guard let r = try? await runner.run(AIScripts.logs(p, lines: 15), timeout: 15) else { return [] }
        return r.stdout.split(separator: "\n").map { AIRedactor.clean(String($0), maxLength: 300) }
    }

    // MARK: Остановка

    /// SIGTERM только подтверждённому процессу этого экземпляра; при таймауте предлагается принудительное завершение.
    @discardableResult
    public func stop(_ id: String, restart: Bool = false) async -> Bool {
        guard connected else { notice = L10n.t("ai.error.notConnected"); return false }
        guard let sp = spec(id) else { return false }
        if !restart { guard begin(id, "stopping") else { return false } }
        let p = sp.process
        let previousStatus = status(id).status
        update(id) { $0.status = .stopping; $0.offerForceStop = false }
        do {
            let r = try await runner.run(AIScripts.stop(p, force: false), timeout: 20)
            switch AIParser.parseStop(r.stdout) {
            case .none:
                if !restart { end(id) }
                await refresh(id)
                if status(id).snapshot?.externalPID != nil || status(id).snapshot?.process != nil {
                    update(id) { $0.status = previousStatus }
                    notice = L10n.t("ai.stop.failed")
                    return false
                }
                notice = L10n.t("ai.stop.notRunning")
                return true
            case .foreign(let pid):
                update(id) { $0.status = .external(pid: pid) }
                if !restart { end(id) }
                notice = L10n.t("ai.stop.foreign", pid)
                return false
            case .failed:
                throw AdminError.failed(r.ok ? L10n.t("ai.stop.failed") : r.message)
            case .gone, .sent:
                guard r.ok else { throw AdminError.failed(r.message) }
            }
        } catch {
            update(id) { $0.status = previousStatus }
            if !restart { end(id) }
            notice = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return false
        }
        return await waitStopped(id, p, seconds: p.stopTimeoutSeconds, ownsOperation: !restart)
    }

    private func waitStopped(_ id: String, _ p: AIModelProfile, seconds: Int, ownsOperation: Bool, allowForce: Bool = true) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(seconds))
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let r = try? await runner.run(AIScripts.status(p), timeout: 15), let s = AIParser.parseSnapshot(r.stdout) else { continue }
            if s.process == nil && s.externalPID == nil {
                _ = try? await runner.run(AIScripts.release(p), timeout: 15)
                lastStartError[id] = nil; startingSince[id] = nil
                update(id) { $0.status = .stopped; $0.snapshot = nil }
                if ownsOperation { end(id); notice = L10n.t("ai.stop.done") }
                return true
            }
        }
        update(id) { $0.offerForceStop = allowForce }
        if ownsOperation { end(id) }
        update(id) { $0.status = .running }
        notice = L10n.t("ai.stop.timeout", seconds)
        return false
    }

    /// SIGKILL — только после явного подтверждения пользователя и только подтверждённому процессу.
    public func forceStop(_ id: String) async {
        guard connected, let sp = spec(id), begin(id, "stopping") else { return }
        let p = sp.process
        update(id) { $0.status = .stopping; $0.offerForceStop = false }
        if let r = try? await runner.run(AIScripts.stop(p, force: true), timeout: 20), case .failed = AIParser.parseStop(r.stdout) {
            notice = L10n.t("ai.stop.failed"); end(id); return
        }
        _ = await waitStopped(id, p, seconds: 15, ownsOperation: true, allowForce: false)
    }

    /// Перезапуск: остановка с ожиданием и новый запуск с теми же параметрами. Один экземпляр на порту остаётся единственным.
    public func restart(_ id: String) async {
        guard begin(id, "restarting") else { return }
        let stopped = await stop(id, restart: true)
        guard stopped else { end(id); return }
        end(id)
        _ = await start(id)
    }

    public func adopt(_ id: String) async {
        guard connected, let sp = spec(id), begin(id, "adopting") else { return }
        defer { end(id) }
        if let r = try? await runner.run(AIScripts.adopt(sp.process), timeout: 15), r.stdout.contains("OK|") { notice = L10n.t("ai.adopt.done") } else { notice = L10n.t("ai.adopt.none") }
        await refresh(id)
    }

    /// Пользователь решил подождать: предложение принудительного завершения скрывается.
    public func dismissForce(_ id: String) { update(id) { $0.offerForceStop = false } }

    /// Читает стартовые строки текущего запуска, сохраняет их на сервере (`startup.log` запуска) и в истории запусков приложения.
    /// Для процесса без журнала (запущен вручную) разбирать нечего: запись не создаётся.
    @discardableResult
    public func captureLaunch(_ id: String) async -> AILaunchRecord? {
        guard connected, let sp = try? studio.launchSpec(for: id),
              let r = try? await runner.run(AIScripts.startupCapture(sp.process), timeout: 25) else { return nil }
        let sec = Sections.parse(r.stdout)
        let head = (sec["launch"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard head.count >= 3, head[0] != "NONE" else { return nil }
        let lines = (sec["startup"] ?? "").split(separator: "\n", omittingEmptySubsequences: true).map { AIRedactor.clean(String($0), maxLength: 400) }
        let layout = LlamaCppLogParser.parse(lines)
        guard layout.hasData || !lines.isEmpty else { return nil }
        let p = sp.process
        var requested = ["-ngl": String(p.gpuLayers), "-c": String(p.contextSize), "-b": String(p.batchSize), "-ub": String(p.ubatchSize), "-ctk": p.cacheTypeK, "-ctv": p.cacheTypeV]
        if p.threads > 0 { requested["-t"] = String(p.threads) }
        let rec = AILaunchRecord(id: head[0], instanceID: id, serverID: studio.serverID, pid: Int(head[1]), capturedAt: Date(), modelPath: p.modelPath, requested: requested, layout: layout)
        launches?.upsert(rec)
        return rec
    }

    // MARK: Дополнительно

    public func preflight(_ id: String) async {
        guard connected, let sp = spec(id), begin(id, "checking") else { return }
        defer { end(id) }
        if let r = try? await runner.run(AIScripts.preflight(sp.process), timeout: 30) {
            let checks = AIParser.adjustForGPULayers(AIParser.parsePreflight(r.stdout), gpuLayers: sp.process.gpuLayers)
            update(id) { $0.preflight = checks }
        }
    }

    /// Проверка API: /health, /v1/models и /props (сведения о загруженной модели).
    public func checkAPI(_ id: String) async -> AIParser.HealthReport? {
        guard connected, let sp = spec(id) else { return nil }
        guard let r = try? await runner.run(AIScripts.health(sp.process), timeout: 25), let h = AIParser.parseHealth(r.stdout) else { return nil }
        if let inst = studio.instance(id) { studio.cacheModels(h.models, endpointID: inst.endpointID) }
        return h
    }

    public func logs(_ id: String, lines: Int, previous: Bool = false) async -> [AIParser.LogLine] {
        guard connected, let sp = spec(id), let r = try? await runner.run(AIScripts.logs(sp.process, lines: lines, previous: previous), timeout: 20) else { return [] }
        let parsed = AIParser.parseLog(r.stdout)
        return parsed.last?.text.isEmpty == true ? Array(parsed.dropLast()) : parsed
    }

    /// Создаёт на сервере файл ключа для экземпляра, если его нет. Значение ключа приложению не передаётся.
    public func createKey(_ id: String) async {
        guard connected, let sp = spec(id) else { return }
        if let r = try? await runner.run(AIScripts.createKey(sp.process), timeout: 15) {
            notice = r.stdout.contains("CREATED") ? L10n.t("ai.key.created") : (r.stdout.contains("EXISTS") ? L10n.t("ai.key.exists") : L10n.t("ai.key.failed"))
        } else { notice = L10n.t("ai.key.failed") }
    }

    /// Удаление экземпляра: только остановленного или никогда не запускавшегося; каталог состояния на сервере освобождается.
    @discardableResult
    public func remove(_ id: String) async -> Bool {
        guard connected, let sp = spec(id) else { studio.removeInstance(id); info[id] = nil; return true }
        let s = await refresh(id)
        if s?.process != nil || s?.externalPID != nil { notice = L10n.t("ai.studio.error.stopFirst"); return false }
        _ = try? await runner.run(AIScripts.release(sp.process), timeout: 15)
        studio.removeInstance(id)
        info[id] = nil
        return true
    }
}
