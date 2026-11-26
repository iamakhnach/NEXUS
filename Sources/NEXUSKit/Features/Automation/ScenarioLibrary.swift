import Foundation
import Combine

/// Исполнитель шагов на конкретном сервере. Права администратора запрашиваются через общее окно пароля.
struct ConnectionStepExecutor: StepExecutor, @unchecked Sendable {
    let bundle: AdminBundle

    func run(script: String, sudo: Bool, timeout: TimeInterval) async throws -> StepOutput {
        let out: AdminOutput
        if sudo {
            out = try await bundle.executor.runAndWait(title: L10n.t("auto.sudo.title"), script: script)
        } else {
            out = try await bundle.runner.run(script, timeout: timeout)
        }
        let text = out.stdout + (out.stderr.isEmpty ? "" : (out.stdout.isEmpty || out.stdout.hasSuffix("\n") ? "" : "\n") + out.stderr)
        return StepOutput(exitCode: Int(out.exitCode), output: text)
    }
}

/// Библиотека сценариев, их запуск (на одном или нескольких серверах по явному выбору) и журнал.
@MainActor
public final class ScenarioLibrary: ObservableObject {
    @Published public private(set) var scenarios: [Scenario]
    @Published public private(set) var history: [ScenarioRun]
    /// Выполняющиеся сейчас запуски (живой журнал).
    @Published public private(set) var live: [UUID: ScenarioRun] = [:]
    @Published public var notice: String?

    /// Вызывается по завершении каждого запуска (для уведомлений).
    public var onRunFinished: ((ScenarioRun) -> Void)?

    private let store: JSONFileStore<[Scenario]>
    private let historyStore: JSONFileStore<[ScenarioRun]>
    private weak var connections: ConnectionManager?
    private weak var admin: AdminWorkspace?
    private var tasks: [UUID: Task<Void, Never>] = [:]
    public static let maxHistory = 100

    public init(connections: ConnectionManager? = nil, admin: AdminWorkspace? = nil,
                store: JSONFileStore<[Scenario]> = JSONFileStore(fileName: "scenarios.json"),
                historyStore: JSONFileStore<[ScenarioRun]> = JSONFileStore(fileName: "scenario-runs.json")) {
        self.connections = connections; self.admin = admin; self.store = store; self.historyStore = historyStore
        let saved = store.loadOrNil()
        let initial = saved ?? DefaultScenarios.make()
        if saved == nil { try? store.save(initial) }
        scenarios = initial
        history = (historyStore.loadOrNil() ?? []).map { r in
            var r = r
            if r.status == .running { r.status = .failed; r.failureReason = L10n.t("auto.run.interrupted") }
            return r
        }
    }

    private func persist() { do { try store.save(scenarios) } catch { Log.storage.error("\(error.localizedDescription, privacy: .public)") } }
    private func persistHistory() {
        if history.count > Self.maxHistory { history.removeFirst(history.count - Self.maxHistory) }
        do { try historyStore.save(history) } catch { Log.storage.error("\(error.localizedDescription, privacy: .public)") }
    }

    public func scenario(_ id: UUID) -> Scenario? { scenarios.first { $0.id == id } }

    @discardableResult
    public func save(_ s: Scenario) -> String? {
        var x = s
        x.name = x.name.trimmingCharacters(in: .whitespaces)
        if let e = x.validationError { return e }
        if let i = scenarios.firstIndex(where: { $0.id == x.id }) { scenarios[i] = x } else { scenarios.append(x) }
        persist()
        return nil
    }

    public func delete(_ id: UUID) {
        scenarios.removeAll { $0.id == id }
        history.removeAll { $0.scenarioID == id }
        persist(); persistHistory()
    }

    public func duplicate(_ id: UUID) -> Scenario? {
        guard var s = scenario(id) else { return nil }
        var map: [UUID: UUID] = [:]
        s.steps = s.steps.map { var st = $0; let n = UUID(); map[st.id] = n; st.id = n; return st }
        s.steps = s.steps.map { st in
            var st = st
            if case .goTo(let t) = st.onFailure, let n = map[t] { st.onFailure = .goTo(n) }
            if let t = st.onSuccessGoTo { st.onSuccessGoTo = map[t] }
            return st
        }
        s.id = UUID()
        s.name = L10n.t("cmd.copyName", s.name)
        s.created = Date()
        scenarios.append(s)
        persist()
        return s
    }

    public func runs(for id: UUID) -> [ScenarioRun] { history.filter { $0.scenarioID == id }.sorted { $0.start > $1.start } }
    public var isRunning: Bool { !live.isEmpty }

    // MARK: Запуск

    /// Запускает сценарий на выбранных серверах по очереди. Пользователь заранее подтвердил список команд и серверов.
    public func start(_ scenario: Scenario, servers: [UUID]) {
        guard scenario.validationError == nil else { notice = scenario.validationError; return }
        for sid in servers {
            guard let conn = connections?.connection(for: sid), conn.state == .connected, let bundle = admin?.bundle(for: conn) else {
                let name = connections?.connection(for: sid)?.profile.name ?? "?"
                notice = L10n.t("auto.error.notConnected", name)
                continue
            }
            let runID = UUID()
            let executor = ConnectionStepExecutor(bundle: bundle)
            let name = conn.profile.name
            live[runID] = ScenarioRun(id: runID, scenarioID: scenario.id, scenarioName: scenario.name, serverID: sid, serverName: name,
                                      status: .running, logs: [], start: Date(), end: nil, failureReason: nil)
            tasks[runID] = Task { [weak self] in
                let result = await ScenarioEngine.run(scenario, serverID: sid, serverName: name, executor: executor,
                                                      onUpdate: { run in Task { @MainActor in self?.update(runID, run) } })
                await MainActor.run { self?.finish(runID, result) }
            }
        }
    }

    private func update(_ id: UUID, _ run: ScenarioRun) {
        guard live[id] != nil else { return }
        var r = run
        r.id = id
        live[id] = r
    }

    private func finish(_ id: UUID, _ result: ScenarioRun) {
        var r = result
        r.id = id
        live[id] = nil
        tasks[id] = nil
        history.append(r)
        persistHistory()
        onRunFinished?(r)
    }

    public func cancel(_ runID: UUID) { tasks[runID]?.cancel() }
    public func cancelAll() { tasks.values.forEach { $0.cancel() } }
}
