import Foundation
import Combine

/// Запись об одном запуске экземпляра: заданные параметры и то, что runtime подтвердил в журнале запуска.
/// История хранится по каждому запуску (PID + время старта), чтобы распределение слоёв и буферов можно было сравнивать.
public struct AILaunchRecord: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var instanceID: String
    public var serverID: UUID
    public var pid: Int?
    public var capturedAt: Date
    public var modelPath: String
    /// Заданное в конфигурации (не подтверждение): `-ngl`, `-c`, `-b`, `-ub`, `-t`, `-ctk`, `-ctv`.
    public var requested: [String: String]
    public var layout: AILaunchLayout

    public init(id: String, instanceID: String, serverID: UUID, pid: Int?, capturedAt: Date, modelPath: String, requested: [String: String], layout: AILaunchLayout) {
        self.id = id; self.instanceID = instanceID; self.serverID = serverID; self.pid = pid; self.capturedAt = capturedAt
        self.modelPath = modelPath; self.requested = requested; self.layout = layout
    }
}

@MainActor
public final class AILaunchStore: ObservableObject {
    public static let maxPerInstance = 20
    @Published public private(set) var records: [AILaunchRecord]
    private let store: JSONFileStore<[AILaunchRecord]>

    public init(url: URL) {
        store = JSONFileStore<[AILaunchRecord]>(url: url)
        records = store.loadOrNil() ?? []
    }

    /// Запись по запуску заменяется (повторный разбор того же запуска не создаёт дубликат).
    public func upsert(_ r: AILaunchRecord) {
        records.removeAll { $0.instanceID == r.instanceID && $0.id == r.id }
        records.insert(r, at: 0)
        var count = 0
        records.removeAll { rec in
            guard rec.instanceID == r.instanceID else { return false }
            count += 1
            return count > Self.maxPerInstance
        }
        try? store.save(records)
    }

    public func records(instanceID: String) -> [AILaunchRecord] { records.filter { $0.instanceID == instanceID }.sorted { $0.capturedAt > $1.capturedAt } }
    public func latest(instanceID: String) -> AILaunchRecord? { records(instanceID: instanceID).first }
    public func remove(instanceID: String) { records.removeAll { $0.instanceID == instanceID }; try? store.save(records) }
}
