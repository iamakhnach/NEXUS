import Foundation

/// Дерево сообщений диалога. Корень — первое сообщение; у сообщения может быть несколько потомков (варианты ответа, правки, ветки).
/// Видимая переписка — путь от корня до `activeLeafID`.
public struct AIMessageTree: Sendable {
    public let all: [AIChatMessage]
    private let byID: [String: AIChatMessage]
    private let children: [String?: [AIChatMessage]]

    public init(_ messages: [AIChatMessage]) {
        let sorted = messages.sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt }
        all = sorted
        byID = Dictionary(sorted.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        children = Dictionary(grouping: sorted, by: { $0.parentID })
    }

    public func message(_ id: String?) -> AIChatMessage? { id.flatMap { byID[$0] } }
    public func children(of id: String?) -> [AIChatMessage] { children[id] ?? [] }

    /// Путь от корня до сообщения (включительно). Защита от циклов: повторно встреченное сообщение обрывает путь.
    public func path(to leaf: String?) -> [AIChatMessage] {
        var out: [AIChatMessage] = [], seen = Set<String>(), cur = leaf
        while let id = cur, let m = byID[id], seen.insert(id).inserted { out.append(m); cur = m.parentID }
        return out.reversed()
    }

    /// Самый глубокий потомок по самым свежим веткам — конец «естественной» ветки от сообщения.
    public func deepestLeaf(from id: String?) -> String? {
        var cur = id
        while let c = children(of: cur).last { cur = c.id }
        return cur
    }

    /// Варианты сообщения: все потомки его родителя той же роли (включая само сообщение), по времени создания.
    public func siblings(of m: AIChatMessage) -> [AIChatMessage] { children(of: m.parentID).filter { $0.role == m.role } }

    /// Позиция среди вариантов: (номер с 1, всего).
    public func variantPosition(of m: AIChatMessage) -> (index: Int, count: Int) {
        let s = siblings(of: m)
        return ((s.firstIndex { $0.id == m.id } ?? 0) + 1, max(s.count, 1))
    }

    /// Есть ли у сообщения альтернативные ветки (больше одного потомка у родителя).
    public func hasVariants(_ m: AIChatMessage) -> Bool { siblings(of: m).count > 1 }

    /// Сообщения, которые не лежат на активной ветке (для обзора веток).
    public func offPath(leaf: String?) -> [AIChatMessage] {
        let on = Set(path(to: leaf).map(\.id))
        return all.filter { !on.contains($0.id) }
    }

    /// Все потомки сообщения (для удаления/копирования ветки).
    public func descendants(of id: String) -> [AIChatMessage] {
        var out: [AIChatMessage] = [], queue = [id]
        while let q = queue.popLast() { for c in children(of: q) { out.append(c); queue.append(c.id) } }
        return out
    }
}

/// Склейка продолжения ответа: модель часто повторяет конец прежней части. Совпадающий хвост/начало удаляется, потерь нет.
public enum AIContinuation {
    /// - Returns: объединённый текст и длина прежней части (смещение, с которого начинается продолжение).
    public static func merge(previous: String, continuation: String, minOverlap: Int = 6, maxOverlap: Int = 400) -> (text: String, offset: Int) {
        let prev = Array(previous), next = Array(continuation)
        let upper = min(maxOverlap, prev.count, next.count)
        var k = upper
        while k >= minOverlap {
            if Array(prev.suffix(k)) == Array(next.prefix(k)) { return (previous + String(next.dropFirst(k)), prev.count) }
            k -= 1
        }
        return (previous + continuation, prev.count)
    }

    /// Текст, который просит продолжить ответ: служебная реплика пользователя, не сохраняемая в переписку.
    public static var prompt: String { L10n.t("ai.chat.continue.prompt") }
}
