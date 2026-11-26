import Foundation

/// Список сохранённых профилей серверов (без секретов).
@MainActor
public final class ServerStore: ObservableObject {
    @Published public private(set) var servers: [ServerProfile]
    private let store: JSONFileStore<[ServerProfile]>

    public init(store: JSONFileStore<[ServerProfile]>? = nil) {
        let s = store ?? JSONFileStore<[ServerProfile]>(fileName: "servers.json")
        self.store = s
        self.servers = s.loadOrNil() ?? []
    }

    public func server(id: UUID?) -> ServerProfile? {
        guard let id else { return nil }
        return servers.first { $0.id == id }
    }

    public func add(_ server: ServerProfile) {
        servers.append(server)
        persist()
    }

    public func update(_ server: ServerProfile) {
        guard let i = servers.firstIndex(where: { $0.id == server.id }) else { return }
        servers[i] = server
        persist()
    }

    public func remove(id: UUID) {
        servers.removeAll { $0.id == id }
        persist()
    }

    private func persist() {
        do { try store.save(servers) } catch { Log.storage.error("\(error.localizedDescription, privacy: .public)") }
    }
}

/// Фоновые операции (передача файлов, сценарии, подключения…).
/// Пока операций нет — их начнут добавлять следующие этапы.
public struct BackgroundOperation: Identifiable {
    public let id: UUID
    public var title: String
    public var progress: Double?

    public init(id: UUID = UUID(), title: String, progress: Double? = nil) {
        self.id = id; self.title = title; self.progress = progress
    }
}

@MainActor
public final class OperationsStore: ObservableObject {
    @Published public private(set) var operations: [BackgroundOperation] = []
    public init() {}

    public func add(_ op: BackgroundOperation) { operations.append(op) }
    public func remove(id: UUID) { operations.removeAll { $0.id == id } }
    public func update(id: UUID, title: String? = nil, progress: Double?) {
        guard let i = operations.firstIndex(where: { $0.id == id }) else { return }
        if let title { operations[i].title = title }
        operations[i].progress = progress
    }
}
