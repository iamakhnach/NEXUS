import Foundation
import Combine

/// Единая точка доступа ко всем SSH-соединениям. Экраны (Dashboard, Terminal, Files…)
/// получают соединения только отсюда и сами SSH не запускают.
@MainActor
public final class ConnectionManager: ObservableObject {
    public static let maxConcurrentAttempts = 4

    /// Соединение, ожидающее подтверждения ключа хоста (показывается диалогом).
    @Published public private(set) var challengeConnection: ServerConnection?

    private let servers: ServerStore
    private let secrets: SecretStore
    private let paths: SSHPaths
    private let env: ConnectionEnvironment
    private var connections: [UUID: ServerConnection] = [:]
    private var cancellable: AnyCancellable?
    private var stateObservers: [UUID: AnyCancellable] = [:]
    private var monitors: [UUID: MonitoringService] = [:]
    private var agents: [UUID: AgentManager] = [:]
    private var metricServices: [UUID: MetricsService] = [:]
    private let agentInstaller: AgentInstaller
    /// Вызывается после удаления сервера (закрыть связанные вкладки терминала и т. п.).
    public var onServerRemoved: ((UUID) -> Void)?
    /// Переход состояния соединения (старое, новое): для уведомлений о потере и восстановлении связи.
    public var onStateTransition: ((ServerConnection, ConnectionState, ConnectionState) -> Void)?
    private var lastStates: [UUID: ConnectionState] = [:]
    public var allConnections: [ServerConnection] { Array(connections.values) }

    public init(
        servers: ServerStore,
        secrets: SecretStore = KeychainSecretStore(),
        paths: SSHPaths = .standard(),
        askpassPath: String? = Askpass.defaultExecutablePath,
        keychainService: String = KeychainSecretStore.defaultService,
        agentInstaller: AgentInstaller = .standard()
    ) {
        self.agentInstaller = agentInstaller
        self.servers = servers
        self.secrets = secrets
        self.paths = paths
        var holder: ConnectionManager?
        self.env = ConnectionEnvironment(
            paths: paths, verifier: HostKeyVerifier(paths: paths), secrets: secrets,
            askpassPath: askpassPath, keychainService: keychainService,
            limiter: ConnectionLimiter(max: Self.maxConcurrentAttempts),
            onConnected: { id, date in holder?.markConnected(id, at: date) },
            onChallengeChanged: { conn in holder?.challengeChanged(conn) })
        holder = self
        cancellable = servers.$servers.sink { [weak self] list in
            // Вызывается до применения значения; сравниваем со списком из sink.
            self?.sync(with: list)
        }
        sync(with: servers.servers)
        Self.cleanupStaleMasters(paths: paths)
    }

    public var secretStore: SecretStore { secrets }

    /// Соединение для сервера (создаётся при первом обращении).
    public func connection(for id: UUID?) -> ServerConnection? {
        guard let id, let profile = servers.server(id: id) ?? connections[id]?.profile else { return nil }
        if let c = connections[id] { return c }
        let c = ServerConnection(profile: profile, env: env)
        connections[id] = c
        // Общие счётчики (например, число подключений) зависят от состояния каждого соединения.
        lastStates[id] = c.state
        stateObservers[id] = c.$state.dropFirst().sink { [weak self, weak c] state in
            guard let self else { return }
            self.objectWillChange.send()
            if state != .connected { self.agents[id]?.connectionLost() }
            let old = self.lastStates[id] ?? .disconnected
            self.lastStates[id] = state
            if let c, old != state { self.onStateTransition?(c, old, state) }
        }
        return c
    }

    /// Сервис мониторинга сервера (история сохраняется при переключении разделов).
    public func monitoring(for id: UUID) -> MonitoringService? {
        if let m = monitors[id] { return m }
        guard let c = connection(for: id) else { return nil }
        let m = MonitoringService(executor: c, agent: agent(for: id))
        monitors[id] = m
        return m
    }

    /// История метрик сервера для экрана «Метрики».
    public func metrics(for id: UUID) -> MetricsService? {
        if let m = metricServices[id] { return m }
        guard let a = agent(for: id) else { return nil }
        let m = MetricsService(agent: a)
        metricServices[id] = m
        return m
    }

    /// Агент мониторинга сервера (состояние, установка, настройки).
    public func agent(for id: UUID) -> AgentManager? {
        if let a = agents[id] { return a }
        guard let c = connection(for: id) else { return nil }
        let a = AgentManager(executor: c, installer: agentInstaller)
        agents[id] = a
        return a
    }

    public func connect(_ id: UUID) { connection(for: id)?.connect() }
    public func disconnect(_ id: UUID) { connection(for: id)?.disconnect() }

    public var connectedCount: Int { connections.values.filter { $0.state == .connected }.count }

    /// Выход из приложения.
    public func terminateAll() {
        for c in connections.values { c.terminateImmediately() }
    }

    /// Удаляет сервер вместе с сохранёнными секретами.
    public func removeServer(id: UUID) {
        connections[id]?.disconnect()
        try? secrets.delete(account: SecretAccount.password(id))
        try? secrets.delete(account: SecretAccount.passphrase(id))
        try? secrets.delete(account: SecretAccount.sudo(id))
        servers.remove(id: id)
        onServerRemoved?(id)
    }

    // MARK: Внутреннее

    private func sync(with list: [ServerProfile]) {
        for p in list { connections[p.id]?.update(profile: p) }
        for (id, c) in connections where !list.contains(where: { $0.id == id }) {
            c.disconnect()
            connections[id] = nil
            stateObservers[id] = nil
            monitors[id]?.stop()
            monitors[id] = nil
            agents[id]?.connectionLost()
            agents[id] = nil
            metricServices[id]?.stop()
            metricServices[id] = nil
        }
    }

    private func markConnected(_ id: UUID, at date: Date) {
        guard var p = servers.server(id: id) else { return }
        p.lastConnectedAt = date
        servers.update(p)
    }

    private func challengeChanged(_ conn: ServerConnection) {
        if conn.challenge != nil {
            challengeConnection = conn
        } else if challengeConnection === conn {
            challengeConnection = nil
        }
    }

    /// После аварийного завершения приложения мог остаться фоновый ssh: закрываем его.
    private static func cleanupStaleMasters(paths: SSHPaths) {
        let dir = paths.runDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for f in files where f.hasSuffix(".sock") {
            let sock = dir.appendingPathComponent(f).path
            Task.detached {
                _ = try? await ProcessRunner.run(
                    executable: SSHArguments.sshPath,
                    arguments: ["-F", "/dev/null", "-O", "exit", "-o", "ControlPath=\(sock)", "stale"],
                    timeout: 5)
                try? FileManager.default.removeItem(atPath: sock)
            }
        }
    }
}
