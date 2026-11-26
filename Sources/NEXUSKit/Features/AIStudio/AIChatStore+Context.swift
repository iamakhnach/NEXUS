import Foundation

/// Заполнение контекста. Токены считает сервер только по уже выполненным запросам; будущий запрос оценивается по длине текста,
/// поэтому такое значение всегда помечается как приблизительное.
public struct AIContextUsage: Equatable, Sendable {
    public var usedTokens: Int
    public var limit: Int?
    public var fraction: Double?
    /// true — число целиком оценка по длине текста; false — основано на счётчиках сервера (плюс оценка нового сообщения, если оно есть).
    public var approximate: Bool
    public var limitSource: AIReasoningCapability.Basis?
    public var warn: Bool
}

extension AIChatStore {
    /// Использование контекста для запроса, который уйдёт сейчас (с текстом в поле ввода).
    public func contextUsage() -> AIContextUsage? {
        guard let plan = previewPlan() else { return nil }
        let caps = selectedCapabilities
        var used = plan.estimatedPromptTokens
        var approx = true
        // Если последний ответ на ветке дал счётчики сервера, опираемся на них: prompt + completion уже занимают контекст.
        if let last = visible.last(where: { $0.role == .assistant && $0.status == .complete }), let pt = last.stats?.promptTokens, let ct = last.stats?.completionTokens {
            let afterLast = visible.drop { $0.id != last.id }.dropFirst().reduce(0) { $0 + AIRequestPlanner.estimateTokens($1.content) + 4 }
            let draftText = AIRequestPlanner.estimateTokens(draft.text) + draft.quotes.reduce(0) { $0 + AIRequestPlanner.estimateTokens($1.text) }
            // Системные инструкции в prompt_tokens уже учтены, если они не менялись; иначе разница в оценке.
            used = pt + ct + afterLast + draftText
            approx = false
        }
        let limit = caps?.contextLimit
        let frac = limit.map { Double(used) / Double(max($0, 1)) }
        return AIContextUsage(usedTokens: used, limit: limit, fraction: frac, approximate: approx, limitSource: caps?.contextLimitSource, warn: (frac ?? 0) * 100 >= global.contextWarnPercent)
    }

    /// Предложить сводку (по настройке): контекст заполнен выше порога, а сводка ещё не использована. Сводка создаётся только после нажатия.
    public var shouldSuggestSummary: Bool {
        guard global.autoSummary, let u = contextUsage(), let f = u.fraction else { return false }
        return f * 100 >= global.summaryThresholdPercent && !summaries.contains { $0.enabled }
    }

    /// Граница сводки по умолчанию: всё, кроме двух последних сообщений (их модель увидит дословно).
    public func defaultSummaryBoundary() -> String? {
        let v = visible
        guard !v.isEmpty else { return nil }
        return v.count >= 4 ? v[v.count - 3].id : v.last?.id
    }

    // MARK: Сводка

    /// Просит модель этого же endpoint кратко изложить переписку до сообщения включительно. Результат сохраняется как сводка (можно править и отключать),
    /// в запросах она заменяет эти сообщения. Исходные сообщения остаются в чате.
    @discardableResult
    public func createSummary(coveringUntil messageID: String) async -> Bool {
        guard let c = selected, let r = ref(of: c), let backend = resolver(r.serverID, r.endpointID), !isSummarizing else { return false }
        let path = tree.path(to: messageID)
        var start = 0
        if let reset = c.contextResetAfterID, let i = path.firstIndex(where: { $0.id == reset }) { start = i + 1 }
        let included = path[start...].filter { !$0.excluded && !$0.content.isEmpty && $0.status != .failed }
        guard !included.isEmpty else { notice = L10n.t("ai.chat.summary.empty"); return false }
        var transcript = ""
        if let old = summaries.filter({ $0.enabled }).last { transcript += L10n.t("ai.chat.summary.previous", old.text) + "\n\n" }
        for m in included {
            let who = m.role == .user ? L10n.t("ai.chat.summary.user") : L10n.t("ai.chat.summary.assistant")
            transcript += "\(who): \(m.role == .user ? AIRequestPlanner.userContent(m, attachments: attachments) : m.content)\n\n"
        }
        let caps = capabilities(for: r, backend: backend)
        var params = AIChatParams(temperature: 0.2)
        params.maxTokens = 900
        let turns = [AIChatTurn(role: .system, content: L10n.t("ai.chat.summary.instruction")), AIChatTurn(role: .user, content: transcript)]
        guard let body = try? AIChatWire.body(model: r.model, turns: turns, params: params, capabilities: caps.runtime) else { return false }
        isSummarizing = true
        defer { isSummarizing = false }
        let outcome = await AIChatGenerator.run(transport: backend.transport, body: body) { _, _ in }
        guard outcome.status == .complete || outcome.status == .partial, !outcome.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let msg = outcome.error ?? L10n.t("ai.chat.error.empty")
            logError(kind: outcome.errorKind ?? .generation, endpoint: backend.name, model: r.model, message: msg)
            notice = L10n.t("ai.chat.summary.failed", msg)
            return false
        }
        saveSummary(AISummary(conversationID: c.id, text: outcome.content.trimmingCharacters(in: .whitespacesAndNewlines), coversUntilMessageID: messageID, automatic: false))
        return true
    }
}
