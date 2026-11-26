import Foundation

/// Экспорт и импорт диалогов. В файлы не попадают ключи и секреты: их нет ни в диалоге, ни в сообщениях.
public enum AIChatExport {
    public static let formatVersion = 1
    public static let maxImportBytes = 100 * 1024 * 1024
    public static let maxImportMessages = 100_000

    public struct Options: Equatable, Sendable {
        public var allBranches = false
        public var includeReasoning = false
        public var includeStats = false
        public var includeRequestInfo = false
        public init(allBranches: Bool = false, includeReasoning: Bool = false, includeStats: Bool = false, includeRequestInfo: Bool = false) {
            self.allBranches = allBranches; self.includeReasoning = includeReasoning; self.includeStats = includeStats; self.includeRequestInfo = includeRequestInfo
        }
    }

    public struct Bundle: Codable {
        public var format = "nexus-chat"
        public var version = AIChatExport.formatVersion
        public var exportedAt = Date()
        public var conversation: AIConversation
        public var messages: [AIChatMessage]
        public var summaries: [AISummary]
        public var attachments: [AIAttachment]
    }

    public enum ImportError: Error, LocalizedError, Equatable {
        case tooLarge, notAChat, newerVersion(Int), empty, corrupt
        public var errorDescription: String? {
            switch self {
            case .tooLarge: return L10n.t("ai.chat.import.tooLarge")
            case .notAChat: return L10n.t("ai.chat.import.notAChat")
            case .newerVersion(let v): return L10n.t("ai.chat.import.newer", v)
            case .empty: return L10n.t("ai.chat.import.empty")
            case .corrupt: return L10n.t("ai.chat.import.corrupt")
            }
        }
    }

    // MARK: Markdown

    private static func stamp(_ d: Date?) -> String? {
        guard let d else { return nil }
        let f = DateFormatter(); f.locale = Locale(identifier: "ru_RU"); f.dateFormat = "dd.MM.yyyy HH:mm:ss"
        return f.string(from: d)
    }

    public static func markdown(conversation c: AIConversation, messages all: [AIChatMessage], options o: Options = Options(), exportedAt: Date = Date()) -> String {
        let tree = AIMessageTree(all)
        let title = c.title.isEmpty ? L10n.t("ai.chat.untitled") : c.title
        var out = ["# " + title, "", "> " + L10n.t("ai.chat.export.head", c.model.isEmpty ? "—" : c.model, stamp(exportedAt) ?? ""), ""]
        func render(_ m: AIChatMessage) {
            let who = m.role == .user ? L10n.t("ai.chat.export.user") : L10n.t("ai.chat.export.assistant")
            out.append("## " + [who, m.role == .assistant ? m.model : nil, stamp(m.role == .user ? (m.sentAt ?? m.createdAt) : (m.genStartedAt ?? m.createdAt))].compactMap { $0 }.joined(separator: " · "))
            out.append("")
            for q in m.quotes {
                out.append(contentsOf: q.text.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 })
                if !q.comment.isEmpty { out.append("> — " + q.comment) }
                out.append("")
            }
            if o.includeReasoning, !m.reasoning.isEmpty {
                out.append("<details><summary>" + L10n.t("ai.chat.reasoning") + "</summary>"); out.append(""); out.append(m.reasoning); out.append(""); out.append("</details>"); out.append("")
            }
            if !m.content.isEmpty { out.append(m.content); out.append("") }
            if m.status != .complete && m.role == .assistant { out.append("_(" + m.status.title + ")_"); out.append("") }
            if o.includeStats, let s = m.stats {
                var parts: [String] = []
                if let p = s.promptTokens { parts.append("prompt \(p)") }
                if let c = s.completionTokens { parts.append("completion \(c)") }
                if let g = s.generationPerSecond { parts.append(String(format: "%.1f tok/s", g)) }
                if let t = s.seconds { parts.append(String(format: "%.2f s", t)) }
                if let f = s.finishReason { parts.append(f) }
                if !parts.isEmpty { out.append("_" + parts.joined(separator: " · ") + "_"); out.append("") }
            }
            if o.includeRequestInfo, let meta = m.meta {
                var parts: [String] = []
                if let e = meta.endpointName { parts.append(e) }
                if let p = meta.profileName { parts.append(p) }
                if !meta.documents.isEmpty { parts.append(meta.documents.joined(separator: ", ")) }
                if let r = meta.reasoning { parts.append(r) }
                if !meta.params.isEmpty { parts.append(meta.params.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")) }
                if !parts.isEmpty { out.append("_" + parts.joined(separator: " · ") + "_"); out.append("") }
            }
            if let src = m.meta?.sources, !src.isEmpty {
                for s in src { out.append("[\(s.index)] \(s.title) — \(s.url)") }
                out.append("")
            }
        }
        if o.allBranches {
            let leaves = all.filter { tree.children(of: $0.id).isEmpty }
            if leaves.count <= 1 { tree.path(to: leaves.first?.id).forEach(render) }
            else {
                var seen = Set<String>()
                for (i, leaf) in leaves.enumerated() {
                    out.append("---"); out.append(""); out.append("# " + L10n.t("ai.chat.export.branch", i + 1)); out.append("")
                    for m in tree.path(to: leaf.id) where seen.insert(m.id).inserted || i == 0 { render(m) }
                }
            }
        } else {
            tree.path(to: c.activeLeafID).forEach(render)
        }
        return out.joined(separator: "\n")
    }

    // MARK: JSON

    public static func json(conversation c: AIConversation, messages: [AIChatMessage], summaries: [AISummary] = [], attachments: [AIAttachment] = [], options o: Options = Options()) throws -> Data {
        var conv = c
        conv.draft = ""
        var msgs = messages
        if !o.includeStats { for i in msgs.indices { msgs[i].stats = nil } }
        if !o.includeRequestInfo { for i in msgs.indices { msgs[i].meta = nil } }
        if !o.includeReasoning { for i in msgs.indices { msgs[i].reasoning = "" } }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(Bundle(conversation: conv, messages: msgs, summaries: summaries, attachments: attachments))
    }

    /// Разбор файла JSON. Идентификаторы заменяются новыми, поэтому импорт не затирает существующие диалоги и не конфликтует с ними.
    public static func importJSON(_ data: Data, now: Date = Date()) throws -> Bundle {
        guard data.count <= maxImportBytes else { throw ImportError.tooLarge }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        guard let probe = try? JSONSerialization.jsonObject(with: data) as? [String: Any], probe["format"] as? String == "nexus-chat" else { throw ImportError.notAChat }
        if let v = probe["version"] as? Int, v > formatVersion { throw ImportError.newerVersion(v) }
        guard var b = try? dec.decode(Bundle.self, from: data) else { throw ImportError.corrupt }
        guard !b.messages.isEmpty else { throw ImportError.empty }
        guard b.messages.count <= maxImportMessages else { throw ImportError.tooLarge }
        var idMap: [String: String] = [:]
        for m in b.messages { idMap[m.id] = UUID().uuidString }
        let convID = UUID().uuidString
        b.messages = b.messages.map { m in
            var n = m
            n.id = idMap[m.id]!; n.conversationID = convID
            n.parentID = m.parentID.flatMap { idMap[$0] }
            n.quotes = m.quotes.map { q in var x = q; x.messageID = idMap[q.messageID] ?? q.messageID; return x }
            n.attachmentIDs = []
            if n.status == .streaming { n.status = .partial }
            return n
        }
        b.summaries = b.summaries.compactMap { s in
            guard let cover = idMap[s.coversUntilMessageID] else { return nil }
            var n = s; n.id = UUID().uuidString; n.conversationID = convID; n.coversUntilMessageID = cover; return n
        }
        b.attachments = []
        var c = b.conversation
        c.id = convID
        c.activeLeafID = c.activeLeafID.flatMap { idMap[$0] } ?? AIMessageTree(b.messages).deepestLeaf(from: nil)
        c.contextResetAfterID = c.contextResetAfterID.flatMap { idMap[$0] }
        c.draft = ""
        c.title = c.title.isEmpty ? L10n.t("ai.chat.import.title") : c.title
        c.createdAt = now; c.updatedAt = now
        b.conversation = c
        return b
    }

    /// Импорт из Markdown, созданного этим приложением (или записанного по тем же правилам): разделы «## Пользователь» и «## Ассистент».
    public static func importMarkdown(_ text: String, now: Date = Date()) throws -> Bundle {
        guard text.utf8.count <= maxImportBytes else { throw ImportError.tooLarge }
        let user = L10n.t("ai.chat.export.user"), assistant = L10n.t("ai.chat.export.assistant")
        var title = "", msgs: [AIChatMessage] = []
        var role: AIChatRole?, buf: [String] = [], model: String?
        let convID = UUID().uuidString
        func flush() {
            guard let r = role else { return }
            let body = buf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return }
            msgs.append(AIChatMessage(conversationID: convID, role: r, content: body, model: r == .assistant ? model : nil, createdAt: now.addingTimeInterval(Double(msgs.count) * 0.001), parentID: msgs.last?.id))
        }
        for line in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            if line.hasPrefix("# "), title.isEmpty, msgs.isEmpty, role == nil { title = String(line.dropFirst(2)); continue }
            if line.hasPrefix("## ") {
                let head = String(line.dropFirst(3))
                let parts = head.components(separatedBy: " · ")
                if parts[0] == user || parts[0] == assistant {
                    flush(); buf = []
                    role = parts[0] == user ? .user : .assistant
                    model = parts[0] == assistant && parts.count > 2 ? parts[1] : nil
                    continue
                }
            }
            if role != nil { buf.append(line) }
        }
        flush()
        guard !msgs.isEmpty else { throw ImportError.notAChat }
        var c = AIConversation(id: convID, title: title.isEmpty ? L10n.t("ai.chat.import.title") : title, createdAt: now, updatedAt: now)
        c.activeLeafID = msgs.last?.id
        c.model = msgs.last { $0.role == .assistant }?.model ?? ""
        return Bundle(conversation: c, messages: msgs, summaries: [], attachments: [])
    }

    // MARK: Технические показатели

    private static func csv(_ s: String) -> String { s.contains(",") || s.contains("\"") || s.contains("\n") ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s }

    /// Показатели всех ответов диалога (CSV). Только числа и служебные значения, без текста сообщений.
    public static func statsCSV(conversation c: AIConversation, messages: [AIChatMessage]) -> String {
        var rows = ["conversation,message_id,time,model,status,finish_reason,prompt_tokens,completion_tokens,ttft_s,total_s,prompt_tps,generation_tps,cached_tokens"]
        let iso = ISO8601DateFormatter()
        for m in messages where m.role == .assistant {
            let s = m.stats
            func n(_ v: Double?) -> String { v.map { String(format: "%.4f", $0) } ?? "" }
            var cols: [String] = []
            cols.append(csv(c.title)); cols.append(m.id); cols.append(iso.string(from: m.genStartedAt ?? m.createdAt)); cols.append(csv(m.model ?? "")); cols.append(m.status.rawValue)
            cols.append(csv(s?.finishReason ?? ""))
            cols.append(s?.promptTokens.map { String($0) } ?? ""); cols.append(s?.completionTokens.map { String($0) } ?? "")
            cols.append(n(s?.firstTokenSeconds)); cols.append(n(s?.seconds)); cols.append(n(s?.promptPerSecond)); cols.append(n(s?.generationPerSecond))
            cols.append(s?.cachedTokens.map { String($0) } ?? "")
            rows.append(cols.joined(separator: ","))
        }
        return rows.joined(separator: "\n") + "\n"
    }

    public static func statsJSON(conversation c: AIConversation, messages: [AIChatMessage]) throws -> Data {
        struct Row: Codable { var messageID: String; var time: Date; var model: String?; var status: String; var stats: AIChatStats? }
        let rows = messages.filter { $0.role == .assistant }.map { Row(messageID: $0.id, time: $0.genStartedAt ?? $0.createdAt, model: $0.model, status: $0.status.rawValue, stats: $0.stats) }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(rows)
    }
}
