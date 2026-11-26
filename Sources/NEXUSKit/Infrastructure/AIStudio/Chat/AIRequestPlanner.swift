import Foundation

public struct AIPlanInput: Sendable {
    public var conversation: AIConversation
    /// Путь активной ветки (корень → последнее сообщение). Для обычной отправки заканчивается сообщением пользователя.
    public var path: [AIChatMessage]
    public var documents: [AIDocument]
    public var globalDocumentIDs: [String]
    public var profile: AIBehaviorProfile?
    public var global: AIChatGlobalSettings
    public var modelDefaults: AIModelDefaults?
    public var paramProfiles: [String: AIParamProfile]
    public var capabilities: AIModelCapabilities
    public var endpointName: String?
    public var endpointKind: String?
    public var attachments: [AIAttachment]
    public var summaries: [AISummary]
    /// Блок результатов веб-поиска (уже подготовленный) и источники, на которые он ссылается.
    public var searchBlock: String?
    public var searchSources: [AISearchSource]
    public var searchQueries: [String]
    public var searchNote: String?
    /// Продолжение оборванного ответа: последний элемент пути — неполный ответ ассистента.
    public var continuation: Bool
    /// Отправляется ли на самом деле (false — только предпросмотр). Тело запроса строится одинаково.
    public var stream: Bool

    public init(conversation: AIConversation, path: [AIChatMessage], documents: [AIDocument] = [], globalDocumentIDs: [String] = [], profile: AIBehaviorProfile? = nil,
                global: AIChatGlobalSettings = AIChatGlobalSettings(), modelDefaults: AIModelDefaults? = nil, paramProfiles: [String: AIParamProfile] = [:], capabilities: AIModelCapabilities,
                endpointName: String? = nil, endpointKind: String? = nil, attachments: [AIAttachment] = [], summaries: [AISummary] = [], searchBlock: String? = nil,
                searchSources: [AISearchSource] = [], searchQueries: [String] = [], searchNote: String? = nil, continuation: Bool = false, stream: Bool = true) {
        self.conversation = conversation; self.path = path; self.documents = documents; self.globalDocumentIDs = globalDocumentIDs; self.profile = profile; self.global = global
        self.modelDefaults = modelDefaults; self.paramProfiles = paramProfiles; self.capabilities = capabilities; self.endpointName = endpointName; self.endpointKind = endpointKind
        self.attachments = attachments; self.summaries = summaries; self.searchBlock = searchBlock; self.searchSources = searchSources; self.searchQueries = searchQueries
        self.searchNote = searchNote; self.continuation = continuation; self.stream = stream
    }
}

public struct AIPlannedRequest: Sendable {
    public var turns: [AIChatTurn]
    public var body: Data
    public var meta: AIRequestMeta
    public var sections: [AIInstructionSection]
    public var conflicts: [AIInstructionConflict]
    public var resolved: AIResolvedChatSettings
    public var estimatedPromptTokens: Int
    public var contextLimit: Int?
    /// Доля контекста, которую займёт запрос (nil — предел неизвестен). Значение приблизительное: считается по длине текста.
    public var contextFraction: Double?
    /// Сообщения истории, попавшие в запрос (id), и исключённые/скрытые сводкой/сбросом контекста.
    public var includedMessageIDs: [String]
    public var skippedMessageIDs: [String: String]
    public var effectiveReasoning: (style: AIReasoningStyle, level: AIReasoningLevel)?
    public var reasoningNote: String?
}

/// Единственное место, где собирается запрос: и отправка, и предпросмотр используют один результат, поэтому показанное = отправленному.
public enum AIRequestPlanner {
    public static func estimateTokens(_ s: String) -> Int { s.isEmpty ? 0 : Int((Double(s.count) / 3.5).rounded(.up)) }

    public static func userContent(_ m: AIChatMessage, attachments: [AIAttachment]) -> String {
        var parts: [String] = []
        for id in m.attachmentIDs {
            guard let a = attachments.first(where: { $0.id == id }), a.included, let t = a.text else { continue }
            parts.append(L10n.t("ai.chat.attachment.wrap", a.name, t))
        }
        for q in m.quotes {
            var s = L10n.t("ai.chat.quote.wrap", q.text.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n"))
            if !q.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { s += "\n" + L10n.t("ai.chat.quote.comment", q.comment) }
            parts.append(s)
        }
        if !m.content.isEmpty { parts.append(m.content) }
        return parts.joined(separator: "\n\n")
    }

    public static func plan(_ i: AIPlanInput) throws -> AIPlannedRequest {
        let c = i.conversation
        let resolved = AIChatSettingsResolver.resolve(global: i.global, model: i.modelDefaults, profile: i.profile, chat: c, paramProfiles: i.paramProfiles)

        // История: путь без исключённых, без сообщений до сброса контекста и до границы сводки.
        var path = i.path
        var skipped: [String: String] = [:]
        if let r = c.contextResetAfterID, let idx = path.firstIndex(where: { $0.id == r }) {
            for m in path[...idx] { skipped[m.id] = L10n.t("ai.chat.skip.reset") }
            path = Array(path[(idx + 1)...])
        }
        var summaryText: String?
        var summaryUsed = false
        if resolved.useSummary.value {
            let ids = Set(path.map(\.id))
            if let s = i.summaries.filter({ $0.enabled && ids.contains($0.coversUntilMessageID) }).max(by: { a, b in
                (path.firstIndex { $0.id == a.coversUntilMessageID } ?? 0) < (path.firstIndex { $0.id == b.coversUntilMessageID } ?? 0) }),
               let idx = path.firstIndex(where: { $0.id == s.coversUntilMessageID }) {
                for m in path[...idx] { skipped[m.id] = L10n.t("ai.chat.skip.summary") }
                path = Array(path[(idx + 1)...])
                summaryText = s.text; summaryUsed = true
            }
        }
        let lastID = path.last?.id
        var history: [AIChatMessage] = []
        for m in path {
            if m.excluded && m.id != lastID { skipped[m.id] = L10n.t("ai.chat.skip.excluded"); continue }
            if m.role == .assistant && m.content.isEmpty { skipped[m.id] = L10n.t("ai.chat.skip.empty"); continue }
            if m.role == .assistant, m.status == .failed || m.status == .streaming, !(i.continuation && m.id == lastID) { skipped[m.id] = L10n.t("ai.chat.skip.failed"); continue }
            history.append(m)
        }

        // Инструкции.
        let languageLines = AIInstructionStack.languageLines(thinking: resolved.thinkingLanguage.value, answer: resolved.answerLanguage.value, enabled: i.global.languageInstructions, languages: i.global.languages)
        let effective = effectiveReasoning(resolved.reasoning.value, i.capabilities.reasoning)
        let info = (c.infoInContext && !c.infoText.isEmpty) ? c.infoText : nil
        let sections = AIInstructionStack.sections(documents: i.documents, global: i.globalDocumentIDs, profileDocs: i.profile?.documentIDs ?? [], chatDocs: c.overrides.documents,
                                                   chatPrompt: c.systemPrompt, languageLines: languageLines, info: info.map { L10n.t("ai.chat.info.wrap", $0) },
                                                   summary: summaryText.map { L10n.t("ai.chat.summary.wrap", $0) }, searchBlock: i.searchBlock)
        var turns: [AIChatTurn] = []
        if let sys = AIInstructionStack.compose(sections) { turns.append(AIChatTurn(role: .system, content: sys)) }
        for m in history {
            let content = m.role == .user ? userContent(m, attachments: i.attachments) : m.content
            if !content.isEmpty { turns.append(AIChatTurn(role: m.role, content: content)) }
        }
        if i.continuation { turns.append(AIChatTurn(role: .user, content: AIContinuation.prompt)) }

        let rt = i.capabilities.runtime
        let body = try AIChatWire.body(model: c.model, turns: turns, params: resolved.params, capabilities: rt, stream: i.stream, reasoning: effective)
        let sent = AIChatWire.sentParams(resolved.params, rt)

        var meta = AIRequestMeta()
        meta.endpointName = i.endpointName; meta.endpointKind = i.endpointKind; meta.model = c.model
        meta.profileName = i.profile?.name
        meta.documents = sections.filter { $0.documentID != nil }.map(\.title)
        meta.reasoning = effective.map { "\($0.level.title) (\($0.style.rawValue))" }
        meta.params = sent.values.mapValues { "\($0)" }
        meta.skipped = sent.skipped
        if effective == nil, let n = unsupportedReasoningNote(resolved.reasoning.value, i.capabilities.reasoning) { meta.skipped["reasoning_effort"] = n }
        meta.instructionChars = turns.first(where: { $0.role == .system })?.content.count
        meta.historyMessages = history.count
        meta.attachments = history.flatMap { $0.attachmentIDs }.compactMap { id in i.attachments.first { $0.id == id && $0.included && $0.text != nil }?.name }
        meta.quotes = history.reduce(0) { $0 + $1.quotes.count }
        meta.summaryUsed = summaryUsed
        meta.searchQueries = i.searchQueries; meta.sources = i.searchSources; meta.searchNote = i.searchNote
        let est = turns.reduce(0) { $0 + estimateTokens($1.content) + 4 }
        meta.estimatedPromptTokens = est

        let limit = i.capabilities.contextLimit
        return AIPlannedRequest(turns: turns, body: body, meta: meta, sections: sections, conflicts: AIInstructionStack.conflicts(sections), resolved: resolved, estimatedPromptTokens: est,
                                contextLimit: limit, contextFraction: limit.map { Double(est) / Double(max($0, 1)) }, includedMessageIDs: history.map(\.id), skippedMessageIDs: skipped,
                                effectiveReasoning: effective, reasoningNote: effective == nil ? unsupportedReasoningNote(resolved.reasoning.value, i.capabilities.reasoning) : nil)
    }

    /// Что реально уйдёт в запрос по рассуждению: запрошенный уровень принимается, только если модель его объявляет. Иначе поле не отправляется.
    public static func effectiveReasoning(_ requested: AIReasoningLevel?, _ cap: AIReasoningCapability) -> (style: AIReasoningStyle, level: AIReasoningLevel)? {
        guard let r = requested, cap.isSupported, cap.levels.contains(r) else { return nil }
        return (cap.style, r)
    }

    static func unsupportedReasoningNote(_ requested: AIReasoningLevel?, _ cap: AIReasoningCapability) -> String? {
        guard let r = requested else { return nil }
        if !cap.isSupported { return L10n.t("ai.chat.reasoning.unsupported") }
        if !cap.levels.contains(r) { return L10n.t("ai.chat.reasoning.levelUnavailable", r.title) }
        return nil
    }
}
