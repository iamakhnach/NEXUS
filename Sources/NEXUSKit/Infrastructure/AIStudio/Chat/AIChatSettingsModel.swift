import Foundation

// Иерархия настроек чата. Приоритет однозначен: чат > профиль > модель > глобальное значение.
// Для параметров генерации поля накладываются по одному: каждое поле берётся из самого специфичного слоя, где оно задано.

public struct AILanguage: Codable, Equatable, Sendable, Identifiable {
    public var code: String
    public var name: String
    public var id: String { code }
    public init(code: String, name: String) { self.code = code; self.name = name }
    public static let auto = AILanguage(code: "auto", name: "Автоматически")
    public static let defaults: [AILanguage] = [.auto, AILanguage(code: "ru", name: "Русский"), AILanguage(code: "ja", name: "Японский"), AILanguage(code: "en", name: "Английский")]
}

public enum AIDateFormat: String, Codable, CaseIterable, Sendable, Identifiable {
    case time, short, medium, long, iso
    public var id: String { rawValue }
    public var title: String { L10n.t("ai.chat.dateFormat.\(rawValue)") }

    public func format(_ d: Date, locale: Locale = Locale(identifier: "ru_RU")) -> String {
        let f = DateFormatter(); f.locale = locale
        switch self {
        case .time: f.dateFormat = "HH:mm:ss"
        case .short: f.dateFormat = "dd.MM HH:mm"
        case .medium: f.dateFormat = "dd.MM.yyyy HH:mm:ss"
        case .long: f.dateFormat = "d MMMM yyyy, HH:mm:ss"
        case .iso: let i = ISO8601DateFormatter(); i.timeZone = .current; return i.string(from: d)
        }
        return f.string(from: d)
    }
}

public struct AIChatAppearance: Codable, Equatable, Sendable {
    public var fontSize: Double = 14
    public var fontName: String = ""            // пусто — системный шрифт
    public var codeFontName: String = ""
    public var lineSpacing: Double = 3
    public var maxWidth: Double = 860
    public var compact = false
    public var userBubble = true
    public var userFontScale: Double = 1.0
    public var modelFontScale: Double = 1.0
    public var showLineNumbers = true
    public var collapseCodeAfterLines = 40
    public init() {}
}

public struct AINotificationSettings: Codable, Equatable, Sendable {
    public var soundOnFinish = false
    public var soundOnError = true
    public var systemOnFinish = false
    public var systemOnError = true
    /// Не уведомлять, если окно чата в фокусе.
    public var onlyWhenInactive = true
    public init() {}
}

public struct AISearchSettings: Codable, Equatable, Sendable {
    public enum TimeRange: String, Codable, CaseIterable, Sendable, Identifiable {
        case day, week, month, year, any
        public var id: String { rawValue }
        public var title: String { L10n.t("ai.search.range.\(rawValue)") }
    }
    public var queryCount = 1
    public var maxSources = 5
    /// Глубина: 1 — только краткие выдержки провайдера, 2 — расширенные (там, где провайдер их отдаёт).
    public var depth = 1
    public var timeRange: TimeRange = .any
    public var preferredDomains: [String] = []
    public var excludedDomains: [String] = []
    public var language = ""
    public var region = ""
    public var providerID: String?
    public var providers: [AISearchProviderConfig] = []
    /// При ошибке провайдера: true — отправить запрос без результатов поиска (с пометкой), false — остановиться.
    public var continueOnError = true
    /// Провайдер DuckDuckGo добавлен автоматически один раз; удалённый пользователем заново не появляется.
    public var defaultsSeeded = false
    public init() {}

    enum CodingKeys: String, CodingKey { case defaultsSeeded, queryCount, maxSources, depth, timeRange, preferredDomains, excludedDomains, language, region, providerID, providers, continueOnError }
    public init(from decoder: Decoder) throws {
        let d = AISearchSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        queryCount = try c.decodeIfPresent(Int.self, forKey: .queryCount) ?? d.queryCount; maxSources = try c.decodeIfPresent(Int.self, forKey: .maxSources) ?? d.maxSources
        depth = try c.decodeIfPresent(Int.self, forKey: .depth) ?? d.depth; timeRange = try c.decodeIfPresent(TimeRange.self, forKey: .timeRange) ?? d.timeRange
        preferredDomains = try c.decodeIfPresent([String].self, forKey: .preferredDomains) ?? []; excludedDomains = try c.decodeIfPresent([String].self, forKey: .excludedDomains) ?? []
        language = try c.decodeIfPresent(String.self, forKey: .language) ?? ""; region = try c.decodeIfPresent(String.self, forKey: .region) ?? ""
        providerID = try c.decodeIfPresent(String.self, forKey: .providerID); providers = try c.decodeIfPresent([AISearchProviderConfig].self, forKey: .providers) ?? []
        continueOnError = try c.decodeIfPresent(Bool.self, forKey: .continueOnError) ?? true
        defaultsSeeded = try c.decodeIfPresent(Bool.self, forKey: .defaultsSeeded) ?? false
    }
}

public struct AIChatGlobalSettings: Codable, Equatable, Sendable {
    public var confirmSend = false
    public var confirmRegeneration = false
    public var reasoning: AIReasoningLevel?
    public var thinkingLanguage = "auto"
    public var answerLanguage = "auto"
    /// Выключатель языковых инструкций целиком.
    public var languageInstructions = true
    public var languages: [AILanguage] = AILanguage.defaults
    public var showReasoning = true
    public var searchAllowed = false
    public var searchMode: AISearchMode = .off
    public var search = AISearchSettings()
    public var diagnosticsMode: AIDiagnosticsMode = .compact
    public var diagnosticsMetrics: [String] = []
    public var dateFormat: AIDateFormat = .medium
    public var showMessageTimes = true
    public var autoSummary = false
    public var summaryThresholdPercent = 85.0
    public var contextWarnPercent = 85.0
    public var appearance = AIChatAppearance()
    public var notifications = AINotificationSettings()
    public var paramProfileID: String?
    public var defaultProfileID: String?
    public var params = AIChatParams()
    public var autoScroll = true
    /// Документы, подключённые ко всем чатам (в порядке применения).
    public var documentIDs: [String] = []
    /// Переопределённые горячие клавиши; отсутствующее действие использует сочетание по умолчанию.
    public var hotkeys: [String: AIHotkey] = [:]
    public init() {}

    public func hotkey(_ a: AIHotkeyAction) -> AIHotkey { hotkeys[a.rawValue] ?? a.defaultKey }

    enum CodingKeys: String, CodingKey { case hotkeys, documentIDs, confirmSend, confirmRegeneration, reasoning, thinkingLanguage, answerLanguage, languageInstructions, languages, showReasoning, searchAllowed, searchMode, search,
        diagnosticsMode, diagnosticsMetrics, dateFormat, showMessageTimes, autoSummary, summaryThresholdPercent, contextWarnPercent, appearance, notifications, paramProfileID, defaultProfileID, params, autoScroll }

    /// Старые файлы настроек читаются: недостающие поля получают значения по умолчанию.
    public init(from decoder: Decoder) throws {
        let d = AIChatGlobalSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        confirmSend = try c.decodeIfPresent(Bool.self, forKey: .confirmSend) ?? d.confirmSend
        confirmRegeneration = try c.decodeIfPresent(Bool.self, forKey: .confirmRegeneration) ?? d.confirmRegeneration
        reasoning = try c.decodeIfPresent(AIReasoningLevel.self, forKey: .reasoning)
        thinkingLanguage = try c.decodeIfPresent(String.self, forKey: .thinkingLanguage) ?? d.thinkingLanguage
        answerLanguage = try c.decodeIfPresent(String.self, forKey: .answerLanguage) ?? d.answerLanguage
        languageInstructions = try c.decodeIfPresent(Bool.self, forKey: .languageInstructions) ?? d.languageInstructions
        languages = try c.decodeIfPresent([AILanguage].self, forKey: .languages) ?? d.languages
        showReasoning = try c.decodeIfPresent(Bool.self, forKey: .showReasoning) ?? d.showReasoning
        searchAllowed = try c.decodeIfPresent(Bool.self, forKey: .searchAllowed) ?? d.searchAllowed
        searchMode = try c.decodeIfPresent(AISearchMode.self, forKey: .searchMode) ?? d.searchMode
        search = try c.decodeIfPresent(AISearchSettings.self, forKey: .search) ?? d.search
        diagnosticsMode = try c.decodeIfPresent(AIDiagnosticsMode.self, forKey: .diagnosticsMode) ?? d.diagnosticsMode
        diagnosticsMetrics = try c.decodeIfPresent([String].self, forKey: .diagnosticsMetrics) ?? d.diagnosticsMetrics
        dateFormat = try c.decodeIfPresent(AIDateFormat.self, forKey: .dateFormat) ?? d.dateFormat
        showMessageTimes = try c.decodeIfPresent(Bool.self, forKey: .showMessageTimes) ?? d.showMessageTimes
        autoSummary = try c.decodeIfPresent(Bool.self, forKey: .autoSummary) ?? d.autoSummary
        summaryThresholdPercent = try c.decodeIfPresent(Double.self, forKey: .summaryThresholdPercent) ?? d.summaryThresholdPercent
        contextWarnPercent = try c.decodeIfPresent(Double.self, forKey: .contextWarnPercent) ?? d.contextWarnPercent
        appearance = try c.decodeIfPresent(AIChatAppearance.self, forKey: .appearance) ?? d.appearance
        notifications = try c.decodeIfPresent(AINotificationSettings.self, forKey: .notifications) ?? d.notifications
        paramProfileID = try c.decodeIfPresent(String.self, forKey: .paramProfileID)
        defaultProfileID = try c.decodeIfPresent(String.self, forKey: .defaultProfileID)
        params = try c.decodeIfPresent(AIChatParams.self, forKey: .params) ?? d.params
        autoScroll = try c.decodeIfPresent(Bool.self, forKey: .autoScroll) ?? d.autoScroll
        documentIDs = try c.decodeIfPresent([String].self, forKey: .documentIDs) ?? d.documentIDs
        hotkeys = try c.decodeIfPresent([String: AIHotkey].self, forKey: .hotkeys) ?? [:]
    }
}

/// Значения по умолчанию для конкретной модели конкретного endpoint.
public struct AIModelDefaults: Codable, Equatable, Sendable {
    public var reasoning: AIReasoningLevel?
    public var params: AIChatParams?
    public var showReasoning: Bool?
    public var capabilities: AICapabilityOverride?
    public init() {}
    public var isEmpty: Bool { reasoning == nil && (params?.isEmpty ?? true) && showReasoning == nil && capabilities == nil }
}

/// Возможности, объявленные пользователем вместо автоматически определённых.
public struct AICapabilityOverride: Codable, Equatable, Sendable {
    public var reasoning: AIReasoningCapability?
    public var topK: Bool?
    public var repeatPenalty: Bool?
    public var stop: Bool?
    public var seed: Bool?
    public var temperature: Bool?
    public var topP: Bool?
    public var maxTokens: Bool?
    public var contextLimit: Int?
    public var vision: Bool?
    public init() {}
}

// MARK: - Применённые значения

public enum AISettingSource: String, Codable, Sendable {
    case global, model, profile, chat, capability
    public var title: String { L10n.t("ai.chat.source.\(rawValue)") }
}

public struct AIApplied<T: Equatable & Sendable>: Equatable, Sendable {
    public var value: T
    public var source: AISettingSource
    public init(value: T, source: AISettingSource) { self.value = value; self.source = source }
}

public struct AIResolvedChatSettings: Equatable, Sendable {
    public var reasoning: AIApplied<AIReasoningLevel?>
    public var thinkingLanguage: AIApplied<String>
    public var answerLanguage: AIApplied<String>
    public var showReasoning: AIApplied<Bool>
    public var searchMode: AIApplied<AISearchMode>
    public var params: AIChatParams
    /// Слой, из которого взято каждое поле параметров (по имени: temperature, top_p, ...).
    public var paramSources: [String: AISettingSource]
    public var diagnosticsMode: AIApplied<AIDiagnosticsMode>
    public var useSummary: AIApplied<Bool>
}

public enum AIChatSettingsResolver {
    /// - Parameters:
    ///   - paramProfiles: словарь профилей параметров по id (глобальный профиль, профиль поведения, профиль чата).
    public static func resolve(global g: AIChatGlobalSettings, model: AIModelDefaults?, profile: AIBehaviorProfile?, chat: AIConversation?, paramProfiles: [String: AIParamProfile] = [:]) -> AIResolvedChatSettings {
        func pick<T: Equatable & Sendable>(_ globalV: T, _ modelV: T?, _ profileV: T?, _ chatV: T?) -> AIApplied<T> {
            if let v = chatV { return AIApplied(value: v, source: .chat) }
            if let v = profileV { return AIApplied(value: v, source: .profile) }
            if let v = modelV { return AIApplied(value: v, source: .model) }
            return AIApplied(value: globalV, source: .global)
        }
        let ov = chat?.overrides
        // Рассуждение: nil на любом слое = «не задано»; слой «чат» может явно задать «Выключено».
        var reasoning: AIApplied<AIReasoningLevel?> = AIApplied(value: g.reasoning, source: .global)
        if let v = model?.reasoning { reasoning = AIApplied(value: v, source: .model) }
        if let v = profile?.reasoning { reasoning = AIApplied(value: v, source: .profile) }
        if let v = ov?.reasoning { reasoning = AIApplied(value: v, source: .chat) }
        // Параметры: слой за слоем, поле за полем.
        var params = AIChatParams(), sources: [String: AISettingSource] = [:]
        func layer(_ p: AIChatParams?, _ s: AISettingSource) {
            guard let p else { return }
            func set<V>(_ key: String, _ old: V?, _ new: V?) { if new != nil { sources[key] = s }; _ = old }
            set("temperature", params.temperature, p.temperature); set("top_p", params.topP, p.topP); set("max_tokens", params.maxTokens, p.maxTokens); set("top_k", params.topK, p.topK)
            set("repeat_penalty", params.repeatPenalty, p.repeatPenalty); set("stop", params.stop, p.stop); set("seed", params.seed, p.seed)
            params = params.overlaid(by: p)
        }
        layer(g.paramProfileID.flatMap { paramProfiles[$0]?.params }, .global)
        layer(g.params, .global)
        layer(model?.params, .model)
        layer(profile?.paramProfileID.flatMap { paramProfiles[$0]?.params }, .profile)
        layer(profile?.params, .profile)
        layer(ov?.paramProfileID.flatMap { paramProfiles[$0]?.params }, .chat)
        layer(chat?.params, .chat)
        layer(ov?.params, .chat)
        return AIResolvedChatSettings(
            reasoning: reasoning,
            thinkingLanguage: pick(g.thinkingLanguage, nil, profile?.thinkingLanguage, ov?.thinkingLanguage),
            answerLanguage: pick(g.answerLanguage, nil, profile?.answerLanguage, ov?.answerLanguage),
            showReasoning: pick(g.showReasoning, model?.showReasoning, profile?.showReasoning, ov?.showReasoning),
            searchMode: pick(g.searchMode, nil, profile?.searchMode, ov?.searchMode),
            params: params, paramSources: sources,
            diagnosticsMode: pick(g.diagnosticsMode, nil, nil, ov?.diagnosticsMode),
            useSummary: pick(true, nil, nil, ov?.useSummary))
    }

    public static func modelKey(endpointID: String?, model: String) -> String { "\(endpointID ?? "-")|\(model)" }
}

/// Показатели, которые можно выбрать для технической панели сообщения.
public enum AIDiagMetric: String, CaseIterable, Codable, Sendable, Identifiable {
    case status, finishReason, totalTime, ttft, ttfc, serverPrompt, promptTokens, completionTokens, totalTokens, promptSpeed, genSpeed, cachedTokens
    case timeSent, timeStarted, timeFinished, timeLastToken, requestInfo, timeline
    public var id: String { rawValue }
    public var title: String { L10n.t("ai.chat.diag.metric.\(rawValue)") }

    /// Набор показателей режима. Выбранные пользователем показатели добавляются к режиму.
    public static func base(_ mode: AIDiagnosticsMode) -> [AIDiagMetric] {
        switch mode {
        case .compact: return [.totalTime, .completionTokens, .genSpeed, .finishReason]
        case .extended: return [.status, .finishReason, .totalTime, .ttft, .promptTokens, .completionTokens, .promptSpeed, .genSpeed]
        case .detailed: return AIDiagMetric.allCases
        }
    }

    public static func visible(mode: AIDiagnosticsMode, selected: [String]) -> Set<AIDiagMetric> {
        Set(base(mode)).union(selected.compactMap(AIDiagMetric.init(rawValue:)))
    }
}

// MARK: - Горячие клавиши

public enum AIHotkeyAction: String, CaseIterable, Codable, Sendable, Identifiable {
    case send, newline, stop, search, quote, modelNext, modelPrevious, newChat
    public var id: String { rawValue }
    public var title: String { L10n.t("ai.chat.hotkey.\(rawValue)") }
    public var defaultKey: AIHotkey {
        switch self {
        case .send: return AIHotkey(key: "return", modifiers: ["command"])
        case .newline: return AIHotkey(key: "return", modifiers: ["shift"])
        case .stop: return AIHotkey(key: ".", modifiers: ["command"])
        case .search: return AIHotkey(key: "f", modifiers: ["command", "shift"])
        case .quote: return AIHotkey(key: "q", modifiers: ["command", "shift"])
        case .modelNext: return AIHotkey(key: "]", modifiers: ["command", "option"])
        case .modelPrevious: return AIHotkey(key: "[", modifiers: ["command", "option"])
        case .newChat: return AIHotkey(key: "n", modifiers: ["command", "shift"])
        }
    }
}

/// Сочетание клавиш: клавиша («a», «return», «escape», «f5») и модификаторы (command, shift, option, control).
public struct AIHotkey: Codable, Equatable, Sendable, Hashable {
    public var key: String
    public var modifiers: [String]
    public init(key: String, modifiers: [String]) { self.key = key.lowercased(); self.modifiers = modifiers.sorted() }

    public func matches(key k: String, modifiers m: Set<String>) -> Bool { key == k.lowercased() && Set(modifiers) == m }

    /// Сочетания, которые занимает система или само приложение: их переназначать нельзя.
    static let reserved: [AIHotkey] = [("q", ["command"]), ("w", ["command"]), ("h", ["command"]), ("m", ["command"]), ("c", ["command"]), ("v", ["command"]), ("x", ["command"]), ("a", ["command"]), ("z", ["command"]),
                                      ("tab", ["command"]), (",", ["command"]), ("space", ["command"]), ("k", ["command"])].map { AIHotkey(key: $0.0, modifiers: $0.1) }

    /// Причина, по которой сочетание не подходит (nil — подходит). Простые клавиши без модификаторов допустимы только как «Return» для перевода строки/отправки и F-клавиши.
    public func problem(for action: AIHotkeyAction) -> String? {
        if Self.reserved.contains(self) { return L10n.t("ai.chat.hotkey.reserved") }
        let isFunction = key.hasPrefix("f") && Int(key.dropFirst()) != nil
        if modifiers.isEmpty && !(isFunction || ((action == .send || action == .newline) && key == "return")) { return L10n.t("ai.chat.hotkey.needModifier") }
        if modifiers == ["shift"] && key.count == 1 { return L10n.t("ai.chat.hotkey.needModifier") }
        return nil
    }

    public var display: String {
        let sym = ["control": "⌃", "option": "⌥", "shift": "⇧", "command": "⌘"]
        let order = ["control", "option", "shift", "command"]
        let mods = order.filter { modifiers.contains($0) }.map { sym[$0]! }.joined()
        let names = ["return": "↩", "escape": "⎋", "tab": "⇥", "space": "␣", "delete": "⌫", "up": "↑", "down": "↓", "left": "←", "right": "→"]
        return mods + (names[key] ?? key.uppercased())
    }
}
