import Foundation

// Модели расширенного чата. Чат остаётся обычным диалогом с языковой моделью: никаких инструментов, агентов,
// доступа к файловой системе или терминала через модель.

// MARK: - Рассуждение (reasoning)

public enum AIReasoningLevel: String, Codable, CaseIterable, Sendable, Identifiable {
    case off, minimal, low, medium, high, maximum
    public var id: String { rawValue }
    public var title: String { L10n.t("ai.chat.reasoning.level.\(rawValue)") }
    /// Значение в запросе (имена уровней у разных API совпадают лишь частично; набор уровней модель объявляет сама).
    var wire: String { switch self { case .off: return "none"; case .maximum: return "max"; default: return rawValue } }
}

public enum AIReasoningStyle: String, Codable, Sendable {
    /// Нет управления уровнем рассуждения.
    case none
    /// OpenAI-совместимое поле `reasoning_effort`.
    case openAIEffort
    /// llama.cpp: `chat_template_kwargs.reasoning_effort` (шаблон чата модели принимает такую переменную).
    case templateEffort
    /// llama.cpp: `chat_template_kwargs.enable_thinking` (включено/выключено).
    case enableThinking
}

public struct AIReasoningCapability: Codable, Equatable, Sendable {
    public enum Basis: String, Codable, Sendable {
        /// Подтверждено ответом runtime (например, шаблон чата из /props содержит переменную).
        case confirmedByRuntime
        /// Предположение по имени модели: не подтверждено.
        case assumedByName
        /// Объявлено пользователем для этой модели.
        case declaredByUser
        case none
        public var title: String { L10n.t("ai.chat.reasoning.basis.\(rawValue)") }
    }
    public var style: AIReasoningStyle
    public var levels: [AIReasoningLevel]
    public var basis: Basis
    public var note: String?

    public init(style: AIReasoningStyle, levels: [AIReasoningLevel], basis: Basis, note: String? = nil) { self.style = style; self.levels = levels; self.basis = basis; self.note = note }
    public static let unsupported = AIReasoningCapability(style: .none, levels: [], basis: .none, note: nil)
    public var isSupported: Bool { style != .none && !levels.isEmpty }
}

// MARK: - Цитаты

public struct AIQuote: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    /// Сообщение-источник (переход к нему по нажатию на цитату).
    public var messageID: String
    public var text: String
    public var comment: String
    public init(id: String = UUID().uuidString, messageID: String, text: String, comment: String = "") { self.id = id; self.messageID = messageID; self.text = text; self.comment = comment }
}

// MARK: - Веб-поиск (типы; реализация — AIWebSearch.swift)

public enum AISearchMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case off, auto, manual, explicitOnly
    public var id: String { rawValue }
    public var title: String { L10n.t("ai.search.mode.\(rawValue)") }
}

public struct AISearchSource: Codable, Equatable, Sendable, Identifiable {
    public var index: Int
    public var title: String
    public var url: String
    /// Дата публикации в том виде, как её отдал провайдер (не нормализуется и не выдумывается).
    public var date: String?
    public var snippet: String
    public var id: Int { index }
    public init(index: Int, title: String, url: String, date: String? = nil, snippet: String = "") { self.index = index; self.title = title; self.url = url; self.date = date; self.snippet = snippet }
}

// MARK: - Метаданные запроса

/// Из чего состоял запрос, на который получен ответ (раскрывается в технической панели).
public struct AIRequestMeta: Codable, Equatable, Sendable {
    public var endpointName: String?
    public var endpointKind: String?
    public var model: String?
    public var profileName: String?
    public var documents: [String] = []
    public var reasoning: String?
    /// Фактически отправленные параметры генерации (после фильтрации по возможностям).
    public var params: [String: String] = [:]
    /// Параметры, которые не отправлены, и причина.
    public var skipped: [String: String] = [:]
    public var instructionChars: Int?
    public var historyMessages: Int?
    public var attachments: [String] = []
    public var quotes: Int?
    public var summaryUsed: Bool?
    public var estimatedPromptTokens: Int?
    public var searchQueries: [String] = []
    public var sources: [AISearchSource] = []
    public var searchNote: String?
    /// Смещения (в символах), с которых начинаются продолжения ответа: прежние части не теряются.
    public var continuationOffsets: [Int] = []
    public var compareGroup: String?
    public init() {}
}

// MARK: - Переопределения чата

/// Настройки конкретного чата поверх профиля, модели и глобальных значений. nil — «не переопределено».
public struct AIChatOverrides: Codable, Equatable, Sendable {
    public var reasoning: AIReasoningLevel?
    public var thinkingLanguage: String?
    public var answerLanguage: String?
    public var showReasoning: Bool?
    public var searchMode: AISearchMode?
    public var params: AIChatParams?
    public var paramProfileID: String?
    /// Документы, подключённые именно к этому чату (порядок = порядок применения).
    public var documents: [AIDocRef] = []
    public var diagnosticsMode: AIDiagnosticsMode?
    public var useSummary: Bool?
    public init() {}
}

public struct AIDocRef: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var enabled: Bool
    public init(id: String, enabled: Bool = true) { self.id = id; self.enabled = enabled }
}

public enum AIDiagnosticsMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case compact, extended, detailed
    public var id: String { rawValue }
    public var title: String { L10n.t("ai.chat.diag.mode.\(rawValue)") }
}

// MARK: - Документы и профили

public struct AIDocumentKind: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var builtin: Bool
    public init(id: String, title: String, builtin: Bool = false) { self.id = id; self.title = title; self.builtin = builtin }

    public static let system = "system"
    public static let builtins: [AIDocumentKind] = [
        AIDocumentKind(id: "system", title: "Системный промпт", builtin: true),
        AIDocumentKind(id: "programming", title: "Правила программирования", builtin: true),
        AIDocumentKind(id: "design", title: "Правила дизайна", builtin: true),
        AIDocumentKind(id: "architecture", title: "Архитектурные принципы", builtin: true),
        AIDocumentKind(id: "formatting", title: "Правила оформления ответов", builtin: true),
        AIDocumentKind(id: "user", title: "Пользовательские инструкции", builtin: true),
    ]
}

public struct AIDocument: Codable, Equatable, Sendable, Identifiable {
    public enum Format: String, Codable, Sendable { case markdown, text }
    public var id: String
    public var kind: String
    public var title: String
    public var content: String
    public var format: Format
    public var createdAt: Date
    public var updatedAt: Date
    public init(id: String = UUID().uuidString, kind: String, title: String, content: String = "", format: Format = .markdown, createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id; self.kind = kind; self.title = title; self.content = content; self.format = format; self.createdAt = createdAt; self.updatedAt = updatedAt
    }
}

public struct AIBehaviorProfile: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var builtin: Bool
    public var summary: String
    /// Документы профиля в порядке применения.
    public var documentIDs: [String]
    public var reasoning: AIReasoningLevel?
    public var thinkingLanguage: String?
    public var answerLanguage: String?
    public var paramProfileID: String?
    public var params: AIChatParams?
    public var showReasoning: Bool?
    public var searchMode: AISearchMode?
    public init(id: String = UUID().uuidString, name: String, builtin: Bool = false, summary: String = "", documentIDs: [String] = [], reasoning: AIReasoningLevel? = nil,
                thinkingLanguage: String? = nil, answerLanguage: String? = nil, paramProfileID: String? = nil, params: AIChatParams? = nil, showReasoning: Bool? = nil, searchMode: AISearchMode? = nil) {
        self.id = id; self.name = name; self.builtin = builtin; self.summary = summary; self.documentIDs = documentIDs; self.reasoning = reasoning
        self.thinkingLanguage = thinkingLanguage; self.answerLanguage = answerLanguage; self.paramProfileID = paramProfileID; self.params = params; self.showReasoning = showReasoning; self.searchMode = searchMode
    }
}

public struct AIParamProfile: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var params: AIChatParams
    public var builtin: Bool
    public init(id: String = UUID().uuidString, name: String, params: AIChatParams, builtin: Bool = false) { self.id = id; self.name = name; self.params = params; self.builtin = builtin }
}

// MARK: - Прочее

public struct AITemplate: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var category: String
    public var title: String
    /// Текст с переменными вида {{имя}}.
    public var body: String
    public init(id: String = UUID().uuidString, category: String = "Общие", title: String, body: String) { self.id = id; self.category = category; self.title = title; self.body = body }

    public var variables: [String] {
        var out: [String] = []
        let ns = body as NSString
        guard let re = try? NSRegularExpression(pattern: #"\{\{\s*([^{}\s][^{}]*?)\s*\}\}"#) else { return out }
        re.enumerateMatches(in: body, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            if let m, m.numberOfRanges > 1 { let v = ns.substring(with: m.range(at: 1)); if !out.contains(v) { out.append(v) } }
        }
        return out
    }

    public func render(_ values: [String: String]) -> String {
        var s = body
        for v in variables { s = s.replacingOccurrences(of: "{{\(v)}}", with: values[v] ?? "").replacingOccurrences(of: "{{ \(v) }}", with: values[v] ?? "") }
        return s
    }
}

public struct AIAttachment: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var conversationID: String
    public var name: String
    public var mime: String
    public var sizeBytes: Int
    /// Извлечённый текст (nil — формат не поддержан или текст извлечь не удалось).
    public var text: String?
    public var included: Bool
    public var truncated: Bool
    public var unsupportedReason: String?
    public var createdAt: Date
    public init(id: String = UUID().uuidString, conversationID: String, name: String, mime: String, sizeBytes: Int, text: String?, included: Bool = true, truncated: Bool = false, unsupportedReason: String? = nil, createdAt: Date = Date()) {
        self.id = id; self.conversationID = conversationID; self.name = name; self.mime = mime; self.sizeBytes = sizeBytes; self.text = text; self.included = included
        self.truncated = truncated; self.unsupportedReason = unsupportedReason; self.createdAt = createdAt
    }
}

public struct AISummary: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var conversationID: String
    public var text: String
    /// Сводка заменяет сообщения ветки до этого сообщения включительно.
    public var coversUntilMessageID: String
    public var enabled: Bool
    public var automatic: Bool
    public var createdAt: Date
    public var updatedAt: Date
    public init(id: String = UUID().uuidString, conversationID: String, text: String, coversUntilMessageID: String, enabled: Bool = true, automatic: Bool = false, createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id; self.conversationID = conversationID; self.text = text; self.coversUntilMessageID = coversUntilMessageID; self.enabled = enabled; self.automatic = automatic
        self.createdAt = createdAt; self.updatedAt = updatedAt
    }
}

/// Запись журнала ошибок чата. Секреты и ключи в журнал не попадают (текст проходит через `AIRedactor`).
public struct AIChatErrorEntry: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable { case api, connection, generation, search, storage }
    public var id: String
    public var at: Date
    public var kind: Kind
    public var endpointName: String?
    public var model: String?
    public var message: String
    public init(id: String = UUID().uuidString, at: Date = Date(), kind: Kind, endpointName: String?, model: String?, message: String) {
        self.id = id; self.at = at; self.kind = kind; self.endpointName = endpointName; self.model = model; self.message = AIRedactor.clean(message, maxLength: 600)
    }
}

public extension AIChatMessageStatus {
    var title: String { L10n.t("ai.chat.status.\(rawValue)") }
}
