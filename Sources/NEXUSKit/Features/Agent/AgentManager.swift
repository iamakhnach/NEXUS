import Foundation

/// Состояние и управление агентом на одном сервере.
@MainActor
public final class AgentManager: ObservableObject {
    public static let supportedProtocol = 1

    public enum State: Equatable {
        case unknown
        case checking
        case notInstalled
        case unsupported(String)
        case incompatible(String)
        case stopped(String)     // версия
        case running(String)     // версия
        case failed(String)

        public var title: String {
            switch self {
            case .unknown: return Fmt.dash
            case .checking: return L10n.t("agent.state.checking")
            case .notInstalled: return L10n.t("agent.state.notInstalled")
            case .unsupported: return L10n.t("agent.state.unsupported")
            case .incompatible: return L10n.t("agent.state.incompatible")
            case .stopped: return L10n.t("agent.state.stopped")
            case .running: return L10n.t("agent.state.running")
            case .failed: return L10n.t("agent.state.failed")
            }
        }
    }

    @Published public private(set) var state: State = .unknown
    @Published public private(set) var status: AgentStatus?
    @Published public private(set) var installedVersion: String?
    @Published public private(set) var step: AgentInstallStep?
    @Published public private(set) var lastError: String?
    @Published public private(set) var note: String?

    public let installer: AgentInstaller
    private let executor: RemoteExecutor
    private var client: AgentClient?
    private var hello: AgentHello?
    private var refreshing = false

    public init(executor: RemoteExecutor, installer: AgentInstaller) {
        self.executor = executor
        self.installer = installer
    }

    public var release: AgentRelease? { installer.provider?.release }
    public var isBusy: Bool { step != nil || state == .checking }

    public var updateAvailable: Bool {
        guard let installed = installedVersion, let bundled = release?.version else { return false }
        return Self.isOlder(installed, than: bundled)
    }

    public var isRunning: Bool { if case .running = state { return true } else { return false } }

    /// Сравнение «1.2.3» по числовым частям.
    public static func isOlder(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }, pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0, y = i < pb.count ? pb[i] : 0
            if x != y { return x < y }
        }
        return false
    }

    // MARK: Проверка

    /// Определяет, установлен ли агент и работает ли он; при работающем агенте открывает диалог с ним.
    public func refresh(keepError: Bool = false) async {
        guard executor.isReadyForCommands, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        state = .checking
        if !keepError { lastError = nil }
        do {
            _ = try await installer.detectPlatform(executor)
            switch try await installer.inspect(executor) {
            case .notInstalled:
                installedVersion = nil
                status = nil
                closeClient()
                state = .notInstalled
            case .broken(let why):
                installedVersion = nil
                closeClient()
                state = .incompatible(why)
            case .installed(let info):
                installedVersion = info.version
                guard info.protocolVersion == Self.supportedProtocol else {
                    state = .incompatible(L10n.t("agent.error.protocol", info.protocolVersion))
                    return
                }
                let c = try await openClient()
                let st = try await c.status()
                status = st
                state = st.daemon.running ? .running(info.version) : .stopped(info.version)
            }
        } catch AgentError.unsupportedPlatform(let p) {
            state = .unsupported(p)
        } catch {
            closeClient()
            let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if !keepError || lastError == nil { lastError = msg }
            state = .failed(msg)
        }
    }

    /// Нужно ли проверять агента (ещё не проверяли или связь была потеряна).
    public var needsCheck: Bool { state == .unknown }

    private func openClient() async throws -> AgentClient {
        if let c = client, await c.isOpen { return c }
        closeClient()
        let transport = try await executor.openStream(installer.serveCommand())
        let c = AgentClient(transport: transport)
        do {
            let h = try await c.waitForHello(timeout: 15)
            guard h.protocolVersion == Self.supportedProtocol else {
                await c.close()
                throw AgentError.incompatible(L10n.t("agent.error.protocol", h.protocolVersion))
            }
            hello = h
        } catch {
            await c.close()
            throw error
        }
        client = c
        return c
    }

    /// Рабочий клиент, если агент запущен и канал открыт.
    public func liveClient() async -> AgentClient? {
        guard case .running = state, let c = client, await c.isOpen else { return nil }
        return c
    }

    /// Клиент для чтения истории: нужен и при остановленном демоне (база на сервере остаётся доступной).
    public func historyClient() async -> AgentClient? {
        switch state {
        case .running, .stopped:
            if let c = client, await c.isOpen { return c }
            return nil
        default:
            return nil
        }
    }

    /// Вызывается, когда SSH-соединение потеряно: канал закрывается, состояние сбрасывается.
    public func connectionLost() {
        closeClient()
        if step == nil { state = .unknown }
    }

    /// Поток подписки завершился — канал умер.
    public func streamEnded() {
        closeClient()
        if step == nil, !refreshing { state = .unknown }
    }

    private func closeClient() {
        if let c = client { Task { await c.close() } }
        client = nil
    }

    /// Закрывает канал и даёт серверному процессу `serve` завершиться (он держит базу открытой).
    private func closeClientAndWait() async {
        if let c = client { await c.close() }
        client = nil
        try? await Task.sleep(nanoseconds: 600_000_000)
    }

    // MARK: Действия

    private func perform(_ work: () async throws -> Void) async {
        lastError = nil
        do { try await work() } catch {
            let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            lastError = msg
        }
        step = nil
    }

    /// Установка или обновление до версии, вложенной в приложение. Вызывать только после подтверждения пользователя.
    public func install() async {
        guard !isBusy, executor.isReadyForCommands else { return }
        step = .detect
        note = nil
        await perform {
            await closeClientAndWait()
            let result = try await installer.install(executor) { [weak self] s in self?.step = s }
            note = result.note
            step = nil
            await refresh()
        }
        if lastError != nil { await refresh(keepError: true) }
    }

    public func uninstall(purge: Bool) async {
        guard !isBusy else { return }
        step = .activate
        await perform {
            await closeClientAndWait()
            try await installer.uninstall(executor, purge: purge)
            note = nil
            step = nil
            await refresh()
        }
    }

    public func startService() async {
        guard !isBusy else { return }
        step = .start
        await perform {
            closeClient()
            let r = try await installer.startService(executor)
            note = r.note
            step = nil
            await refresh()
        }
    }

    public func stopService() async {
        guard !isBusy else { return }
        step = .start
        await perform {
            closeClient()
            try await installer.stopService(executor)
            step = nil
            await refresh()
        }
    }

    /// Применяет параметры сбора и хранения на сервере.
    public func apply(config: AgentConfig) async {
        guard let c = await liveClient() else { return }
        await perform {
            guard config.isValid else { throw AgentError.invalidConfig }
            _ = try await c.setConfig(config)
            status = try await c.status()
        }
    }

    public func reloadStatus() async {
        guard let c = await liveClient() else { return }
        if let st = try? await c.status() { status = st }
    }

    public func pruneNow() async {
        guard let c = await liveClient() else { return }
        await perform {
            try await c.prune()
            status = try await c.status()
        }
    }
}
