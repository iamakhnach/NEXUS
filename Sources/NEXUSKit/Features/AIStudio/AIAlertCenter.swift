import Foundation
import Combine

/// Хранит активные предупреждения и недавние (снятые). Время «с» сохраняется, пока условие не исчезло.
/// Это только наблюдение: центр никаких действий над экземплярами не выполняет.
@MainActor
public final class AIAlertCenter: ObservableObject {
    public struct Entry: Identifiable, Equatable, Sendable {
        public var alert: AIAlert
        public var since: Date
        public var resolvedAt: Date?
        public var id: String { alert.id }
    }

    @Published public private(set) var active: [Entry] = []
    @Published public private(set) var recent: [Entry] = []
    public static let maxRecent = 50

    public init() {}

    public func update(_ alerts: [AIAlert], now: Date = Date()) {
        var next: [Entry] = []
        for a in alerts {
            if let old = active.first(where: { $0.id == a.id }) { next.append(Entry(alert: a, since: old.since)) }   // то же условие: время начала сохраняется
            else { next.append(Entry(alert: a, since: now)) }
        }
        let ids = Set(alerts.map(\.id))
        for old in active where !ids.contains(old.id) {
            var r = old; r.resolvedAt = now
            recent.insert(r, at: 0)
        }
        if recent.count > Self.maxRecent { recent.removeLast(recent.count - Self.maxRecent) }
        let sorted = next.sorted { ($0.alert.severity, $1.since) > ($1.alert.severity, $0.since) }
        if sorted != active { active = sorted }
    }

    public var highestSeverity: AIAlert.Severity? { active.map(\.alert.severity).max() }
    public func clearRecent() { recent = [] }
}
