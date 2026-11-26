import Foundation

extension AIChatStore {
    /// Один запрос нескольким моделям. Сообщение пользователя создаётся один раз, ответы — соседние варианты с общей меткой сравнения;
    /// затем можно выбрать ответ, с которым продолжить диалог (остальные остаются вариантами). Веб-поиск при сравнении не выполняется.
    public func sendCompare(_ text: String, models: [AIModelRef]) {
        let unique = models.reduce(into: [AIModelRef]()) { if !$0.contains($1) { $0.append($1) } }
        guard unique.count >= 2 else { notice = L10n.t("ai.chat.compare.needTwo"); return }
        guard unique.count <= 6 else { notice = L10n.t("ai.chat.compare.max"); return }
        guard let first = prepare(kind: .send, text: text, quotes: draft.quotes, attachmentIDs: draft.attachmentIDs, model: unique[0]), let user = first.newUser else { return }
        let commit: () -> Void = { [weak self] in self?.commitCompare(user: user, base: first.conversation, models: unique) }
        if global.confirmSend {
            confirmation = AISendConfirmation(kind: .compare, text: text, model: unique[0].model, endpointName: first.backend.name, requestBytes: first.plan.body.count,
                                              estimatedTokens: first.plan.estimatedPromptTokens, quotes: user.quotes.count, models: unique.map(\.model),
                                              sections: first.plan.sections.map(\.title), conflicts: first.plan.conflicts.map(\.note), historyMessages: first.plan.meta.historyMessages ?? 0)
            pendingAction = commit
        } else { commit() }
    }

    private func commitCompare(user: AIChatMessage, base: AIConversation, models: [AIModelRef]) {
        var c = base
        append(user)
        if c.title.isEmpty { c.title = String(user.content.replacingOccurrences(of: "\n", with: " ").prefix(48)) }
        c.activeLeafID = user.id
        update(c, touch: true)
        draft = AIDraft(); persistDraftNow(for: c.id, value: AIDraft())
        let group = UUID().uuidString
        for r in models {
            guard let p = prepare(kind: .compare, messageID: user.id, model: r, compareGroup: group) else { continue }
            run(p)
        }
    }

    /// Ответы одной группы сравнения, к которой относится сообщение (включая его самого).
    public func compareGroup(of m: AIChatMessage) -> [AIChatMessage] {
        guard m.role == .assistant, let g = m.meta?.compareGroup else { return [] }
        return tree.siblings(of: m).filter { $0.meta?.compareGroup == g }
    }

    /// Выбрать ответ, с которым продолжается диалог: он становится активной веткой, остальные остаются вариантами.
    public func chooseCompareAnswer(_ id: String) { selectVariant(id) }
}
