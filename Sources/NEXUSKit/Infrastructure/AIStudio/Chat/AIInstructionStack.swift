import Foundation

/// Один раздел итогового системного сообщения.
public struct AIInstructionSection: Equatable, Sendable, Identifiable {
    public enum Layer: String, Sendable { case system, profile, chat, language, info, summary, search }
    public var id: String
    public var layer: Layer
    public var title: String
    public var text: String
    public var documentID: String?
    public init(id: String, layer: Layer, title: String, text: String, documentID: String?) { self.id = id; self.layer = layer; self.title = title; self.text = text; self.documentID = documentID }
}

public struct AIInstructionConflict: Equatable, Sendable, Identifiable {
    public var id: String { a + "|" + b + "|" + phrase }
    public var phrase: String
    public var a: String
    public var b: String
    public var note: String
}

/// Стек инструкций. Порядок: документы «системные» → документы профиля → документы чата → инструкция чата → язык → сводка → поиск.
/// Более поздние разделы приоритетнее при противоречии — это сказано и модели, и показано пользователю. Исходные документы не меняются:
/// стек только читает их и собирает итоговый текст.
public enum AIInstructionStack {
    public static func sections(documents: [AIDocument], global: [String], profileDocs: [String], chatDocs: [AIDocRef], chatPrompt: String, languageLines: [String],
                                info: String?, summary: String?, searchBlock: String?) -> [AIInstructionSection] {
        var out: [AIInstructionSection] = []
        var used = Set<String>()
        let byID = Dictionary(documents.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func add(_ ids: [String], _ layer: AIInstructionSection.Layer) {
            for id in ids {
                guard let d = byID[id], used.insert(id).inserted else { continue }   // один документ не вставляется дважды
                let t = d.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { out.append(AIInstructionSection(id: "doc:" + id, layer: layer, title: d.title, text: t, documentID: id)) }
            }
        }
        add(global, .system)
        add(profileDocs, .profile)
        add(chatDocs.filter(\.enabled).map(\.id), .chat)
        let cp = chatPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cp.isEmpty { out.append(AIInstructionSection(id: "chat", layer: .chat, title: L10n.t("ai.chat.stack.chatPrompt"), text: cp, documentID: nil)) }
        if !languageLines.isEmpty { out.append(AIInstructionSection(id: "lang", layer: .language, title: L10n.t("ai.chat.stack.language"), text: languageLines.joined(separator: "\n"), documentID: nil)) }
        if let s = summary, !s.isEmpty { out.append(AIInstructionSection(id: "summary", layer: .summary, title: L10n.t("ai.chat.stack.summary"), text: s, documentID: nil)) }
        if let i = info?.trimmingCharacters(in: .whitespacesAndNewlines), !i.isEmpty { out.append(AIInstructionSection(id: "info", layer: .info, title: L10n.t("ai.chat.stack.info"), text: i, documentID: nil)) }
        if let s = searchBlock, !s.isEmpty { out.append(AIInstructionSection(id: "search", layer: .search, title: L10n.t("ai.chat.stack.search"), text: s, documentID: nil)) }
        return out
    }

    /// Итоговый текст системного сообщения (nil — инструкций нет).
    public static func compose(_ sections: [AIInstructionSection]) -> String? {
        guard !sections.isEmpty else { return nil }
        if sections.count == 1 { return sections[0].text }
        let head = L10n.t("ai.chat.stack.priority")
        return head + "\n\n" + sections.map { "## \($0.title)\n\($0.text)" }.joined(separator: "\n\n")
    }

    // MARK: Противоречия

    /// Эвристика: ищет директивы «всегда X» / «никогда X» (и английские always/never) с одинаковым X в разных разделах, а также разные языки ответа.
    /// Это подсказка пользователю, а не доказательство: модель решает по тексту сама. Ложные срабатывания возможны, пропуски — тоже.
    public static func conflicts(_ sections: [AIInstructionSection]) -> [AIInstructionConflict] {
        struct Dir { var polarity: Bool; var phrase: String; var section: String }
        var dirs: [Dir] = []
        let patterns: [(String, Bool)] = [
            (#"(?:всегда|обязательно|необходимо|нужно)\s+([^.\n,;]{3,60})"#, true),
            (#"(?:никогда|запрещено|нельзя|не\s+(?:используй|применяй|добавляй|пиши|делай))\s+([^.\n,;]{3,60})"#, false),
            (#"\balways\s+([^.\n,;]{3,60})"#, true),
            (#"\bnever\s+([^.\n,;]{3,60})"#, false),
        ]
        for s in sections where s.layer != .summary && s.layer != .info {
            for line in s.text.components(separatedBy: "\n") {
                let l = line.lowercased()
                for (pat, pol) in patterns {
                    guard let re = try? NSRegularExpression(pattern: pat) else { continue }
                    let ns = l as NSString
                    re.enumerateMatches(in: l, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
                        guard let m, m.numberOfRanges > 1 else { return }
                        dirs.append(Dir(polarity: pol, phrase: normalize(ns.substring(with: m.range(at: 1))), section: s.title))
                    }
                }
            }
        }
        var out: [AIInstructionConflict] = []
        for (i, x) in dirs.enumerated() {
            for y in dirs[(i + 1)...] where x.polarity != y.polarity && x.section != y.section && related(x.phrase, y.phrase) {
                let c = AIInstructionConflict(phrase: x.phrase, a: x.section, b: y.section, note: L10n.t("ai.chat.conflict.note", x.phrase, x.section, y.section))
                if !out.contains(where: { $0.id == c.id }) { out.append(c) }
            }
        }
        out += languageConflicts(sections)
        return out
    }

    /// Фразы относятся к одному и тому же, если значимые слова одной входят в другую (и их не меньше двух) или совпадают целиком.
    static func related(_ a: String, _ b: String) -> Bool {
        func tokens(_ p: String) -> Set<String> { Set(p.split(separator: " ").map(String.init).filter { $0.count > 3 }) }
        let x = tokens(a), y = tokens(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        let (small, big) = x.count <= y.count ? (x, y) : (y, x)
        return small.count >= 2 && small.isSubset(of: big)
    }

    private static func normalize(_ s: String) -> String {
        s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    private static let languageMarkers: [(String, [String])] = [
        ("ru", ["отвечай на русском", "отвечать на русском", "answer in russian", "respond in russian", "reply in russian"]),
        ("en", ["отвечай на английском", "отвечать на английском", "answer in english", "respond in english", "reply in english"]),
        ("ja", ["отвечай на японском", "отвечать на японском", "answer in japanese", "respond in japanese", "reply in japanese"]),
    ]

    private static func languageConflicts(_ sections: [AIInstructionSection]) -> [AIInstructionConflict] {
        var found: [(String, String)] = []   // (язык, раздел)
        for s in sections {
            let l = s.text.lowercased()
            for (code, marks) in languageMarkers where marks.contains(where: { l.contains($0) }) { found.append((code, s.title)) }
        }
        var out: [AIInstructionConflict] = []
        for (i, x) in found.enumerated() {
            for y in found[(i + 1)...] where x.0 != y.0 && x.1 != y.1 || (x.0 != y.0 && x.1 == y.1) {
                out.append(AIInstructionConflict(phrase: "язык ответа", a: x.1, b: y.1, note: L10n.t("ai.chat.conflict.language", x.1, y.1)))
            }
        }
        return out
    }

    // MARK: Язык рассуждения и ответа

    /// Только инструкции модели: гарантии, что скрытое рассуждение пойдёт именно на этом языке, нет и приложение этого не утверждает.
    public static func languageLines(thinking: String, answer: String, enabled: Bool, languages: [AILanguage], custom: [String: String] = [:]) -> [String] {
        guard enabled else { return [] }
        func name(_ code: String) -> String? {
            if code == "auto" || code.isEmpty { return nil }
            if let l = languages.first(where: { $0.code == code }) { return l.name }
            return code   // произвольный язык: пользователь ввёл его название
        }
        var out: [String] = []
        if let a = name(answer) { out.append(L10n.t("ai.chat.lang.answer", a)) }
        if let t = name(thinking) { out.append(L10n.t("ai.chat.lang.thinking", t)) }
        return out
    }
}
