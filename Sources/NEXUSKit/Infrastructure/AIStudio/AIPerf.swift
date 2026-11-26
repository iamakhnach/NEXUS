import Foundation
import Combine

/// Показатели одной генерации экземпляра. Только фактические данные: скорость и токены — из ответа сервера, RAM/VRAM — из замеров
/// во время запроса. Что сервер не прислал, остаётся пустым.
public struct AIPerfEntry: Codable, Identifiable, Equatable, Sendable {
    public enum Source: String, Codable, Sendable { case chat, test }
    public var id: UUID
    public var date: Date
    public var serverID: UUID?
    public var instanceID: String
    public var instanceName: String
    public var model: String
    public var source: Source
    public var promptTokens: Int?
    public var completionTokens: Int?
    public var promptPerSecond: Double?
    public var generationPerSecond: Double?
    public var seconds: Double?
    public var peakRSSBytes: UInt64?
    public var peakVRAMMiB: Double?
    public var finishReason: String?
    /// Время до первого токена (измерено приложением).
    public var firstTokenSeconds: Double?

    public init(id: UUID = UUID(), date: Date = Date(), serverID: UUID?, instanceID: String, instanceName: String, model: String, source: Source,
                promptTokens: Int? = nil, completionTokens: Int? = nil, promptPerSecond: Double? = nil, generationPerSecond: Double? = nil, seconds: Double? = nil,
                peakRSSBytes: UInt64? = nil, peakVRAMMiB: Double? = nil, finishReason: String? = nil, firstTokenSeconds: Double? = nil) {
        self.id = id; self.date = date; self.serverID = serverID; self.instanceID = instanceID; self.instanceName = instanceName; self.model = model; self.source = source
        self.promptTokens = promptTokens; self.completionTokens = completionTokens; self.promptPerSecond = promptPerSecond; self.generationPerSecond = generationPerSecond
        self.seconds = seconds; self.peakRSSBytes = peakRSSBytes; self.peakVRAMMiB = peakVRAMMiB; self.finishReason = finishReason; self.firstTokenSeconds = firstTokenSeconds
    }
}

/// Пики RAM и VRAM процесса экземпляра за время запроса.
public struct AIPerfPeaks: Equatable, Sendable {
    public var rssBytes: UInt64?
    public var vramMiB: Double?
    public init() {}
    public mutating func add(_ s: AISnapshot?) {
        guard let s else { return }
        if let r = s.process?.rssBytes { rssBytes = max(rssBytes ?? 0, r) }
        if let v = s.processVRAMMiB { vramMiB = max(vramMiB ?? 0, v) }
    }
}

@MainActor
public final class AIPerfStore: ObservableObject {
    public static let maxEntries = 500
    @Published public private(set) var entries: [AIPerfEntry]
    private let store: JSONFileStore<[AIPerfEntry]>

    public init(url: URL? = nil) {
        store = url.map { JSONFileStore<[AIPerfEntry]>(url: $0) } ?? JSONFileStore<[AIPerfEntry]>(fileName: "ai-perf.json")
        entries = store.loadOrNil() ?? []
    }

    public func record(_ e: AIPerfEntry) {
        entries.insert(e, at: 0)
        if entries.count > Self.maxEntries { entries.removeLast(entries.count - Self.maxEntries) }
        try? store.save(entries)
    }

    public func entries(instanceID: String) -> [AIPerfEntry] { entries.filter { $0.instanceID == instanceID } }

    public func delete(_ ids: Set<UUID>) { entries.removeAll { ids.contains($0.id) }; try? store.save(entries) }
    public func removeInstance(_ id: String) { entries.removeAll { $0.instanceID == id }; try? store.save(entries) }
    public func clear() { entries = []; try? store.save(entries) }
}
