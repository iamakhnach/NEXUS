import Foundation

extension AIChatStore {
    // MARK: Возможности модели

    public func modelKey(_ ref: AIModelRef) -> String { AIChatSettingsResolver.modelKey(endpointID: ref.endpointID, model: ref.model) }
    private func propsKey(_ ref: AIModelRef) -> String { "\(ref.serverID?.uuidString ?? "-")|\(ref.endpointID)" }

    public func ref(of c: AIConversation) -> AIModelRef? { c.endpointID.map { AIModelRef(serverID: c.serverID, endpointID: $0, model: c.model) } }

    /// Возможности модели из кэша /props и ручных объявлений. Сеть здесь не используется — см. `refreshCapabilities`.
    public func capabilities(for ref: AIModelRef, backend: AIChatBackend?) -> AIModelCapabilities {
        let base = backend?.capabilities ?? AIStudioHub.capabilities(for: backend?.kind ?? .openAICompatible)
        let props = propsCache[propsKey(ref)]?.1
        return AIModelCapabilityDetector.detect(kind: backend?.kind ?? .openAICompatible, model: ref.model, base: base, props: props, override: settings.settings.modelDefaults[modelKey(ref)]?.capabilities)
    }

    public var selectedCapabilities: AIModelCapabilities? {
        guard let c = selected, let r = ref(of: c) else { return nil }
        return capabilities(for: r, backend: resolver(r.serverID, r.endpointID))
    }

    /// Запрашивает /props у endpoint выбранного диалога (не чаще раза в 5 минут). Если endpoint его не отдаёт, возможности остаются
    /// определёнными по имени модели и ручным настройкам — с пометкой «предположение».
    public func refreshCapabilities(force: Bool = false) async {
        guard let c = selected, let r = ref(of: c), let b = resolver(r.serverID, r.endpointID) else { return }
        let key = propsKey(r)
        if !force, let e = propsCache[key], Date().timeIntervalSince(e.0) < 300 { return }
        guard !propsInFlight.contains(key) else { return }
        propsInFlight.insert(key)
        let data = await b.transport.fetchProps()
        propsInFlight.remove(key)
        propsCache[key] = (Date(), AIModelCapabilityDetector.parseProps(data))
        capabilityRevision += 1
    }

    // MARK: Применённые настройки

    /// Значения, которые действуют для диалога, и слой, из которого взято каждое.
    public func resolvedSettings(for c: AIConversation) -> AIResolvedChatSettings {
        let key = ref(of: c).map { modelKey($0) }
        return AIChatSettingsResolver.resolve(global: global, model: key.flatMap { settings.settings.modelDefaults[$0] }, profile: profiles.first { $0.id == c.profileID }, chat: c,
                                              paramProfiles: Dictionary(paramProfiles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }))
    }

    public func setModelDefaults(_ d: AIModelDefaults?, for r: AIModelRef) {
        if let d, !d.isEmpty { settings.settings.modelDefaults[modelKey(r)] = d } else { settings.settings.modelDefaults[modelKey(r)] = nil }
        capabilityRevision += 1
    }

    // MARK: Подготовка хода

    func baseInput(_ c: AIConversation, path: [AIChatMessage], caps: AIModelCapabilities, backend: AIChatBackend, ref: AIModelRef, continuation: Bool) -> AIPlanInput {
        var conv = c
        conv.model = ref.model; conv.endpointID = ref.endpointID; conv.serverID = ref.serverID
        return AIPlanInput(conversation: conv, path: path, documents: documents, globalDocumentIDs: global.documentIDs, profile: profiles.first { $0.id == c.profileID }, global: global,
                           modelDefaults: settings.settings.modelDefaults[modelKey(ref)], paramProfiles: Dictionary(paramProfiles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
                           capabilities: caps, endpointName: backend.name, endpointKind: backend.kind?.title, attachments: attachmentsAll(c.id), summaries: summaries.filter { $0.conversationID == c.id },
                           continuation: continuation)
    }

    private func attachmentsAll(_ convID: String) -> [AIAttachment] { attachments.filter { $0.conversationID == convID } }

    func validate(_ c: AIConversation, _ ref: AIModelRef?) -> AIModelRef? {
        guard let r = ref, !r.endpointID.isEmpty else { notice = L10n.t("ai.chat.error.noEndpoint"); return nil }
        guard !r.model.trimmingCharacters(in: .whitespaces).isEmpty else { notice = L10n.t("ai.chat.error.noModel"); return nil }
        return r
    }

    func prepare(kind: AISendKind, text: String = "", quotes: [AIQuote] = [], attachmentIDs: [String] = [], messageID: String? = nil, model: AIModelRef? = nil, compareGroup: String? = nil, search: AISearchOutcome? = nil) -> AIPreparedTurn? {
        guard let c = selected else { return nil }
        if kind != .compare, isGenerating(c.id) { notice = L10n.t("ai.chat.error.busy"); return nil }
        guard let ref = validate(c, model ?? self.ref(of: c)) else { return nil }
        guard let backend = resolver(ref.serverID, ref.endpointID) else { notice = L10n.t("ai.chat.error.noBackend"); return nil }
        let caps = capabilities(for: ref, backend: backend)
        let t = tree
        var newUser: AIChatMessage?, replyParent: String?, continuing: AIChatMessage?
        var path: [AIChatMessage] = []
        var continuation = false
        switch kind {
        case .send:
            let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty || !quotes.isEmpty else { return nil }
            let u = AIChatMessage(conversationID: c.id, role: .user, content: body, parentID: c.activeLeafID, quotes: quotes, attachmentIDs: attachmentIDs, sentAt: Date())
            newUser = u; replyParent = u.id; path = t.path(to: c.activeLeafID) + [u]
        case .edit:
            guard let id = messageID, let m = message(id), m.role == .user else { return nil }
            let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty || !m.quotes.isEmpty else { return nil }
            // Правка создаёт соседний вариант: прежняя версия сообщения и её ответы остаются.
            let u = AIChatMessage(conversationID: c.id, role: .user, content: body, parentID: m.parentID, quotes: m.quotes, attachmentIDs: m.attachmentIDs, sentAt: Date())
            newUser = u; replyParent = u.id; path = t.path(to: m.parentID) + [u]
        case .regenerate, .compare:
            guard let id = messageID, let m = message(id) else { return nil }
            let userID = m.role == .user ? m.id : m.parentID
            guard let uid = userID, t.message(uid)?.role == .user else { notice = L10n.t("ai.chat.error.nothingToRegenerate"); return nil }
            replyParent = uid; path = t.path(to: uid)
        case .continuation:
            guard let id = messageID, let m = message(id), m.role == .assistant, !m.content.isEmpty else { return nil }
            continuing = m; replyParent = m.parentID; path = t.path(to: m.id); continuation = true
        }
        var input = baseInput(c, path: path, caps: caps, backend: backend, ref: ref, continuation: continuation)
        input.global = global
        // Повтор и продолжение опираются на те же результаты поиска, что и исходный ответ: ответ не должен «поменять» источники.
        var found = search
        if found == nil, kind == .regenerate || kind == .continuation || kind == .compare, let id = messageID, let old = message(id), let meta = old.meta, !meta.sources.isEmpty {
            found = AISearchOutcome(queries: meta.searchQueries, sources: meta.sources, note: meta.searchNote, providerName: nil, seconds: 0, failed: false)
        }
        if let f = found { input.searchBlock = AISearchService.block(f); input.searchSources = f.sources; input.searchQueries = f.queries; input.searchNote = f.note }
        let plan: AIPlannedRequest
        do { plan = try AIRequestPlanner.plan(input) } catch { notice = error.localizedDescription; return nil }
        return AIPreparedTurn(conversation: c, kind: kind, newUser: newUser, replyParentID: replyParent, continuing: continuing, ref: ref, backend: backend, caps: caps, plan: plan, compareGroup: compareGroup)
    }

    // MARK: Публичные операции

    /// Отправляет сообщение из поля ввода (с цитатами и вложениями черновика).
    public func sendDraft() { send(draft.text, quotes: draft.quotes, attachmentIDs: draft.attachmentIDs) }

    public func send(_ text: String, quotes: [AIQuote] = [], attachmentIDs: [String] = []) {
        guard let p = prepare(kind: .send, text: text, quotes: quotes, attachmentIDs: attachmentIDs) else { return }
        routeSearch(text: text, prepared: p, quotes: quotes.count) { [weak self] o in self?.prepare(kind: .send, text: text, quotes: quotes, attachmentIDs: attachmentIDs, search: o) }
    }

    /// Повторяет ответ. Прежний ответ остаётся вариантом, новый становится соседним. `model` — повтор другой моделью.
    public func regenerate(_ messageID: String? = nil, model: AIModelRef? = nil) {
        let id = messageID ?? visible.last(where: { $0.role == .assistant })?.id
        guard let id, let p = prepare(kind: .regenerate, messageID: id, model: model) else { return }
        gate(p, text: "", quotes: 0)
    }

    /// Правка своего сообщения: отправляется как новый вариант, прежний сохраняется.
    public func editAndResend(_ messageID: String, newText: String) {
        guard let p = prepare(kind: .edit, text: newText, messageID: messageID) else { return }
        routeSearch(text: newText, prepared: p, quotes: p.newUser?.quotes.count ?? 0) { [weak self] o in self?.prepare(kind: .edit, text: newText, messageID: messageID, search: o) }
    }

    /// Просит модель продолжить оборванный или обрезанный ответ. Прежняя часть сохраняется, новая склеивается без потерь и дублей.
    public func continueGeneration(_ messageID: String) {
        guard let p = prepare(kind: .continuation, messageID: messageID) else { return }
        gate(p, text: "", quotes: 0)
    }

    private func needsConfirmation(_ k: AISendKind) -> Bool {
        switch k {
        case .send, .edit: return global.confirmSend
        case .regenerate, .continuation, .compare: return global.confirmRegeneration
        }
    }

    func gate(_ p: AIPreparedTurn, text: String, quotes: Int, models: [String] = []) {
        if needsConfirmation(p.kind) {
            confirmation = AISendConfirmation(kind: p.kind, text: text, model: p.ref.model, endpointName: p.backend.name, requestBytes: p.plan.body.count,
                                              estimatedTokens: p.plan.estimatedPromptTokens, quotes: quotes, models: models,
                                              sections: p.plan.sections.map(\.title), conflicts: p.plan.conflicts.map(\.note), historyMessages: p.plan.meta.historyMessages ?? 0)
            pendingAction = { [weak self] in self?.run(p) }
        } else { run(p) }
    }

    /// «Отправить» в диалоге подтверждения.
    public func confirmPending() { let a = pendingAction; pendingAction = nil; confirmation = nil; a?() }
    /// «Вернуться к редактированию»: ничего не отправлено, черновик остался в поле ввода.
    public func cancelPending() { pendingAction = nil; confirmation = nil }

    // MARK: Выполнение

    func run(_ p: AIPreparedTurn) {
        var c = p.conversation
        if let u = p.newUser {
            append(u)
            if c.title.isEmpty { c.title = String(u.content.replacingOccurrences(of: "\n", with: " ").prefix(48)) }
            if p.kind == .send { draft = AIDraft(); persistDraftNow(for: c.id, value: AIDraft()) }
        }
        var reply: AIChatMessage
        var prefix = "", reasoningPrefix = ""
        let started = Date()
        if let m = p.continuing {
            reply = m; prefix = m.content; reasoningPrefix = m.reasoning
            reply.status = .streaming; reply.error = nil
            updateMessage(reply)
        } else {
            reply = AIChatMessage(conversationID: c.id, role: .assistant, status: .streaming, model: p.ref.model, parentID: p.replyParentID, meta: p.plan.meta, sentAt: started, genStartedAt: started)
            var meta = reply.meta ?? AIRequestMeta(); meta.compareGroup = p.compareGroup; reply.meta = meta
            append(reply)
        }
        c.activeLeafID = reply.id
        c.updatedAt = Date()
        update(c)
        generatingMessages[reply.id] = c.id
        let replyID = reply.id, convID = c.id, wasContinuation = p.continuing != nil
        let previousStats = p.continuing?.stats
        let endpointName = p.backend.name, model = p.ref.model
        tasks[replyID] = Task { [weak self] in
            var lastSave = Date(), lastPublish = Date.distantPast
            // Обновление интерфейса — не чаще 20 раз в секунду: быстрый поток токенов не перерисовывает весь чат на каждый фрагмент.
            // Текст в `reply` при этом всегда актуален и целиком записывается при завершении.
            let outcome = await AIChatGenerator.run(transport: p.backend.transport, body: p.plan.body) { content, reasoning in
                guard let self else { return }
                let now = Date()
                reply.content = prefix + content; reply.reasoning = reasoningPrefix + reasoning; reply.lastTokenAt = now
                guard now.timeIntervalSince(lastPublish) >= AIChatStore.publishInterval else { return }
                lastPublish = now
                self.updateMessage(reply, saveNow: now.timeIntervalSince(lastSave) > 1)
                if now.timeIntervalSince(lastSave) > 1 { lastSave = now }
            }
            guard let self else { return }
            if wasContinuation {
                let merged = AIContinuation.merge(previous: prefix, continuation: outcome.content)
                reply.content = merged.text
                var meta = reply.meta ?? AIRequestMeta(); meta.continuationOffsets.append(merged.offset); reply.meta = meta
                reply.reasoning = reasoningPrefix + outcome.reasoning
            } else {
                reply.content = outcome.content; reply.reasoning = outcome.reasoning
            }
            var stats = outcome.stats
            if let ps = previousStats {
                if let a = ps.completionTokens, let b = stats.completionTokens { stats.completionTokens = a + b }
                if let a = ps.seconds, let b = stats.seconds { stats.seconds = a + b }
                stats.firstTokenSeconds = ps.firstTokenSeconds ?? stats.firstTokenSeconds
            }
            reply.status = outcome.status; reply.error = outcome.error; reply.stats = stats; reply.genFinishedAt = Date()
            self.updateMessage(reply)
            if let err = outcome.error, outcome.status != .cancelled { self.logError(kind: outcome.errorKind ?? .generation, endpoint: endpointName, model: model, message: err) }
            if let conv = self.conversations.first(where: { $0.id == convID }) {
                if reply.status == .complete { self.onAnswer?(conv, reply) }
                self.onFinished?(conv, reply)
                var n = conv; n.updatedAt = Date(); self.update(n)
            }
            self.generatingMessages[replyID] = nil
            self.tasks[replyID] = nil
        }
    }

    public func logError(kind: AIChatErrorEntry.Kind, endpoint: String?, model: String?, message: String) {
        let e = AIChatErrorEntry(kind: kind, endpointName: endpoint, model: model, message: message)
        try? db?.appendError(e)
        errorLog.insert(e, at: 0)
        if errorLog.count > 500 { errorLog.removeLast(errorLog.count - 500) }
    }

    // MARK: Варианты и ветки

    /// Переключает вариант сообщения (повтор ответа, правка, ветка): активной становится самая свежая ветка внутри выбранного варианта.
    public func selectVariant(_ id: String) {
        let t = tree
        setActiveLeaf(t.deepestLeaf(from: id))
        scrollTarget = id
    }

    /// Соседний вариант: `step` = -1 или +1.
    public func stepVariant(of m: AIChatMessage, by step: Int) {
        let sib = tree.siblings(of: m)
        guard let i = sib.firstIndex(where: { $0.id == m.id }) else { return }
        let n = i + step
        guard sib.indices.contains(n) else { return }
        selectVariant(sib[n].id)
    }

    /// Альтернативная ветка от сообщения: активная ветка обрезается до него, следующее сообщение станет новым потомком, а прежнее продолжение останется.
    public func branch(from id: String) {
        guard message(id) != nil, !isGenerating(selected?.id ?? "") else { return }
        setActiveLeaf(id)
        scrollTarget = id
    }

    /// Концы всех веток диалога (для переключения между ними).
    public func branchLeaves() -> [AIChatMessage] {
        let t = tree
        return t.all.filter { t.children(of: $0.id).isEmpty }
    }

    /// Переход к сообщению (цитата, поиск, избранное): если оно не на активной ветке, ветка переключается.
    public func reveal(_ id: String) {
        guard let m = message(id) ?? (try? db?.message(id: id)) ?? nil else { return }
        if selectedID != m.conversationID { selectedID = m.conversationID }
        if !visible.contains(where: { $0.id == id }) { setActiveLeaf(tree.deepestLeaf(from: id)) }
        scrollTarget = id
    }

    // MARK: Цитаты

    public func addQuote(_ text: String, from messageID: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        draft.quotes.append(AIQuote(messageID: messageID, text: t))
    }

    /// Быстрое действие над выделенным фрагментом: фрагмент становится цитатой, в поле ввода подставляется просьба. Ничего не отправляется само —
    /// пользователь видит запрос и отправляет его (или правит) сам.
    public func quickAction(_ a: AIQuickAction, selection: String, from messageID: String) {
        addQuote(selection, from: messageID)
        let line = a.instruction
        draft.text = draft.text.isEmpty ? line : draft.text + "\n" + line
    }

    public func removeQuote(_ id: String) { draft.quotes.removeAll { $0.id == id } }
    public func setQuoteComment(_ id: String, _ comment: String) { if let i = draft.quotes.firstIndex(where: { $0.id == id }) { draft.quotes[i].comment = comment } }

    // MARK: Контекст

    /// «Новый контекст» в том же чате: сообщения до этого места остаются видимыми, но в запросы больше не попадают.
    public func startNewContext() { guard var c = selected, let last = visible.last else { return }; c.contextResetAfterID = last.id; update(c) }
    public func restoreContext() { guard var c = selected else { return }; c.contextResetAfterID = nil; update(c) }

    /// Предпросмотр запроса, который уйдёт при отправке сейчас: тот же планировщик, что и при отправке.
    public func previewPlan(text: String? = nil) -> AIPlannedRequest? {
        guard let c = selected, let r = ref(of: c), let b = resolver(r.serverID, r.endpointID) else { return nil }
        let caps = capabilities(for: r, backend: b)
        let body = (text ?? draft.text).trimmingCharacters(in: .whitespacesAndNewlines)
        var path = visible
        if !body.isEmpty || !draft.quotes.isEmpty {
            path.append(AIChatMessage(conversationID: c.id, role: .user, content: body, parentID: c.activeLeafID, quotes: draft.quotes, attachmentIDs: draft.attachmentIDs))
        }
        return try? AIRequestPlanner.plan(baseInput(c, path: path, caps: caps, backend: b, ref: r, continuation: false))
    }
}

public enum AIQuickAction: String, CaseIterable, Sendable, Identifiable {
    case explain, translate, shorten, fix, rewrite
    public var id: String { rawValue }
    public var title: String { L10n.t("ai.chat.quick.\(rawValue).title") }
    public var instruction: String { L10n.t("ai.chat.quick.\(rawValue)") }
}
