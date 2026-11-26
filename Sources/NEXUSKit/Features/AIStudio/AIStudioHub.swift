import Foundation
import Combine

/// Endpoint вместе с сервером, к которому он относится.
public struct AIEndpointRef: Identifiable, Equatable {
    public var server: ServerProfile
    public var endpoint: AIEndpoint
    public var id: String { server.id.uuidString + "/" + endpoint.id }
}

/// Общая точка AI Studio: настройки, чат и подбор транспорта для endpoint любого сервера.
/// Чат живёт отдельно от серверных экранов: ему нужен лишь endpoint, а не запущенный из NEXUS процесс.
@MainActor
public final class AIStudioHub: ObservableObject {
    public let settings: AIStudioSettingsStore
    public let chat: AIChatStore
    public let perf: AIPerfStore
    private var notifier: AIChatNotifier?
    /// Идентификатор экземпляра, на котором сейчас идёт тест производительности (одновременно — только один).
    @Published public private(set) var perfRunning: String?
    private let connections: ConnectionManager
    private let servers: ServerStore
    private let admin: AdminWorkspace
    private let secrets: SecretStore

    public init(connections: ConnectionManager, servers: ServerStore, admin: AdminWorkspace, secrets: SecretStore = KeychainSecretStore(),
                settings: AIStudioSettingsStore? = nil, databaseURL: URL? = AppPaths.supportDirectory().appendingPathComponent("ai-chat.sqlite"), perfURL: URL? = nil) {
        self.connections = connections; self.servers = servers; self.admin = admin; self.secrets = secrets
        let st = settings ?? AIStudioSettingsStore()
        self.settings = st
        chat = AIChatStore(databaseURL: databaseURL, settings: st)
        perf = AIPerfStore(url: perfURL)
        chat.onAnswer = { [weak self] c, m in self?.recordChat(c, m) }
        let n = AIChatNotifier(settings: { [weak st] in st?.settings.chat.notifications ?? AINotificationSettings() })
        notifier = n
        chat.onFinished = { c, m in n.handle(conversation: c, message: m) }
        chat.resolver = { [weak self] sid, eid in self?.backend(serverID: sid, endpointID: eid) }
        let store = secrets
        chat.searchKey = { id in ((try? store.get(account: AISearchProviderConfig.account(id))) ?? nil).flatMap { $0.isEmpty ? nil : $0 } }
    }

    // MARK: Endpoint'ы всех серверов

    public var serverProfiles: [ServerProfile] { servers.servers }
    public func connectionState(_ id: UUID) -> ConnectionState? { connections.connection(for: id)?.state }

    public func studio(for server: ServerProfile) -> AIStudioStore? {
        guard let conn = connections.connection(for: server.id) else { return nil }
        return admin.bundle(for: conn).studio
    }

    public func endpoints() -> [AIEndpointRef] {
        servers.servers.flatMap { s in (studio(for: s)?.registry.endpoints ?? []).map { AIEndpointRef(server: s, endpoint: $0) } }
    }

    public func endpoints(for serverID: UUID?) -> [AIEndpointRef] { endpoints().filter { $0.server.id == serverID } }

    public static func capabilities(for kind: AIEndpoint.Kind) -> AIRuntimeCapabilities {
        switch kind {
        case .llamaCpp: return LlamaCppRuntime().capabilities
        case .openAICompatible:
            return AIRuntimeCapabilities(streaming: true, temperature: true, topP: true, maxTokens: true, loadedModelInfo: false, timingsInResponse: false, deviceList: false, stop: true, seed: true)
        }
    }

    // MARK: Ключи (Keychain)

    public static func keyAccount(_ endpointID: String) -> String { "ai.endpoint." + endpointID }
    public func hasKey(_ endpointID: String) -> Bool { ((try? secrets.get(account: Self.keyAccount(endpointID))) ?? nil)?.isEmpty == false }
    public func setKey(_ key: String, endpointID: String) throws {
        if key.isEmpty { try secrets.delete(account: Self.keyAccount(endpointID)) } else { try secrets.set(key, account: Self.keyAccount(endpointID)) }
    }
    public func deleteKey(_ endpointID: String) { try? secrets.delete(account: Self.keyAccount(endpointID)) }

    // MARK: Ключи провайдеров поиска (Keychain)

    public func hasSearchKey(_ providerID: String) -> Bool { chat.searchKey(providerID) != nil }
    public func setSearchKey(_ key: String, providerID: String) throws {
        let account = AISearchProviderConfig.account(providerID)
        if key.isEmpty { try secrets.delete(account: account) } else { try secrets.set(key, account: account) }
    }
    public func deleteSearchKey(_ providerID: String) { try? secrets.delete(account: AISearchProviderConfig.account(providerID)) }

    // MARK: Транспорт

    public func transport(for e: AIEndpoint, serverID: UUID?) -> AIChatTransport? {
        switch e.access {
        case .viaSSH:
            guard let conn = connections.connection(for: serverID ?? e.serverID) else { return nil }
            return AISSHTransport(executor: conn, baseURL: e.baseURL, keyFile: e.remoteKeyFile)
        case .direct:
            let key = ((try? secrets.get(account: Self.keyAccount(e.id))) ?? nil)
            return AIDirectTransport(baseURL: e.baseURL, key: key)
        }
    }

    func backendFor(_ ref: AIEndpointRef) -> AIChatBackend? { backend(serverID: ref.server.id, endpointID: ref.endpoint.id) }

    func backend(serverID: UUID?, endpointID: String) -> AIChatBackend? {
        let sid = serverID
        let candidates = endpoints().filter { $0.endpoint.id == endpointID && (sid == nil || $0.server.id == sid) }
        guard let ref = candidates.first, let t = transport(for: ref.endpoint, serverID: ref.server.id) else { return nil }
        return AIChatBackend(transport: t, capabilities: Self.capabilities(for: ref.endpoint.kind), name: ref.endpoint.name, kind: ref.endpoint.kind)
    }

    /// Список моделей endpoint (и запоминание в реестре). Ошибка возвращается текстом, а не прячется.
    public func loadModels(_ ref: AIEndpointRef) async -> Result<[String], AIChatError> {
        guard let t = transport(for: ref.endpoint, serverID: ref.server.id) else { return .failure(.notConnected) }
        do {
            let list = try await t.listModels()
            studio(for: ref.server)?.cacheModels(list, endpointID: ref.endpoint.id)
            return .success(list)
        } catch let e as AIChatError { return .failure(e) } catch { return .failure(.network(error.localizedDescription)) }
    }

    // MARK: Производительность экземпляров

    /// Ответ в чате на endpoint экземпляра попадает в показатели этого экземпляра (только фактические данные ответа).
    func recordChat(_ c: AIConversation, _ m: AIChatMessage) {
        guard let eid = c.endpointID, let st = m.stats, st.completionTokens != nil || st.generationPerSecond != nil,
              let ref = endpoints().first(where: { $0.endpoint.id == eid && (c.serverID == nil || $0.server.id == c.serverID) }),
              let iid = ref.endpoint.instanceID, let inst = studio(for: ref.server)?.instance(iid) else { return }
        perf.record(AIPerfEntry(serverID: ref.server.id, instanceID: iid, instanceName: inst.name, model: c.model, source: .chat, promptTokens: st.promptTokens,
                                completionTokens: st.completionTokens, promptPerSecond: st.promptPerSecond, generationPerSecond: st.generationPerSecond,
                                seconds: st.seconds, finishReason: st.finishReason, firstTokenSeconds: st.firstTokenSeconds))
    }

    /// Тест экземпляра: один потоковый запрос с промптом заданного размера и выключенным кэшем промпта. Параллельно раз в секунду
    /// снимаются RAM и VRAM процесса. Нагрузочные тесты не запускаются одновременно.
    public func runPerformanceTest(serverID: UUID, instanceID: String, promptTokens: Int = 512, maxTokens: Int = 128) async -> Result<AIPerfEntry, AIRuntimeError> {
        guard perfRunning == nil else { return .failure(.invalid(L10n.t("ai.studio.perf.busy"))) }
        guard let conn = connections.connection(for: serverID) else { return .failure(.invalid(L10n.t("ai.chat.error.notConnected"))) }
        let bundle = admin.bundle(for: conn)
        guard let inst = bundle.studio.instance(instanceID), let ep = bundle.studio.endpoint(inst.endpointID) else { return .failure(.invalid(L10n.t("ai.studio.error.noInstance"))) }
        guard bundle.instances.status(instanceID).status == .running else { return .failure(.invalid(L10n.t("ai.studio.perf.needRunning"))) }
        guard let transport = transport(for: ep, serverID: serverID) else { return .failure(.invalid(L10n.t("ai.chat.error.noBackend"))) }
        perfRunning = instanceID
        defer { perfRunning = nil }
        let caps = Self.capabilities(for: ep.kind)
        let model = ep.cachedModels.first ?? "local"
        let body: Data
        do { body = try AIChatWire.body(model: model, turns: [AIChatTurn(role: .user, content: AIBenchmark.prompt(approxTokens: promptTokens))], params: AIChatParams(temperature: 0, maxTokens: maxTokens), capabilities: caps, disablePromptCache: true) }
        catch { return .failure(.invalid(error.localizedDescription)) }
        var peaks = AIPerfPeaks()
        peaks.add(bundle.instances.status(instanceID).snapshot)
        let controller = bundle.instances
        let sampler = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { break }
                peaks.add(await controller.refresh(instanceID))
            }
        }
        let outcome = await AIChatGenerator.run(transport: transport, body: body) { _, _ in }
        sampler.cancel()
        peaks.add(controller.status(instanceID).snapshot)
        guard outcome.status == .complete || outcome.status == .partial, outcome.stats.completionTokens != nil || outcome.stats.generationPerSecond != nil else {
            return .failure(.invalid(outcome.error ?? L10n.t("ai.chat.error.empty")))
        }
        let e = AIPerfEntry(serverID: serverID, instanceID: instanceID, instanceName: inst.name, model: model, source: .test, promptTokens: outcome.stats.promptTokens,
                            completionTokens: outcome.stats.completionTokens, promptPerSecond: outcome.stats.promptPerSecond, generationPerSecond: outcome.stats.generationPerSecond,
                            seconds: outcome.stats.seconds, peakRSSBytes: peaks.rssBytes, peakVRAMMiB: peaks.vramMiB, finishReason: outcome.stats.finishReason, firstTokenSeconds: outcome.stats.firstTokenSeconds)
        perf.record(e)
        return .success(e)
    }
}
