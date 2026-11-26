import Foundation

public enum DashboardCard: String, Codable, CaseIterable, Identifiable, Sendable {
    case cpu, memory, gpu, disks, network, temperature, processes
    public var id: String { rawValue }
    public var title: String { L10n.t("dashboard.card.\(rawValue)") }

    public var systemImage: String {
        switch self {
        case .cpu: return "cpu"
        case .memory: return "memorychip"
        case .gpu: return "display"
        case .disks: return "internaldrive"
        case .network: return "network"
        case .temperature: return "thermometer.medium"
        case .processes: return "list.number"
        }
    }

    /// Карточки, которые по умолчанию занимают две колонки.
    public static let defaultWide: Set<DashboardCard> = [.processes]
}

/// Раскладка Dashboard и интервал опроса. Сохраняется между запусками.
@MainActor
public final class DashboardStore: ObservableObject {
    public struct Persisted: Codable, Equatable {
        public var intervalSeconds: Double
        public var order: [DashboardCard]
        public var hidden: Set<DashboardCard>
        public var wide: Set<DashboardCard>

        public static let `default` = Persisted(
            intervalSeconds: 2, order: DashboardCard.allCases, hidden: [], wide: DashboardCard.defaultWide)

        public init(intervalSeconds: Double, order: [DashboardCard], hidden: Set<DashboardCard>, wide: Set<DashboardCard>) {
            self.intervalSeconds = intervalSeconds; self.order = order; self.hidden = hidden; self.wide = wide
        }

        enum CodingKeys: String, CodingKey { case intervalSeconds, order, hidden, wide }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Persisted.default
            intervalSeconds = try c.decodeIfPresent(Double.self, forKey: .intervalSeconds) ?? d.intervalSeconds
            // Неизвестные карточки отбрасываются, новые добавляются в конец.
            let decoded = (try? c.decodeIfPresent([String].self, forKey: .order)) ?? []
            let known = decoded.compactMap(DashboardCard.init(rawValue:))
            order = known + DashboardCard.allCases.filter { !known.contains($0) }
            hidden = Set(((try? c.decodeIfPresent([String].self, forKey: .hidden)) ?? []).compactMap(DashboardCard.init(rawValue:)))
            wide = Set(((try? c.decodeIfPresent([String].self, forKey: .wide)) ?? Array(d.wide.map(\.rawValue)))
                .compactMap(DashboardCard.init(rawValue:)))
            if !MonitoringService.intervals.contains(intervalSeconds) { intervalSeconds = d.intervalSeconds }
        }
    }

    @Published public private(set) var settings: Persisted
    private let store: JSONFileStore<Persisted>

    public init(store: JSONFileStore<Persisted>? = nil) {
        let s = store ?? JSONFileStore<Persisted>(fileName: "dashboard.json")
        self.store = s
        self.settings = s.loadOrNil() ?? .default
    }

    public var visibleCards: [DashboardCard] { settings.order.filter { !settings.hidden.contains($0) } }
    public var interval: Double { settings.intervalSeconds }

    public func isWide(_ c: DashboardCard) -> Bool { settings.wide.contains(c) }
    public func isHidden(_ c: DashboardCard) -> Bool { settings.hidden.contains(c) }

    public func setInterval(_ seconds: Double) {
        guard MonitoringService.intervals.contains(seconds) else { return }
        settings.intervalSeconds = seconds
        save()
    }

    public func setHidden(_ c: DashboardCard, _ hidden: Bool) {
        if hidden { settings.hidden.insert(c) } else { settings.hidden.remove(c) }
        save()
    }

    public func setWide(_ c: DashboardCard, _ wide: Bool) {
        if wide { settings.wide.insert(c) } else { settings.wide.remove(c) }
        save()
    }

    /// Переносит карточку на место другой (drag & drop).
    public func move(_ card: DashboardCard, before target: DashboardCard) {
        guard card != target, let from = settings.order.firstIndex(of: card) else { return }
        settings.order.remove(at: from)
        let to = settings.order.firstIndex(of: target) ?? settings.order.endIndex
        settings.order.insert(card, at: to)
        save()
    }

    public func move(_ card: DashboardCard, by offset: Int) {
        guard let i = settings.order.firstIndex(of: card) else { return }
        let j = min(max(i + offset, 0), settings.order.count - 1)
        guard i != j else { return }
        settings.order.swapAt(i, j)
        save()
    }

    public func resetLayout() {
        let interval = settings.intervalSeconds
        settings = .default
        settings.intervalSeconds = interval
        save()
    }

    private func save() {
        do { try store.save(settings) } catch { Log.storage.error("\(error.localizedDescription, privacy: .public)") }
    }
}
