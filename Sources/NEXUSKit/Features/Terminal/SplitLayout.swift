import Foundation

public enum SplitAxis: String, Codable, Sendable {
    /// Панели рядом (делит по ширине).
    case horizontal
    /// Панели друг под другом (делит по высоте).
    case vertical
}

/// Дерево разделения рабочей области вкладки. Лист — одна терминальная панель.
public indirect enum SplitNode: Codable, Equatable, Sendable {
    case pane(UUID)
    case split(axis: SplitAxis, ratio: Double, first: SplitNode, second: SplitNode)

    public static let maxPanes = 4
    public static let minRatio = 0.15
    public static let maxRatio = 0.85

    public var panes: [UUID] {
        switch self {
        case .pane(let id): return [id]
        case .split(_, _, let a, let b): return a.panes + b.panes
        }
    }

    public var count: Int { panes.count }
    public func contains(_ id: UUID) -> Bool { panes.contains(id) }

    /// Делит панель `id` на две; новая панель идёт второй. nil — нельзя (нет такой панели или уже 4).
    public func splitting(_ id: UUID, axis: SplitAxis, newPane: UUID) -> SplitNode? {
        guard count < Self.maxPanes, contains(id) else { return nil }
        return replacing(id) { .split(axis: axis, ratio: 0.5, first: .pane(id), second: .pane(newPane)) }
    }

    private func replacing(_ id: UUID, _ make: () -> SplitNode) -> SplitNode {
        switch self {
        case .pane(let p): return p == id ? make() : self
        case .split(let ax, let r, let a, let b): return .split(axis: ax, ratio: r, first: a.replacing(id, make), second: b.replacing(id, make))
        }
    }

    /// Убирает панель; соседняя занимает её место. nil — закрыта последняя панель.
    public func closing(_ id: UUID) -> SplitNode? {
        switch self {
        case .pane(let p): return p == id ? nil : self
        case .split(let ax, let r, let a, let b):
            let na = a.closing(id), nb = b.closing(id)
            switch (na, nb) {
            case (nil, nil): return nil
            case (nil, let x?): return x
            case (let x?, nil): return x
            case (let x?, let y?): return .split(axis: ax, ratio: r, first: x, second: y)
            }
        }
    }

    /// Меняет пропорцию разделителя по пути от корня (false — первый потомок, true — второй).
    public func settingRatio(path: [Bool], to ratio: Double) -> SplitNode {
        let clamped = Swift.min(Swift.max(ratio, Self.minRatio), Self.maxRatio)
        guard case .split(let ax, let r, let a, let b) = self else { return self }
        guard let step = path.first else { return .split(axis: ax, ratio: clamped, first: a, second: b) }
        let rest = Array(path.dropFirst())
        return step
            ? .split(axis: ax, ratio: r, first: a, second: b.settingRatio(path: rest, to: ratio))
            : .split(axis: ax, ratio: r, first: a.settingRatio(path: rest, to: ratio), second: b)
    }

    /// Следующая панель по кругу (для переключения клавишей).
    public func neighbor(of id: UUID, forward: Bool) -> UUID? {
        let list = panes
        guard let i = list.firstIndex(of: id), list.count > 1 else { return nil }
        return list[(i + (forward ? 1 : list.count - 1)) % list.count]
    }
}
