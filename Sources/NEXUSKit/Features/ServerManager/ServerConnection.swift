import Foundation

/// Ограничивает число одновременных попыток подключения.
actor ConnectionLimiter {
    private let maxActive: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(max: Int) { maxActive = max }

    func acquire() async {
        if active < maxActive { active += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { active -= 1 } else { waiters.removeFirst().resume() }
    }
}

/// Запрос подтверждения ключа хоста.
public struct HostKeyChallenge: Identifiable, Equatable {
    public enum Kind: Equatable { case unknown, changed }
    public let id = UUID()
    public let kind: Kind
    public let host: String
    public let port: Int
    public let scanned: [HostKeyInfo]
    public let known: [HostKeyInfo]
}

struct ConnectionEnvironment {
    let paths: SSHPaths
    let verifier: HostKeyVerifier
    let secrets: SecretStore
    let askpassPath: String?
    let keychainService: String
    let limiter: ConnectionLimiter
    let onConnected: @MainActor (UUID, Date) -> Void
    let onChallengeChanged: @MainActor (ServerConnection) -> Void
}

/// Состояние и жизненный цикл соединения с одним сервером.
@MainActor
public final class ServerConnection: ObservableObject, Identifiable {
    public static let maxReconnectAttempts = 3
    static let reconnectDelays: [TimeInterval] = [2, 5, 10]

    public nonisolated let id: UUID
    @Published public private(set) var profile: ServerProfile
    @Published public private(set) var state: ConnectionState = .disconnected
    @Published public private(set) var latencyMs: Int?
    @Published public private(set) var connectedAt: Date?
    @Published public private(set) var lastError: String?
    @Published public private(set) var challenge: HostKeyChallenge?
    @Published public private(set) var trustedKeys: [HostKeyInfo] = []

    private let env: ConnectionEnvironment
    private var session: SSHSession?
    private var activeToken = UUID()
    private var connectTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt = 0
    private var userWantsDisconnect = false

    init(profile: ServerProfile, env: ConnectionEnvironment) {
        self.id = profile.id
        self.profile = profile
        self.env = env
    }

    func update(profile: ServerProfile) { self.profile = profile }

    // MARK: Действия пользователя

    /// Пользователь сам отключил сервер (а не связь оборвалась).
    public var disconnectedByUser: Bool { userWantsDisconnect }

    public func connect() {
        guard !state.isBusy, state != .connected else { return }
        userWantsDisconnect = false
        reconnectAttempt = 0
        lastError = nil
        startAttempt(retry: false)
    }

    public func disconnect() {
        userWantsDisconnect = true
        connectTask?.cancel(); reconnectTask?.cancel(); pingTask?.cancel()
        setChallenge(nil)
        let s = session
        session = nil
        activeToken = UUID()
        state = .disconnected
        connectedAt = nil
        latencyMs = nil
        if let s { Task { await s.disconnect() } }
    }

    /// Выход из приложения: синхронно останавливает фоновый ssh.
    func terminateImmediately() {
        userWantsDisconnect = true
        connectTask?.cancel(); reconnectTask?.cancel(); pingTask?.cancel()
        session?.terminateNow()
    }

    /// Пользователь подтвердил ключ хоста.
    public func acceptChallenge() {
        guard let c = challenge else { return }
        setChallenge(nil)
        state = .connecting
        connectTask?.cancel()
        connectTask = Task { [weak self] in
            guard let self else { return }
            do {
                if c.kind == .changed {
                    try await env.verifier.replace(with: c.scanned, host: c.host, port: c.port)
                } else {
                    try env.verifier.trust(c.scanned, host: c.host, port: c.port)
                }
                try await establish()
            } catch is CancellationError {
            } catch {
                handleFailure(error)
            }
        }
    }

    public func rejectChallenge() {
        setChallenge(nil)
        state = .disconnected
        lastError = SSHError.hostKeyRejected.localizedDescription
    }

    public func exec(_ command: String, timeout: TimeInterval = 30) async throws -> ExecResult {
        guard let session else { throw SSHError.notConnected }
        return try await session.exec(command, timeout: timeout)
    }

    public func exec(_ command: String, input: Data?, timeout: TimeInterval) async throws -> ExecResult {
        guard let session else { throw SSHError.notConnected }
        return try await session.exec(command, input: input, timeout: timeout)
    }

    /// Параметры запуска интерактивного терминала поверх этого соединения.
    public func terminalLaunch(remoteCommand: String?) async throws -> TerminalLaunchSpec {
        guard let session else { throw SSHError.notConnected }
        return try await session.terminalLaunch(remoteCommand: remoteCommand)
    }

    public func openSFTP() async throws -> SFTPClient {
        guard let session else { throw SSHError.notConnected }
        return try await session.openSFTP()
    }

    public func openStream(_ command: String) async throws -> AgentTransport {
        guard let session else { throw SSHError.notConnected }
        return try await session.openStream(command)
    }

    // MARK: Подключение

    private func setChallenge(_ c: HostKeyChallenge?) {
        challenge = c
        env.onChallengeChanged(self)
    }

    private func startAttempt(retry: Bool) {
        connectTask?.cancel()
        state = retry ? .reconnecting(reconnectAttempt) : .connecting
        connectTask = Task { [weak self] in await self?.runAttempt() }
    }

    private func runAttempt() async {
        do {
            let issues = profile.validationIssues()
            guard issues.isEmpty else { throw SSHError.invalidProfile(issues.joined(separator: "; ")) }
            if profile.authMethod == .password {
                let saved = (try? env.secrets.get(account: SecretAccount.password(id))) ?? nil
                guard saved != nil else { throw SSHError.invalidProfile(L10n.t("validation.passwordMissing")) }
            }
            let known = await env.verifier.knownKeys(host: profile.host, port: profile.port)
            try Task.checkCancellation()
            if known.isEmpty {
                // Первое подключение: показываем отпечаток и ждём решения пользователя.
                let scanned = try await env.verifier.scan(host: profile.host, port: profile.port)
                present(.unknown, scanned: scanned, known: [])
            } else {
                // Ключ уже известен: подключаемся со строгой проверкой без лишнего соединения.
                // Если ssh отклонит ключ — получаем предъявленные ключи и спрашиваем пользователя.
                do {
                    try await establish()
                } catch let e as SSHError where e == .hostKeyChanged || e == .hostKeyRejected {
                    let scanned = try await env.verifier.scan(host: profile.host, port: profile.port)
                    switch HostKeyVerifier.decide(scanned: scanned, known: known) {
                    case .changed(let k, let s): present(.changed, scanned: s, known: k)
                    case .unknown(let s): present(.unknown, scanned: s, known: known)
                    case .trusted: throw e
                    }
                }
            }
        } catch is CancellationError {
        } catch {
            handleFailure(error)
        }
    }

    private func present(_ kind: HostKeyChallenge.Kind, scanned: [HostKeyInfo], known: [HostKeyInfo]) {
        setChallenge(HostKeyChallenge(kind: kind, host: profile.host, port: profile.port,
                                      scanned: scanned, known: known))
        state = .awaitingHostKey
    }

    private func establish() async throws {
        let token = UUID()
        let newSession = SSHSession(
            endpoint: SSHEndpoint(profile: profile), paths: env.paths,
            askpassPath: env.askpassPath, keychainService: env.keychainService,
            onTerminated: { [weak self] error in
                Task { @MainActor in self?.sessionTerminated(error, token: token) }
            })
        await env.limiter.acquire()
        do {
            try await newSession.connect()
        } catch {
            await env.limiter.release()
            throw error
        }
        await env.limiter.release()

        guard !Task.isCancelled, !userWantsDisconnect else {
            await newSession.disconnect()
            throw CancellationError()
        }
        session = newSession
        activeToken = token
        state = .connected
        connectedAt = Date()
        latencyMs = nil
        lastError = nil
        reconnectAttempt = 0
        trustedKeys = await env.verifier.knownKeys(host: profile.host, port: profile.port)
        env.onConnected(id, Date())
        startPing(newSession, token: token)
    }

    private func handleFailure(_ error: Error) {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        lastError = message
        let retryable = (error as? SSHError)?.isRetryable ?? false
        if reconnectAttempt > 0, retryable, reconnectAttempt < Self.maxReconnectAttempts {
            scheduleReconnect()
        } else {
            state = .failed(message)
        }
    }

    private func sessionTerminated(_ error: SSHError?, token: UUID) {
        guard token == activeToken else { return }
        pingTask?.cancel()
        session = nil
        connectedAt = nil
        latencyMs = nil
        if userWantsDisconnect || error == nil {
            state = .disconnected
            return
        }
        let err = error!
        lastError = err.localizedDescription
        if err.isRetryable { scheduleReconnect() } else { state = .failed(err.localizedDescription) }
    }

    /// Не более трёх попыток с растущей паузой. Ранее введённые команды не повторяются.
    private func scheduleReconnect() {
        guard reconnectAttempt < Self.maxReconnectAttempts else {
            state = .failed(lastError ?? "")
            return
        }
        let delay = Self.reconnectDelays[min(reconnectAttempt, Self.reconnectDelays.count - 1)]
        reconnectAttempt += 1
        state = .reconnecting(reconnectAttempt)
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, !self.userWantsDisconnect else { return }
            self.startAttempt(retry: true)
        }
    }

    // MARK: Задержка

    private func startPing(_ s: SSHSession, token: UUID) {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                let start = Date()
                do {
                    _ = try await s.exec("true", timeout: 10)
                    let ms = Int(Date().timeIntervalSince(start) * 1000)
                    guard let self, self.activeToken == token else { return }
                    self.latencyMs = ms
                    failures = 0
                } catch {
                    if Task.isCancelled { return }
                    failures += 1
                    self?.latencyMs = nil
                    if failures >= 3 { await s.kill(); return }
                }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }
}
