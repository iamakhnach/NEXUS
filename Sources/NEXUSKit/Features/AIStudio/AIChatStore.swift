import Foundation
import Combine

/// Всё, что нужно для запроса к endpoint: транспорт и возможности runtime (какие параметры можно отправлять).
public struct AIChatBackend: @unchecked Sendable {
    public var transport: AIChatTransport
    public var capabilities: AIRuntimeCapabilities
    public var name: String?
    public var kind: AIEndpoint.Kind?
    public init(transport: AIChatTransport, capabilities: AIRuntimeCapabilities, name: String? = nil, kind: AIEndpoint.Kind? = nil) {
        self.transport = transport; self.capabilities = capabilities; self.name = name; self.kind = kind
    }
}

/// Черновик поля ввода: текст, цитаты и вложения. Сохраняется в диалоге и переживает перезапуск.
public struct AIDraft: Codable, Equatable, Sendable {
    public var text = ""
    public var quotes: [AIQuote] = []
    public var attachmentIDs: [String] = []
    public init(text: String = "", quotes: [AIQuote] = [], attachmentIDs: [String] = []) { self.text = text; self.quotes = quotes; self.attachmentIDs = attachmentIDs }
    public var isEmpty: Bool { text.isEmpty && quotes.isEmpty && attachmentIDs.isEmpty }

    public func encoded() -> String {
        guard !isEmpty else { return "" }
        guard let d = try? JSONEncoder().encode(self), let s = String(data: d, encoding: .utf8) else { return text }
        return s
    }
    /// Старые черновики (простой текст) читаются как есть.
    public static func decode(_ s: String) -> AIDraft {
        if s.hasPrefix("{"), let d = s.data(using: .utf8), let v = try? JSONDecoder().decode(AIDraft.self, from: d) { return v }
        return AIDraft(text: s)
    }
}

/// Модель, на которой выполняется запрос (может отличаться от модели чата при повторе другой моделью и сравнении).
public struct AIModelRef: Equatable, Hashable, Sendable {
    public var serverID: UUID?
    public var endpointID: String
    public var model: String
    public init(serverID: UUID?, endpointID: String, model: String) { self.serverID = serverID; self.endpointID = endpointID; self.model = model }
}

public struct AIProfileSwitchRequest: Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var target: String?
    public var lost: [AIDocument]
}

/// Состояние соединения с endpoint выбранного диалога. Определяется пробным запросом списка моделей: доступность, задержка, причина недоступности.
public struct AIConnectionStatus: Equatable, Sendable {
    public enum State: String, Sendable { case unknown, ok, loading, unauthorized, unreachable }
    public var state: State = .unknown
    public var latencyMs: Int?
    public var modelCount: Int?
    public var detail: String?
    public var checkedAt: Date?
    public var endpointID: String?
    public init() {}
}

/// Что показывается перед веб-поиском в режиме «с подтверждением».
public struct AISearchConfirmation: Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var queries: [String]
    public var providerName: String?
    public var maxSources: Int
}

public enum AISendKind: String, Sendable { case send, edit, regenerate, continuation, compare }

/// То, что показывается в диалоге подтверждения отправки.
public struct AISendConfirmation: Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var kind: AISendKind
    public var text: String
    public var model: String
    public var endpointName: String?
    public var requestBytes: Int
    public var estimatedTokens: Int
    public var quotes: Int
    public var models: [String] = []
    /// Разделы инструкций, которые войдут в запрос, и найденные противоречия между ними.
    public var sections: [String] = []
    public var conflicts: [String] = []
    public var historyMessages = 0
}

/// Всё необходимое для запуска одного хода: собранный запрос и сообщения, которые будут созданы.
struct AIPreparedTurn {
    var conversation: AIConversation
    var kind: AISendKind
    var newUser: AIChatMessage?
    var replyParentID: String?
    var continuing: AIChatMessage?
    var ref: AIModelRef
    var backend: AIChatBackend
    var caps: AIModelCapabilities
    var plan: AIPlannedRequest
    var compareGroup: String?
}

/// Диалоги, история и генерация. Это обычный чат: в запрос уходят сообщения диалога, выбранные инструкции и параметры генерации.
/// Ни агентов, ни инструментов, ни доступа к файлам или терминалу через модель здесь нет.
@MainActor
public final class AIChatStore: ObservableObject {
    @Published public internal(set) var conversations: [AIConversation] = []
    @Published public var selectedID: String? { didSet { if oldValue != selectedID { selectionChanged(from: oldValue) } } }
    /// Все сообщения выбранного диалога, всех веток.
    @Published public internal(set) var messages: [AIChatMessage] = [] { didSet { treeCache = AIMessageTree(messages) } }
    private var treeCache = AIMessageTree([])
    @Published public var searchText = "" { didSet { if oldValue != searchText { reload() } } }
    @Published public internal(set) var generatingMessages: [String: String] = [:]   // id сообщения → id диалога
    @Published public var notice: String?
    @Published public internal(set) var storageError: String?
    @Published public var draft = AIDraft() { didSet { if oldValue != draft { draftChanged() } } }
    @Published public var confirmation: AISendConfirmation?
    /// Смена профиля, при которой часть инструкций перестанет применяться: пользователь решает, что с ними делать.
    @Published public var pendingProfileSwitch: AIProfileSwitchRequest?
    /// Сообщение, к которому нужно прокрутить (переход по цитате, поиску, закладке).
    @Published public var scrollTarget: String?
    @Published public internal(set) var isSummarizing = false
    @Published public internal(set) var connection = AIConnectionStatus()
    /// Идёт веб-поиск перед отправкой; `searchConfirmation` — режим «с подтверждением»: пользователь решает, искать ли.
    @Published public internal(set) var isSearching = false
    @Published public var searchConfirmation: AISearchConfirmation?
    /// Разовый поиск: следующее сообщение выполнит веб-поиск независимо от режима (явное действие пользователя).
    @Published public var forceSearch = false
    @Published public internal(set) var capabilityRevision = 0

    // Библиотека: документы, профили, шаблоны, сводки, вложения, журнал ошибок.
    @Published public internal(set) var documents: [AIDocument] = []
    @Published public internal(set) var profiles: [AIBehaviorProfile] = []
    @Published public internal(set) var paramProfiles: [AIParamProfile] = []
    @Published public internal(set) var templates: [AITemplate] = []
    @Published public internal(set) var summaries: [AISummary] = []
    @Published public internal(set) var attachments: [AIAttachment] = []
    @Published public internal(set) var errorLog: [AIChatErrorEntry] = []
    @Published public internal(set) var documentKinds: [AIDocumentKind] = AIDocumentKind.builtins

    /// Минимальный интервал между обновлениями интерфейса во время потоковой генерации.
    static let publishInterval: TimeInterval = 0.05
    let db: AIChatDatabase?
    let settings: AIStudioSettingsStore
    /// Подбирает транспорт для endpoint диалога (nil — endpoint недоступен).
    public var resolver: (UUID?, String) -> AIChatBackend? = { _, _ in nil }
    /// Вызывается после успешного ответа (для записи показателей экземпляра).
    public var onAnswer: ((AIConversation, AIChatMessage) -> Void)?
    /// Завершение генерации (успех или ошибка) — для уведомлений.
    public var onFinished: ((AIConversation, AIChatMessage) -> Void)?
    var tasks: [String: Task<Void, Never>] = [:]
    var pendingAction: (() -> Void)?
    var pendingSearchAction: ((Bool) -> Void)?
    var searchTask: Task<Void, Never>?
    /// Транспорт поиска и выдача ключа провайдера (из Keychain). Подменяются в тестах.
    public var searchHTTP: AISearchHTTP = AISearchURLSession()
    public var searchKey: (String) -> String? = { _ in nil }
    private var draftTask: Task<Void, Never>?
    var propsCache: [String: (Date, AIModelCapabilityDetector.Props?)] = [:]
    var propsInFlight: Set<String> = []

    public init(databaseURL: URL?, settings: AIStudioSettingsStore) {
        self.settings = settings
        if let databaseURL {
            do { db = try AIChatDatabase(url: databaseURL) } catch { db = nil; storageError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
        } else { db = nil }
        seedSearchProvider()
        purgeOld()
        reload()
        loadLibrary()
        selectedID = conversations.first?.id
    }

    /// DuckDuckGo не требует ключа, поэтому добавляется как провайдер по умолчанию (один раз). Сам поиск остаётся выключенным, пока его не разрешат в настройках.
    private func seedSearchProvider() {
        guard !settings.settings.chat.search.defaultsSeeded else { return }
        var s = settings.settings.chat.search
        if s.providers.isEmpty {
            let p = AISearchProviderConfig(id: "duckduckgo", name: "DuckDuckGo", kind: .duckduckgo)
            s.providers = [p]; s.providerID = p.id
        }
        s.defaultsSeeded = true
        settings.settings.chat.search = s
    }

    public var selected: AIConversation? { conversations.first { $0.id == selectedID } }
    public var global: AIChatGlobalSettings { settings.settings.chat }
    public func isGenerating(_ convID: String) -> Bool { generatingMessages.values.contains(convID) }
    public func isGenerating(message id: String) -> Bool { generatingMessages[id] != nil }
    public var anyGenerating: Bool { !generatingMessages.isEmpty }

    // MARK: Дерево и видимая переписка

    public var tree: AIMessageTree { treeCache }
    /// Видимая переписка: путь от корня до конца активной ветки.
    public var visible: [AIChatMessage] { tree.path(to: selected?.activeLeafID) }

    // MARK: Список

    func reload() {
        guard let db else { return }
        do { conversations = try db.conversations(search: searchText) } catch { storageError = (error as? LocalizedError)?.errorDescription }
        if let s = selectedID, searchText.isEmpty, !conversations.contains(where: { $0.id == s }) { selectedID = conversations.first?.id }
    }

    func loadMessages() {
        guard let id = selectedID, let db else { messages = []; return }
        do { messages = try db.messages(conversationID: id) } catch { storageError = (error as? LocalizedError)?.errorDescription; messages = [] }
        loadConversationLibrary()
    }

    private func selectionChanged(from old: String?) {
        if let old { persistDraftNow(for: old, value: draft) }
        loadMessages()
        draftTask?.cancel()
        suppressDraftSave = true
        draft = selected.map { AIDraft.decode($0.draft) } ?? AIDraft()
        suppressDraftSave = false
        Task { await refreshCapabilities() }
    }

    private func purgeOld() {
        let days = settings.settings.historyRetentionDays
        guard days > 0, let db else { return }
        _ = try? db.purge(olderThan: Date().addingTimeInterval(-Double(days) * 86400))
    }

    // MARK: Черновики

    private var suppressDraftSave = false
    private func draftChanged() {
        guard !suppressDraftSave, let id = selectedID else { return }
        draftTask?.cancel()
        let value = draft
        draftTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            if Task.isCancelled { return }
            self?.persistDraftNow(for: id, value: value)
        }
    }

    func persistDraftNow(for id: String, value: AIDraft) {
        let enc = value.encoded()
        do { try db?.saveDraft(enc, conversationID: id) } catch { storageError = (error as? LocalizedError)?.errorDescription }
        if let i = conversations.firstIndex(where: { $0.id == id }) { conversations[i].draft = enc }
    }

    /// Немедленное сохранение черновика (например, при закрытии окна или приложения).
    public func flushDraft() { draftTask?.cancel(); if let id = selectedID { persistDraftNow(for: id, value: draft) } }

    // MARK: Диалоги

    @discardableResult
    public func newConversation(serverID: UUID?, endpointID: String?, model: String) -> AIConversation {
        let s = settings.settings
        var c = AIConversation(title: "", serverID: serverID, endpointID: endpointID, model: model, systemPrompt: s.defaultSystemPrompt, params: s.defaultParams)
        c.profileID = s.chat.defaultProfileID.flatMap { id in profiles.contains { $0.id == id } ? id : nil }
        persist(c)
        searchText = ""
        reload()
        selectedID = c.id
        return c
    }

    func persist(_ c: AIConversation) { do { try db?.save(c) } catch { storageError = (error as? LocalizedError)?.errorDescription } }

    /// Сохраняет изменения диалога (название, модель, инструкция, профиль, переопределения).
    public func update(_ c: AIConversation, touch: Bool = false) {
        var n = c
        if touch { n.updatedAt = Date() }
        // Черновик живёт своим путём: не затираем его устаревшим значением из копии диалога.
        if let cur = conversations.first(where: { $0.id == n.id }) { n.draft = cur.draft }
        persist(n)
        if let i = conversations.firstIndex(where: { $0.id == n.id }) { conversations[i] = n } else { reload() }
        if n.id == selectedID { capabilityRevision += 1 }
    }

    public func rename(_ id: String, to title: String) {
        guard var c = conversations.first(where: { $0.id == id }) else { return }
        c.title = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        update(c)
    }

    public func delete(_ id: String) {
        stop(id)
        try? db?.deleteConversation(id: id)
        if selectedID == id { selectedID = nil }
        reload()
        if selectedID == nil { selectedID = conversations.first?.id }
    }

    public func displayTitle(_ c: AIConversation) -> String { c.title.isEmpty ? L10n.t("ai.chat.untitled") : c.title }

    // MARK: Сообщения: изменение отдельных полей

    func updateMessage(_ m: AIChatMessage, saveNow: Bool = true) {
        if m.conversationID == selectedID, let i = messages.firstIndex(where: { $0.id == m.id }) { messages[i] = m }
        if saveNow { do { try db?.save(m) } catch { storageError = (error as? LocalizedError)?.errorDescription } }
    }

    func append(_ m: AIChatMessage) {
        if m.conversationID == selectedID { messages.append(m) }
        do { try db?.save(m) } catch { storageError = (error as? LocalizedError)?.errorDescription }
    }

    func setActiveLeaf(_ id: String?) {
        guard var c = selected else { return }
        c.activeLeafID = id
        update(c)
    }

    public func message(_ id: String) -> AIChatMessage? { messages.first { $0.id == id } }

    public func setExcluded(_ id: String, _ v: Bool) { guard var m = message(id) else { return }; m.excluded = v; updateMessage(m) }
    public func setPinned(_ id: String, _ v: Bool) { guard var m = message(id) else { return }; m.pinned = v; updateMessage(m) }
    public func setRating(_ id: String, _ v: Int) { guard var m = message(id) else { return }; m.rating = max(-1, min(1, v)); updateMessage(m) }

    /// Удаляет сообщение. Дочерние сообщения переподчиняются родителю: ветка не рвётся. Если оно было концом активной ветки, активным становится родитель.
    public func deleteMessage(_ id: String) {
        guard let m = message(id), !isGenerating(message: id) else { return }
        let parent = m.parentID
        try? db?.deleteMessage(id: id)
        messages = (try? db?.messages(conversationID: m.conversationID)) ?? messages.filter { $0.id != id }
        if selected?.activeLeafID == id { setActiveLeaf(parent) }
    }

    // MARK: Остановка

    /// Остановка генерации: соединение закрывается, уже полученный текст остаётся в сообщении со статусом «Остановлено пользователем».
    public func stop(_ convID: String? = nil) {
        guard let id = convID ?? selectedID else { return }
        for (mid, cid) in generatingMessages where cid == id { tasks[mid]?.cancel() }
        if isSearching { searchTask?.cancel() }
    }

    public func stopAll() { tasks.values.forEach { $0.cancel() } }

    /// Подождать, пока завершатся все генерации (для тестов и корректного выхода).
    public func waitUntilIdle(timeout: TimeInterval = 10) async {
        let end = Date().addingTimeInterval(timeout)
        while anyGenerating, Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    }
}
