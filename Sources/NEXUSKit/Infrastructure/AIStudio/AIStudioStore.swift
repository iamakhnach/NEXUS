import Foundation
import Combine

/// Перенос данных прежнего раздела («профиль = модель = процесс = endpoint») в раздельные сущности.
/// Идентификатор профиля становится идентификатором экземпляра, поэтому каталог состояния на сервере и уже запущенный
/// процесс остаются теми же: после обновления приложения модель не нужно перезапускать.
public enum AIStudioMigration {
    public static func migrate(profiles: [AIModelProfile], serverID: UUID) -> AIStudioRegistry {
        var reg = AIStudioRegistry(migratedFromLegacy: true)
        for p in profiles {
            // Runtime: один на уникальный путь к llama-server.
            let runtimeID: String
            if let r = reg.runtimes.first(where: { $0.binaryPath == p.binaryPath && $0.cliPath == p.cliPath }) {
                runtimeID = r.id
            } else {
                runtimeID = "rt-\(reg.runtimes.count + 1)"
                reg.runtimes.append(AIRuntimeInstall(id: runtimeID, serverID: serverID, kind: .llamaCpp, name: "llama.cpp", binaryPath: p.binaryPath, cliPath: p.cliPath))
            }
            let artifact = AIModelArtifact(serverID: serverID, path: p.modelPath, source: .manual)
            if !reg.artifacts.contains(where: { $0.id == artifact.id }) { reg.artifacts.append(artifact) }
            var values = ["-ngl": String(p.gpuLayers), "-c": String(p.contextSize), "-b": String(p.batchSize), "-ub": String(p.ubatchSize),
                          "-ctk": p.cacheTypeK, "-ctv": p.cacheTypeV]
            if p.threads > 0 { values["-t"] = String(p.threads) }
            if let tb = p.threadsBatch { values["-tb"] = String(tb) }
            let config = AILaunchConfig(id: "cfg-" + p.id, name: p.name, values: values, extraArgs: p.extraArgs,
                                        startTimeoutSeconds: p.startTimeoutSeconds, stopTimeoutSeconds: p.stopTimeoutSeconds)
            reg.configs.append(config)
            let inst = AIInstance(id: p.id, name: p.name, serverID: serverID, artifactID: artifact.id, configID: config.id, runtimeID: runtimeID,
                                  host: p.host, port: p.port, apiKeyFile: p.apiKeyFile)
            reg.instances.append(inst)
            reg.endpoints.append(AIEndpoint(id: inst.endpointID, name: p.name, serverID: serverID, kind: .llamaCpp, baseURL: p.baseURL + "/v1", access: .viaSSH, remoteKeyFile: p.apiKeyFile, instanceID: inst.id))
            if !reg.searchPaths.contains(p.modelsRoot) { reg.searchPaths.append(p.modelsRoot) }
        }
        return reg
    }
}

/// Реестр AI Studio одного сервера: сущности, проверки целостности (порты, ссылки), сохранение.
@MainActor
public final class AIStudioStore: ObservableObject {
    @Published public private(set) var registry: AIStudioRegistry
    public let serverID: UUID
    /// Адрес сервера: подставляется в адрес API, когда экземпляр слушает на всех интерфейсах.
    public let serverHost: String
    private let store: JSONFileStore<AIStudioRegistry>

    /// - Parameters:
    ///   - storeURL: файл реестра; если его нет — берутся данные прежнего раздела из `legacyURL`.
    public init(serverID: UUID, serverHost: String, storeURL: URL, legacyURL: URL? = nil) {
        self.serverID = serverID; self.serverHost = serverHost
        store = JSONFileStore<AIStudioRegistry>(url: storeURL)
        if let r = store.loadOrNil() {
            registry = r
        } else if let legacyURL, let old = JSONFileStore<AIPersisted>(url: legacyURL).loadOrNil(), !old.profiles.isEmpty {
            registry = AIStudioMigration.migrate(profiles: old.profiles, serverID: serverID)
            try? store.save(registry)
        } else {
            registry = AIStudioRegistry()
        }
    }

    private func save() { try? store.save(registry) }

    // MARK: Поиск

    public func artifact(_ id: String) -> AIModelArtifact? { registry.artifacts.first { $0.id == id } }
    public func config(_ id: String) -> AILaunchConfig? { registry.configs.first { $0.id == id } }
    public func runtime(_ id: String) -> AIRuntimeInstall? { registry.runtimes.first { $0.id == id } }
    public func instance(_ id: String) -> AIInstance? { registry.instances.first { $0.id == id } }
    public func endpoint(_ id: String) -> AIEndpoint? { registry.endpoints.first { $0.id == id } }

    public func instances(using artifactID: String) -> [AIInstance] { registry.instances.filter { $0.artifactID == artifactID } }

    /// Описание запуска экземпляра по его составным частям.
    public func launchSpec(for instanceID: String) throws -> AILaunchSpec {
        guard let i = instance(instanceID) else { throw AIRuntimeError.invalid(L10n.t("ai.studio.error.noInstance")) }
        guard let a = artifact(i.artifactID) else { throw AIRuntimeError.invalid(L10n.t("ai.studio.error.noArtifact")) }
        guard let c = config(i.configID) else { throw AIRuntimeError.invalid(L10n.t("ai.studio.error.noConfig")) }
        guard let r = runtime(i.runtimeID) else { throw AIRuntimeError.invalid(L10n.t("ai.studio.error.noRuntime")) }
        return try AIRuntimes.runtime(for: r.kind).launchSpec(instance: i, artifact: a, config: c, install: r)
    }

    // MARK: Runtime

    @discardableResult
    public func saveRuntime(_ r: AIRuntimeInstall) -> String? {
        guard RemotePath.isValid(r.binaryPath), RemotePath.isValid(r.cliPath) else { return L10n.t("ai.profile.error.path", L10n.t("ai.studio.runtime")) }
        if r.name.trimmingCharacters(in: .whitespaces).isEmpty { return L10n.t("ai.profile.error.name") }
        if let other = registry.runtimes.first(where: { $0.id != r.id && $0.binaryPath == r.binaryPath }) { return L10n.t("ai.studio.error.runtimeExists", other.name) }
        if let i = registry.runtimes.firstIndex(where: { $0.id == r.id }) { registry.runtimes[i] = r } else { registry.runtimes.append(r) }
        save()
        return nil
    }

    public func newID(_ prefix: String) -> String { prefix + UUID().uuidString.prefix(8).lowercased() }

    @discardableResult
    public func removeRuntime(_ id: String) -> String? {
        if let i = registry.instances.first(where: { $0.runtimeID == id }) { return L10n.t("ai.studio.error.inUse", i.name) }
        registry.runtimes.removeAll { $0.id == id }; save(); return nil
    }

    // MARK: Модели

    /// Слияние результата обнаружения: найденные добавляются или обновляются, вручную добавленные не теряются,
    /// не найденные в просканированных каталогах помечаются отсутствующими (а не удаляются — на них могут ссылаться экземпляры).
    public func mergeDiscovered(_ found: [AIModelArtifact], scannedRoots: [String]) {
        var byID = Dictionary(uniqueKeysWithValues: registry.artifacts.map { ($0.id, $0) })
        for var f in found {
            if let old = byID[f.id] {
                f.source = old.source == .manual ? .manual : .discovered
                if f.metadata == nil && f.metadataError == nil { f.metadata = old.metadata; f.metadataError = old.metadataError }
            }
            f.missing = false
            byID[f.id] = f
        }
        let foundIDs = Set(found.map(\.id))
        for (id, a) in byID where !foundIDs.contains(id) {
            if scannedRoots.contains(where: { a.path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }) { var m = a; m.missing = true; byID[id] = m }
        }
        registry.artifacts = byID.values.sorted { $0.path < $1.path }
        save()
    }

    @discardableResult
    public func addManualArtifact(path: String) -> String? {
        guard RemotePath.isValid(path), path.lowercased().hasSuffix(".gguf") else { return L10n.t("ai.studio.error.manualPath") }
        let a = AIModelArtifact(serverID: serverID, path: path, source: .manual)
        if registry.artifacts.contains(where: { $0.id == a.id }) { return L10n.t("ai.studio.error.artifactExists") }
        registry.artifacts.append(a)
        registry.artifacts.sort { $0.path < $1.path }
        save()
        return nil
    }

    public func updateArtifact(_ a: AIModelArtifact) {
        if let i = registry.artifacts.firstIndex(where: { $0.id == a.id }) { registry.artifacts[i] = a; save() }
    }

    @discardableResult
    public func removeArtifact(_ id: String) -> String? {
        if let i = instances(using: id).first { return L10n.t("ai.studio.error.inUse", i.name) }
        registry.artifacts.removeAll { $0.id == id }; save(); return nil
    }

    public func setSearchPaths(_ paths: [String]) {
        registry.searchPaths = paths.filter { RemotePath.isValid($0) }
        save()
    }

    // MARK: Конфигурации

    @discardableResult
    public func saveConfig(_ c: AILaunchConfig) -> String? {
        if c.name.trimmingCharacters(in: .whitespaces).isEmpty { return L10n.t("ai.profile.error.name") }
        let rt = AIRuntimes.runtime(for: c.runtime)
        for (flag, value) in c.values {
            guard let d = rt.parameters.first(where: { $0.flag == flag }) else { return L10n.t("ai.studio.error.unknownParam", flag) }
            switch d.kind {
            case .int(let lo, let hi): if Int(value).map({ (lo...hi).contains($0) }) != true { return L10n.t("ai.studio.error.paramValue", flag, value) }
            case .choice(let l): if !l.contains(value) { return L10n.t("ai.studio.error.paramValue", flag, value) }
            case .flag: if value != "on" && value != "off" { return L10n.t("ai.studio.error.paramValue", flag, value) }
            }
        }
        if let i = registry.configs.firstIndex(where: { $0.id == c.id }) { registry.configs[i] = c } else { registry.configs.append(c) }
        save()
        return nil
    }

    @discardableResult
    public func removeConfig(_ id: String) -> String? {
        if let i = registry.instances.first(where: { $0.configID == id }) { return L10n.t("ai.studio.error.inUse", i.name) }
        registry.configs.removeAll { $0.id == id }; save(); return nil
    }

    /// Включает метрики runtime в конфигурации. Ничего не перезапускает: изменение вступит в силу при следующем запуске экземпляра.
    /// Возвращает экземпляры, использующие эту конфигурацию (для предупреждения пользователю).
    @discardableResult
    public func enableMetrics(configID: String) -> [AIInstance] {
        guard var c = config(configID) else { return [] }
        c.values["--metrics"] = "on"
        _ = saveConfig(c)
        return registry.instances.filter { $0.configID == configID }
    }

    // MARK: Экземпляры

    /// Порт занят другим экземпляром этого сервера (подстановочные адреса 0.0.0.0 и :: пересекаются с любым).
    public func portConflict(host: String, port: Int, excluding id: String? = nil) -> AIInstance? {
        func wild(_ h: String) -> Bool { h == "0.0.0.0" || h == "::" || h == "*" }
        return registry.instances.first { $0.id != id && $0.port == port && ($0.host == host || wild($0.host) || wild(host)) }
    }

    public func nextFreePort(from start: Int = 8080, host: String) -> Int {
        var p = max(1024, start)
        while portConflict(host: host, port: p) != nil && p < 65535 { p += 1 }
        return p
    }

    /// Создаёт экземпляр и его endpoint. Проверяет ссылки, порт и параметры запуска.
    public func createInstance(name: String, artifactID: String, configID: String, runtimeID: String, host: String, port: Int, apiKeyFile: String) -> Result<AIInstance, AIRuntimeError> {
        let inst = AIInstance(id: newID("i-"), name: name, serverID: serverID, artifactID: artifactID, configID: configID, runtimeID: runtimeID, host: host, port: port, apiKeyFile: apiKeyFile)
        if let e = validate(inst) { return .failure(.invalid(e)) }
        registry.instances.append(inst)
        registry.endpoints.append(endpoint(for: inst))
        save()
        return .success(inst)
    }

    @discardableResult
    public func updateInstance(_ inst: AIInstance) -> String? {
        if let e = validate(inst) { return e }
        guard let i = registry.instances.firstIndex(where: { $0.id == inst.id }) else { return L10n.t("ai.studio.error.noInstance") }
        registry.instances[i] = inst
        let ep = endpoint(for: inst)
        if let k = registry.endpoints.firstIndex(where: { $0.id == ep.id }) {
            var merged = ep; merged.keyAccount = registry.endpoints[k].keyAccount; merged.cachedModels = registry.endpoints[k].cachedModels
            registry.endpoints[k] = merged
        } else { registry.endpoints.append(ep) }
        save()
        return nil
    }

    public func removeInstance(_ id: String) {
        registry.instances.removeAll { $0.id == id }
        registry.endpoints.removeAll { $0.instanceID == id }
        save()
    }

    private func validate(_ i: AIInstance) -> String? {
        if i.name.trimmingCharacters(in: .whitespaces).isEmpty { return L10n.t("ai.profile.error.name") }
        if let other = portConflict(host: i.host, port: i.port, excluding: i.id) { return L10n.t("ai.studio.error.portUsed", other.name) }
        do {
            guard let a = artifact(i.artifactID) else { return L10n.t("ai.studio.error.noArtifact") }
            guard let c = config(i.configID) else { return L10n.t("ai.studio.error.noConfig") }
            guard let r = runtime(i.runtimeID) else { return L10n.t("ai.studio.error.noRuntime") }
            _ = try AIRuntimes.runtime(for: r.kind).launchSpec(instance: i, artifact: a, config: c, install: r)
        } catch { return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
        return nil
    }

    private func endpoint(for i: AIInstance) -> AIEndpoint {
        let h = (i.host == "0.0.0.0" || i.host == "::" || i.host == "*") ? serverHost : i.host
        return AIEndpoint(id: i.endpointID, name: i.name, serverID: serverID, kind: .llamaCpp, baseURL: "http://\(h.contains(":") ? "[\(h)]" : h):\(i.port)/v1", access: .viaSSH, remoteKeyFile: i.apiKeyFile, instanceID: i.id)
    }

    // MARK: Endpoint

    /// Сохраняет внешний endpoint (не принадлежащий экземпляру). Ключ в реестр не попадает.
    @discardableResult
    public func saveEndpoint(_ e: AIEndpoint) -> String? {
        if e.name.trimmingCharacters(in: .whitespaces).isEmpty { return L10n.t("ai.profile.error.name") }
        guard let u = URL(string: e.baseURL), let s = u.scheme?.lowercased(), s == "http" || s == "https", u.host?.isEmpty == false else { return L10n.t("ai.studio.error.url") }
        if let i = registry.endpoints.firstIndex(where: { $0.id == e.id }) { registry.endpoints[i] = e } else { registry.endpoints.append(e) }
        save()
        return nil
    }

    @discardableResult
    public func removeEndpoint(_ id: String) -> String? {
        if let e = endpoint(id), e.instanceID != nil { return L10n.t("ai.studio.error.endpointOwned") }
        registry.endpoints.removeAll { $0.id == id }; save(); return nil
    }

    public func cacheModels(_ ids: [String], endpointID: String) {
        if let i = registry.endpoints.firstIndex(where: { $0.id == endpointID }), registry.endpoints[i].cachedModels != ids { registry.endpoints[i].cachedModels = ids; save() }
    }
}
