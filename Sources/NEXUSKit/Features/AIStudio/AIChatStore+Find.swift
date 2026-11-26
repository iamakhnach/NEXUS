import Foundation

public struct AIChatSearchHit: Identifiable, Equatable, Sendable {
    public var message: AIChatMessage
    public var conversationTitle: String
    public var snippet: String
    public var id: String { message.id }
}

extension AIChatStore {
    /// Поиск по сообщениям всех диалогов с фильтрами. Результат ведёт к сообщению: `reveal` переключает диалог и ветку.
    public func findMessages(_ f: AIChatSearchFilter, limit: Int = 200) -> [AIChatSearchHit] {
        guard let db else { return [] }
        let found = (try? db.searchMessages(f, limit: limit)) ?? []
        let titles = Dictionary(((try? db.conversations()) ?? []).map { ($0.id, displayTitle($0)) }, uniquingKeysWith: { a, _ in a })
        return found.map { m in AIChatSearchHit(message: m, conversationTitle: titles[m.conversationID] ?? L10n.t("ai.chat.untitled"), snippet: Self.snippet(m.content.isEmpty ? m.reasoning : m.content, around: f.text)) }
    }

    /// Избранные сообщения всех диалогов.
    public func favorites() -> [AIChatSearchHit] { findMessages(AIChatSearchFilter(pinnedOnly: true), limit: 500) }

    public func knownModels() -> [String] { (try? db?.distinctModels()) ?? [] }

    static func snippet(_ text: String, around q: String, radius: Int = 60) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        let query = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let r = flat.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else { return String(flat.prefix(radius * 2)) }
        let lo = flat.index(r.lowerBound, offsetBy: -radius, limitedBy: flat.startIndex) ?? flat.startIndex
        let hi = flat.index(r.upperBound, offsetBy: radius, limitedBy: flat.endIndex) ?? flat.endIndex
        return (lo > flat.startIndex ? "…" : "") + String(flat[lo..<hi]) + (hi < flat.endIndex ? "…" : "")
    }
}
