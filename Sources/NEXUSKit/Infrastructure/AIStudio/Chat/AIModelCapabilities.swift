import Foundation

/// Что умеет конкретная модель на конкретном endpoint. Источники по убыванию достоверности: объявлено пользователем → подтверждено ответом
/// runtime (/props) → предположено по имени модели. Предположения помечаются и в интерфейсе, и в данных.
public struct AIModelCapabilities: Equatable, Sendable {
    public var runtime: AIRuntimeCapabilities
    public var reasoning: AIReasoningCapability
    /// Размер контекста, если его сообщил runtime или задал пользователь.
    public var contextLimit: Int?
    public var contextLimitSource: AIReasoningCapability.Basis?
    /// Приложение отправляет только текст; поддержка изображений моделью не заявляется.
    public var vision: Bool
    public var chatTemplateKnown: Bool
}

public enum AIModelCapabilityDetector {
    public struct Props: Equatable, Sendable {
        public var chatTemplate: String?
        public var contextSize: Int?
        public var modelName: String?
        public var hasVision: Bool?
    }

    public static func parseProps(_ data: Data?) -> Props? {
        guard let data, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var p = Props()
        p.chatTemplate = j["chat_template"] as? String
        if let g = j["default_generation_settings"] as? [String: Any] { p.contextSize = (g["n_ctx"] as? NSNumber)?.intValue }
        if p.contextSize == nil { p.contextSize = (j["n_ctx"] as? NSNumber)?.intValue }
        p.modelName = (j["model_alias"] as? String) ?? (j["model_path"] as? String)
        if let m = j["modalities"] as? [String: Any] { p.hasVision = m["vision"] as? Bool }
        guard p.chatTemplate != nil || p.contextSize != nil else { return nil }
        return p
    }

    public static func detect(kind: AIEndpoint.Kind, model: String, base: AIRuntimeCapabilities, props: Props?, override: AICapabilityOverride?) -> AIModelCapabilities {
        var rt = base
        var reasoning = AIReasoningCapability.unsupported
        let lower = model.lowercased()
        let template = props?.chatTemplate ?? ""

        if !template.isEmpty {
            if template.contains("reasoning_effort") {
                reasoning = AIReasoningCapability(style: .templateEffort, levels: [.low, .medium, .high], basis: .confirmedByRuntime, note: L10n.t("ai.chat.reasoning.note.template"))
            } else if template.contains("enable_thinking") {
                reasoning = AIReasoningCapability(style: .enableThinking, levels: [.off, .high], basis: .confirmedByRuntime, note: L10n.t("ai.chat.reasoning.note.toggle"))
            }
        }
        if !reasoning.isSupported, props?.chatTemplate == nil {
            // Runtime ничего не сообщил — только предположение по имени, и оно явно помечено как неподтверждённое.
            if lower.contains("gpt-oss") {
                reasoning = AIReasoningCapability(style: kind == .llamaCpp ? .templateEffort : .openAIEffort, levels: [.low, .medium, .high], basis: .assumedByName, note: L10n.t("ai.chat.reasoning.note.assumed"))
            } else if kind == .openAICompatible, lower.range(of: #"^(o[1-9]|gpt-5)"#, options: .regularExpression) != nil {
                reasoning = AIReasoningCapability(style: .openAIEffort, levels: [.minimal, .low, .medium, .high], basis: .assumedByName, note: L10n.t("ai.chat.reasoning.note.assumed"))
            }
        }

        var context = props?.contextSize
        var contextBasis: AIReasoningCapability.Basis? = context == nil ? nil : .confirmedByRuntime
        var vision = props?.hasVision ?? false

        if let o = override {
            if let r = o.reasoning { reasoning = r; reasoning.basis = .declaredByUser }
            if let v = o.temperature { rt.temperature = v }
            if let v = o.topP { rt.topP = v }
            if let v = o.maxTokens { rt.maxTokens = v }
            if let v = o.topK { rt.topK = v }
            if let v = o.repeatPenalty { rt.repeatPenalty = v }
            if let v = o.stop { rt.stop = v }
            if let v = o.seed { rt.seed = v }
            if let c = o.contextLimit, c > 0 { context = c; contextBasis = .declaredByUser }
            if let v = o.vision { vision = v }
        }
        return AIModelCapabilities(runtime: rt, reasoning: reasoning, contextLimit: context, contextLimitSource: contextBasis, vision: vision, chatTemplateKnown: !template.isEmpty)
    }
}
