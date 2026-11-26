import Foundation
import SQLite3

public struct AIConversation: Identifiable, Equatable, Sendable, Codable {
    public var id: String
    public var title: String
    public var serverID: UUID?
    public var endpointID: String?
    public var model: String
    /// Инструкция именно этого чата (слой «чат» в стеке инструкций).
    public var systemPrompt: String
    public var params: AIChatParams
    public var createdAt: Date
    public var updatedAt: Date
    public var profileID: String?
    public var overrides: AIChatOverrides
    /// Конец активной ветки: путь от корня до этого сообщения и есть видимая переписка.
    public var activeLeafID: String?
    public var infoText: String
    public var infoInContext: Bool
    public var draft: String
    /// Сообщения ветки до этого (включительно) в контекст не попадают: «новый контекст» без удаления переписки.
    public var contextResetAfterID: String?

    public init(id: String = UUID().uuidString, title: String = "", serverID: UUID? = nil, endpointID: String? = nil, model: String = "", systemPrompt: String = "",
                params: AIChatParams = AIChatParams(), createdAt: Date = Date(), updatedAt: Date = Date(), profileID: String? = nil, overrides: AIChatOverrides = AIChatOverrides(),
                activeLeafID: String? = nil, infoText: String = "", infoInContext: Bool = false, draft: String = "", contextResetAfterID: String? = nil) {
        self.id = id; self.title = title; self.serverID = serverID; self.endpointID = endpointID; self.model = model; self.systemPrompt = systemPrompt
        self.params = params; self.createdAt = createdAt; self.updatedAt = updatedAt; self.profileID = profileID; self.overrides = overrides; self.activeLeafID = activeLeafID
        self.infoText = infoText; self.infoInContext = infoInContext; self.draft = draft; self.contextResetAfterID = contextResetAfterID
    }
}

public struct AIChatMessage: Identifiable, Equatable, Sendable, Codable {
    public var id: String
    public var conversationID: String
    public var role: AIChatRole
    public var content: String
    public var reasoning: String
    public var status: AIChatMessageStatus
    public var error: String?
    public var model: String?
    public var stats: AIChatStats?
    public var createdAt: Date
    /// Предыдущее сообщение ветки. Несколько сообщений с одним родителем — варианты (повтор ответа, правка, сравнение моделей, ветки).
    public var parentID: String?
    public var excluded: Bool
    public var pinned: Bool
    /// -1, 0 или 1.
    public var rating: Int
    public var quotes: [AIQuote]
    public var attachmentIDs: [String]
    public var meta: AIRequestMeta?
    /// Время отправки сообщения пользователя / начала генерации / завершения / получения последнего токена.
    public var sentAt: Date?
    public var genStartedAt: Date?
    public var genFinishedAt: Date?
    public var lastTokenAt: Date?

    public init(id: String = UUID().uuidString, conversationID: String, role: AIChatRole, content: String = "", reasoning: String = "", status: AIChatMessageStatus = .complete,
                error: String? = nil, model: String? = nil, stats: AIChatStats? = nil, createdAt: Date = Date(), parentID: String? = nil, excluded: Bool = false, pinned: Bool = false,
                rating: Int = 0, quotes: [AIQuote] = [], attachmentIDs: [String] = [], meta: AIRequestMeta? = nil, sentAt: Date? = nil, genStartedAt: Date? = nil,
                genFinishedAt: Date? = nil, lastTokenAt: Date? = nil) {
        self.id = id; self.conversationID = conversationID; self.role = role; self.content = content; self.reasoning = reasoning; self.status = status
        self.error = error; self.model = model; self.stats = stats; self.createdAt = createdAt; self.parentID = parentID; self.excluded = excluded; self.pinned = pinned
        self.rating = rating; self.quotes = quotes; self.attachmentIDs = attachmentIDs; self.meta = meta; self.sentAt = sentAt; self.genStartedAt = genStartedAt
        self.genFinishedAt = genFinishedAt; self.lastTokenAt = lastTokenAt
    }
}

/// Фильтр поиска по сообщениям.
public struct AIChatSearchFilter: Equatable, Sendable {
    public var text: String = ""
    public var model: String?
    public var from: Date?
    public var to: Date?
    public var status: AIChatMessageStatus?
    public var pinnedOnly = false
    public init(text: String = "", model: String? = nil, from: Date? = nil, to: Date? = nil, status: AIChatMessageStatus? = nil, pinnedOnly: Bool = false) {
        self.text = text; self.model = model; self.from = from; self.to = to; self.status = status; self.pinnedOnly = pinnedOnly
    }
}

public enum AIChatDatabaseError: Error, LocalizedError {
    case open(String), sql(String)
    public var errorDescription: String? {
        switch self { case .open(let m): return L10n.t("ai.chat.db.open", m); case .sql(let m): return L10n.t("ai.chat.db.sql", m) }
    }
}

/// История диалогов: локальная SQLite (WAL), без ключей и секретов. Версия схемы хранится в `user_version`.
/// v1 — диалоги и сообщения, v2 — технические показатели запроса, v3 — дерево сообщений (варианты и ветки), вложения/сводки/документы/профили
/// (таблица `entities`), расширенные поля диалога и сообщения. Миграции только добавляют: данные прежних версий сохраняются.
public final class AIChatDatabase: @unchecked Sendable {
    public static let schemaVersion = 3
    private var db: OpaquePointer?
    private let lock = NSLock()
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let h = handle else {
            let m = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "?"
            sqlite3_close(handle)
            throw AIChatDatabaseError.open(m)
        }
        db = h
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        sqlite3_busy_timeout(h, 3000)
        try exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;")
        try migrate()
        // Приложение закрыли во время генерации: сохранённый текст остаётся, статус — «частичный».
        try exec("UPDATE messages SET status='partial' WHERE status='streaming'")
    }

    deinit { sqlite3_close(db) }

    private func hasColumn(_ table: String, _ name: String) throws -> Bool {
        var exists = false
        try query("SELECT 1 FROM pragma_table_info(?1) WHERE name=?2", [.text(table), .text(name)]) { _ in exists = true }
        return exists
    }

    private func addColumn(_ table: String, _ def: String) throws {
        let name = String(def.split(separator: " ")[0])
        if try !hasColumn(table, name) { try exec("ALTER TABLE \(table) ADD COLUMN \(def)") }
    }

    private func migrate() throws {
        var v = 0
        try query("PRAGMA user_version") { v = Int(sqlite3_column_int($0, 0)) }
        if v < 1 {
            try exec("""
            CREATE TABLE IF NOT EXISTS conversations (
              id TEXT PRIMARY KEY, title TEXT NOT NULL, server_id TEXT, endpoint_id TEXT, model TEXT NOT NULL DEFAULT '',
              system_prompt TEXT NOT NULL DEFAULT '', temperature REAL, top_p REAL, max_tokens INTEGER,
              created_at REAL NOT NULL, updated_at REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS messages (
              id TEXT PRIMARY KEY, conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
              role TEXT NOT NULL, content TEXT NOT NULL DEFAULT '', reasoning TEXT NOT NULL DEFAULT '', status TEXT NOT NULL,
              error TEXT, model TEXT, prompt_tokens INTEGER, completion_tokens INTEGER, prompt_tps REAL, gen_tps REAL, seconds REAL, finish_reason TEXT,
              created_at REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS idx_messages_conv ON messages(conversation_id, created_at);
            CREATE INDEX IF NOT EXISTS idx_conv_updated ON conversations(updated_at DESC);
            PRAGMA user_version = 1;
            """)
            v = 1
        }
        if v < 2 {
            for col in ["ttft REAL", "ttfc REAL", "cached_tokens INTEGER", "server_prompt_s REAL", "timeline TEXT"] { try addColumn("messages", col) }
            try exec("PRAGMA user_version = 2")
            v = 2
        }
        if v < 3 {
            try exec("BEGIN IMMEDIATE")
            do {
                for col in ["parent_id TEXT", "excluded INTEGER NOT NULL DEFAULT 0", "pinned INTEGER NOT NULL DEFAULT 0", "rating INTEGER NOT NULL DEFAULT 0", "quotes TEXT", "attachment_ids TEXT",
                            "meta TEXT", "sent_at REAL", "gen_started_at REAL", "gen_finished_at REAL", "last_token_at REAL"] { try addColumn("messages", col) }
                for col in ["profile_id TEXT", "overrides TEXT", "active_leaf_id TEXT", "info_text TEXT NOT NULL DEFAULT ''", "info_in_context INTEGER NOT NULL DEFAULT 0", "draft TEXT NOT NULL DEFAULT ''",
                            "context_reset_after_id TEXT", "params_json TEXT"] { try addColumn("conversations", col) }
                try exec("""
                CREATE TABLE IF NOT EXISTS entities (kind TEXT NOT NULL, id TEXT NOT NULL, owner TEXT, json TEXT NOT NULL, updated_at REAL NOT NULL, PRIMARY KEY(kind, id));
                CREATE INDEX IF NOT EXISTS idx_entities_owner ON entities(kind, owner);
                CREATE INDEX IF NOT EXISTS idx_messages_parent ON messages(conversation_id, parent_id);
                """)
                // Прежние диалоги линейны: каждое сообщение становится потомком предыдущего, активная ветка — весь диалог. Ничего не удаляется.
                var convs: [String] = []
                try query("SELECT id FROM conversations") { if let t = Self.text($0, 0) { convs.append(t) } }
                for c in convs {
                    var ids: [String] = []
                    try query("SELECT id FROM messages WHERE conversation_id=?1 AND parent_id IS NULL ORDER BY created_at, rowid", [.text(c)]) { if let t = Self.text($0, 0) { ids.append(t) } }
                    var prev: String?
                    for id in ids {
                        if let p = prev { try run("UPDATE messages SET parent_id=?1 WHERE id=?2", [.text(p), .text(id)]) }
                        prev = id
                    }
                    if let last = prev { try run("UPDATE conversations SET active_leaf_id=?1 WHERE id=?2 AND active_leaf_id IS NULL", [.text(last), .text(c)]) }
                }
                try exec("PRAGMA user_version = 3")
                try exec("COMMIT")
            } catch { try? exec("ROLLBACK"); throw error }
        }
    }

    // MARK: Низкий уровень

    private func exec(_ sql: String) throws {
        lock.lock(); defer { lock.unlock() }
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let m = err.map { String(cString: $0) } ?? "?"
            sqlite3_free(err)
            throw AIChatDatabaseError.sql(m)
        }
    }

    private enum Bind { case text(String?), real(Double?), int(Int?) }

    private func run(_ sql: String, _ binds: [Bind] = [], row: ((OpaquePointer) -> Void)? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let stmt = st else { throw AIChatDatabaseError.sql(String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(stmt) }
        for (i, b) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch b {
            case .text(let s): if let s { sqlite3_bind_text(stmt, idx, s, -1, Self.transient) } else { sqlite3_bind_null(stmt, idx) }
            case .real(let d): if let d { sqlite3_bind_double(stmt, idx, d) } else { sqlite3_bind_null(stmt, idx) }
            case .int(let n): if let n { sqlite3_bind_int64(stmt, idx, Int64(n)) } else { sqlite3_bind_null(stmt, idx) }
            }
        }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW { row?(stmt); continue }
            if rc == SQLITE_DONE { break }
            throw AIChatDatabaseError.sql(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func query(_ sql: String, _ binds: [Bind] = [], row: (OpaquePointer) -> Void) throws { try withoutActuallyEscaping(row) { try run(sql, binds, row: $0) } }

    private static func text(_ s: OpaquePointer, _ i: Int32) -> String? { sqlite3_column_text(s, i).map { String(cString: $0) } }
    private static func real(_ s: OpaquePointer, _ i: Int32) -> Double? { sqlite3_column_type(s, i) == SQLITE_NULL ? nil : sqlite3_column_double(s, i) }
    private static func int(_ s: OpaquePointer, _ i: Int32) -> Int? { sqlite3_column_type(s, i) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(s, i)) }

    // MARK: Диалоги

    private static let convCols = ["id", "title", "server_id", "endpoint_id", "model", "system_prompt", "temperature", "top_p", "max_tokens", "created_at", "updated_at",
                                   "profile_id", "overrides", "active_leaf_id", "info_text", "info_in_context", "draft", "context_reset_after_id", "params_json"]
    private static var convColList: String { convCols.joined(separator: ",") }

    private static func json<T: Encodable>(_ v: T?) -> String? {
        guard let v, let d = try? JSONEncoder().encode(v) else { return nil }
        return String(decoding: d, as: UTF8.self)
    }
    private static func unjson<T: Decodable>(_ s: String?, _ t: T.Type) -> T? { s.flatMap { try? JSONDecoder().decode(T.self, from: Data($0.utf8)) } }

    private static func conversation(_ s: OpaquePointer) -> AIConversation {
        var params = AIChatParams(temperature: real(s, 6), topP: real(s, 7), maxTokens: int(s, 8))
        if let full = unjson(text(s, 18), AIChatParams.self) { params = full }
        return AIConversation(id: text(s, 0) ?? "", title: text(s, 1) ?? "", serverID: text(s, 2).flatMap { UUID(uuidString: $0) }, endpointID: text(s, 3), model: text(s, 4) ?? "",
                              systemPrompt: text(s, 5) ?? "", params: params, createdAt: Date(timeIntervalSince1970: real(s, 9) ?? 0), updatedAt: Date(timeIntervalSince1970: real(s, 10) ?? 0),
                              profileID: text(s, 11), overrides: unjson(text(s, 12), AIChatOverrides.self) ?? AIChatOverrides(), activeLeafID: text(s, 13), infoText: text(s, 14) ?? "",
                              infoInContext: (int(s, 15) ?? 0) != 0, draft: text(s, 16) ?? "", contextResetAfterID: text(s, 17))
    }

    /// Диалоги, новые сверху. `search` ищет в названии и в тексте сообщений (без учёта регистра).
    public func conversations(search: String? = nil) throws -> [AIConversation] {
        var out: [AIConversation] = []
        let q = (search ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty {
            try query("SELECT \(Self.convColList) FROM conversations ORDER BY updated_at DESC") { out.append(Self.conversation($0)) }
        } else {
            let pat = "%\(Self.escapeLike(q))%"
            try query("""
                SELECT \(Self.convColList) FROM conversations
                WHERE title LIKE ?1 ESCAPE '\\' OR id IN (SELECT conversation_id FROM messages WHERE content LIKE ?1 ESCAPE '\\')
                ORDER BY updated_at DESC
                """, [.text(pat)]) { out.append(Self.conversation($0)) }
        }
        return out
    }

    static func escapeLike(_ q: String) -> String { q.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") }

    public func conversation(id: String) throws -> AIConversation? {
        var out: AIConversation?
        try query("SELECT \(Self.convColList) FROM conversations WHERE id=?1", [.text(id)]) { out = Self.conversation($0) }
        return out
    }

    public func save(_ c: AIConversation) throws {
        let vals: [Bind] = [.text(c.id), .text(c.title), .text(c.serverID?.uuidString), .text(c.endpointID), .text(c.model), .text(c.systemPrompt),
                            .real(c.params.temperature), .real(c.params.topP), .int(c.params.maxTokens), .real(c.createdAt.timeIntervalSince1970), .real(c.updatedAt.timeIntervalSince1970),
                            .text(c.profileID), .text(Self.json(c.overrides)), .text(c.activeLeafID), .text(c.infoText), .int(c.infoInContext ? 1 : 0), .text(c.draft), .text(c.contextResetAfterID),
                            .text(Self.json(c.params))]
        let marks = (1...Self.convCols.count).map { "?\($0)" }.joined(separator: ",")
        let upd = Self.convCols.enumerated().filter { $0.element != "id" && $0.element != "created_at" }.map { "\($0.element)=?\($0.offset + 1)" }.joined(separator: ", ")
        try run("INSERT INTO conversations (\(Self.convColList)) VALUES (\(marks)) ON CONFLICT(id) DO UPDATE SET \(upd)", vals)
    }

    /// Только черновик: не трогает остальные поля и не меняет порядок диалогов.
    public func saveDraft(_ text: String, conversationID: String) throws { try run("UPDATE conversations SET draft=?1 WHERE id=?2", [.text(text), .text(conversationID)]) }

    public func deleteConversation(id: String) throws {
        try run("DELETE FROM messages WHERE conversation_id=?1", [.text(id)])
        try run("DELETE FROM entities WHERE owner=?1", [.text(id)])
        try run("DELETE FROM conversations WHERE id=?1", [.text(id)])
    }

    /// Удаляет диалоги, не менявшиеся с указанной даты.
    @discardableResult
    public func purge(olderThan date: Date) throws -> Int {
        var ids: [String] = []
        try query("SELECT id FROM conversations WHERE updated_at < ?1", [.real(date.timeIntervalSince1970)]) { if let t = Self.text($0, 0) { ids.append(t) } }
        for id in ids { try deleteConversation(id: id) }
        return ids.count
    }

    // MARK: Сообщения

    private static let msgCols = ["id", "conversation_id", "role", "content", "reasoning", "status", "error", "model", "prompt_tokens", "completion_tokens", "prompt_tps", "gen_tps", "seconds",
                                  "finish_reason", "created_at", "ttft", "ttfc", "cached_tokens", "server_prompt_s", "timeline",
                                  "parent_id", "excluded", "pinned", "rating", "quotes", "attachment_ids", "meta", "sent_at", "gen_started_at", "gen_finished_at", "last_token_at"]
    private static var msgColList: String { msgCols.joined(separator: ",") }

    private static func message(_ s: OpaquePointer) -> AIChatMessage {
        var stats: AIChatStats?
        if int(s, 8) != nil || int(s, 9) != nil || real(s, 10) != nil || real(s, 11) != nil || real(s, 12) != nil || text(s, 13) != nil || real(s, 15) != nil || text(s, 19) != nil {
            stats = AIChatStats(promptTokens: int(s, 8), completionTokens: int(s, 9), promptPerSecond: real(s, 10), generationPerSecond: real(s, 11), seconds: real(s, 12), finishReason: text(s, 13),
                                firstTokenSeconds: real(s, 15), firstContentSeconds: real(s, 16), serverPromptSeconds: real(s, 18), cachedTokens: int(s, 17), timeline: unjson(text(s, 19), [Int].self))
        }
        func date(_ i: Int32) -> Date? { real(s, i).map { Date(timeIntervalSince1970: $0) } }
        return AIChatMessage(id: text(s, 0) ?? "", conversationID: text(s, 1) ?? "", role: AIChatRole(rawValue: text(s, 2) ?? "") ?? .assistant, content: text(s, 3) ?? "", reasoning: text(s, 4) ?? "",
                             status: AIChatMessageStatus(rawValue: text(s, 5) ?? "") ?? .complete, error: text(s, 6), model: text(s, 7), stats: stats, createdAt: Date(timeIntervalSince1970: real(s, 14) ?? 0),
                             parentID: text(s, 20), excluded: (int(s, 21) ?? 0) != 0, pinned: (int(s, 22) ?? 0) != 0, rating: int(s, 23) ?? 0, quotes: unjson(text(s, 24), [AIQuote].self) ?? [],
                             attachmentIDs: unjson(text(s, 25), [String].self) ?? [], meta: unjson(text(s, 26), AIRequestMeta.self), sentAt: date(27), genStartedAt: date(28), genFinishedAt: date(29), lastTokenAt: date(30))
    }

    /// Все сообщения диалога (всех веток) в порядке создания.
    public func messages(conversationID: String) throws -> [AIChatMessage] {
        var out: [AIChatMessage] = []
        try query("SELECT \(Self.msgColList) FROM messages WHERE conversation_id=?1 ORDER BY created_at, rowid", [.text(conversationID)]) { out.append(Self.message($0)) }
        return out
    }

    public func message(id: String) throws -> AIChatMessage? {
        var out: AIChatMessage?
        try query("SELECT \(Self.msgColList) FROM messages WHERE id=?1", [.text(id)]) { out = Self.message($0) }
        return out
    }

    public func save(_ m: AIChatMessage) throws {
        let vals: [Bind] = [.text(m.id), .text(m.conversationID), .text(m.role.rawValue), .text(m.content), .text(m.reasoning), .text(m.status.rawValue), .text(m.error), .text(m.model),
                            .int(m.stats?.promptTokens), .int(m.stats?.completionTokens), .real(m.stats?.promptPerSecond), .real(m.stats?.generationPerSecond), .real(m.stats?.seconds),
                            .text(m.stats?.finishReason), .real(m.createdAt.timeIntervalSince1970), .real(m.stats?.firstTokenSeconds), .real(m.stats?.firstContentSeconds), .int(m.stats?.cachedTokens),
                            .real(m.stats?.serverPromptSeconds), .text(m.stats?.timeline.flatMap { Self.json($0) }),
                            .text(m.parentID), .int(m.excluded ? 1 : 0), .int(m.pinned ? 1 : 0), .int(m.rating), .text(m.quotes.isEmpty ? nil : Self.json(m.quotes)),
                            .text(m.attachmentIDs.isEmpty ? nil : Self.json(m.attachmentIDs)), .text(Self.json(m.meta)),
                            .real(m.sentAt?.timeIntervalSince1970), .real(m.genStartedAt?.timeIntervalSince1970), .real(m.genFinishedAt?.timeIntervalSince1970), .real(m.lastTokenAt?.timeIntervalSince1970)]
        let marks = (1...Self.msgCols.count).map { "?\($0)" }.joined(separator: ",")
        let skip: Set<String> = ["id", "conversation_id", "role", "created_at"]
        let upd = Self.msgCols.enumerated().filter { !skip.contains($0.element) }.map { "\($0.element)=?\($0.offset + 1)" }.joined(separator: ", ")
        try run("INSERT INTO messages (\(Self.msgColList)) VALUES (\(marks)) ON CONFLICT(id) DO UPDATE SET \(upd)", vals)
    }

    public func deleteMessage(id: String) throws {
        // Потомки удаляемого сообщения переподчиняются его родителю: ветка не разрывается.
        var parent: String?
        try query("SELECT parent_id FROM messages WHERE id=?1", [.text(id)]) { parent = Self.text($0, 0) }
        try run("UPDATE messages SET parent_id=?1 WHERE parent_id=?2", [.text(parent), .text(id)])
        try run("DELETE FROM messages WHERE id=?1", [.text(id)])
    }

    /// Поиск по сообщениям всех диалогов с фильтрами (модель, дата, статус, избранное).
    public func searchMessages(_ f: AIChatSearchFilter, limit: Int = 200) throws -> [AIChatMessage] {
        var conds: [String] = [], binds: [Bind] = []
        func add(_ c: String, _ b: Bind) { binds.append(b); conds.append(c.replacingOccurrences(of: "?", with: "?\(binds.count)")) }
        let q = f.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let m = f.model, !m.isEmpty { add("model = ?", .text(m)) }
        if let d = f.from { add("created_at >= ?", .real(d.timeIntervalSince1970)) }
        if let d = f.to { add("created_at <= ?", .real(d.timeIntervalSince1970)) }
        if let s = f.status { add("status = ?", .text(s.rawValue)) }
        if f.pinnedOnly { conds.append("pinned = 1") }
        let whereSQL = conds.isEmpty ? "" : "WHERE " + conds.joined(separator: " AND ")
        var out: [AIChatMessage] = []
        // Текст ищется в Swift: LIKE в SQLite не различает регистр только для ASCII, а кириллицу пришлось бы искать с учётом регистра.
        let cap = q.isEmpty ? max(1, min(limit, 1000)) : 20000
        try query("SELECT \(Self.msgColList) FROM messages \(whereSQL) ORDER BY created_at DESC LIMIT \(cap)", binds) { out.append(Self.message($0)) }
        if !q.isEmpty { out = out.filter { $0.content.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil || $0.reasoning.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil } }
        return Array(out.prefix(max(1, min(limit, 1000))))
    }

    /// Модели, ответы которых есть в истории (для фильтра поиска).
    public func distinctModels() throws -> [String] {
        var out: [String] = []
        try query("SELECT DISTINCT model FROM messages WHERE model IS NOT NULL AND model != '' ORDER BY model") { out.append(String(cString: sqlite3_column_text($0, 0))) }
        return out
    }

    // MARK: Сущности (документы, профили, шаблоны, вложения, сводки, журнал ошибок)

    public func saveEntity<T: Encodable>(kind: String, id: String, owner: String? = nil, _ value: T) throws {
        guard let j = Self.json(value) else { return }
        try run("INSERT INTO entities (kind,id,owner,json,updated_at) VALUES (?1,?2,?3,?4,?5) ON CONFLICT(kind,id) DO UPDATE SET owner=?3, json=?4, updated_at=?5",
                [.text(kind), .text(id), .text(owner), .text(j), .real(Date().timeIntervalSince1970)])
    }

    public func entities<T: Decodable>(kind: String, owner: String? = nil, as: T.Type = T.self) throws -> [T] {
        var out: [T] = []
        let sql = owner == nil ? "SELECT json FROM entities WHERE kind=?1 ORDER BY updated_at DESC, rowid DESC" : "SELECT json FROM entities WHERE kind=?1 AND owner=?2 ORDER BY updated_at DESC, rowid DESC"
        try query(sql, owner == nil ? [.text(kind)] : [.text(kind), .text(owner)]) { if let v = Self.unjson(Self.text($0, 0), T.self) { out.append(v) } }
        return out
    }

    public func deleteEntities(kind: String) throws { try run("DELETE FROM entities WHERE kind=?1", [.text(kind)]) }
    public func deleteEntity(kind: String, id: String) throws { try run("DELETE FROM entities WHERE kind=?1 AND id=?2", [.text(kind), .text(id)]) }

    /// Запись в журнал ошибок; хранится не более `limit` последних.
    public func appendError(_ e: AIChatErrorEntry, limit: Int = 500) throws {
        try saveEntity(kind: "error", id: e.id, e)
        try run("DELETE FROM entities WHERE kind='error' AND id NOT IN (SELECT id FROM entities WHERE kind='error' ORDER BY updated_at DESC, rowid DESC LIMIT ?1)", [.int(limit)])
    }

    public func userVersion() throws -> Int { var v = 0; try query("PRAGMA user_version") { v = Int(sqlite3_column_int($0, 0)) }; return v }
}
