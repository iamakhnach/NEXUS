import Foundation

extension AIChatStore {
    public var searchProviders: [AISearchProviderConfig] { global.search.providers }

    public func searchProvider() -> AISearchProviderConfig? {
        let list = global.search.providers
        return list.first { $0.id == global.search.providerID } ?? list.first
    }

    /// Режим поиска для диалога: общий запрет выключает поиск везде; иначе действует режим по слоям (общие → профиль → чат).
    public func effectiveSearchMode(for c: AIConversation) -> AISearchMode {
        global.searchAllowed ? resolvedSettings(for: c).searchMode.value : .off
    }

    /// Решает, нужен ли поиск, и запускает его так, как требует режим. Без поиска запрос уходит обычным путём.
    func routeSearch(text: String, prepared p: AIPreparedTurn, quotes: Int, rebuild: @escaping (AISearchOutcome?) -> AIPreparedTurn?) {
        let forced = forceSearch
        forceSearch = false
        let mode: AISearchMode = forced ? .auto : effectiveSearchMode(for: p.conversation)
        guard forced || AISearchService.shouldSearch(mode: mode, text: text) else { gate(p, text: text, quotes: quotes); return }
        guard !isSearching else { notice = L10n.t("ai.chat.error.busy"); return }
        let queries = AISearchService.queries(from: text, count: global.search.queryCount)
        if forced && searchProvider() == nil { notice = L10n.t("ai.search.error.noProvider"); return }
        guard !queries.isEmpty else { gate(p, text: text, quotes: quotes); return }
        let run: () -> Void = { [weak self] in self?.performSearch(text: text, quotes: quotes, fallback: p, rebuild: rebuild) }
        if mode == .manual {
            searchConfirmation = AISearchConfirmation(queries: queries, providerName: searchProvider()?.name, maxSources: global.search.maxSources)
            pendingSearchAction = { [weak self] doSearch in
                if doSearch { run() } else { self?.gate(p, text: text, quotes: quotes) }
            }
        } else { run() }
    }

    /// Режим поиска для этого чата. Выбор любого режима, кроме «Выключен», разрешает поиск в общих настройках (иначе выбор ничего бы не менял).
    public func setSearchMode(_ m: AISearchMode?) {
        guard var c = selected else { return }
        c.overrides.searchMode = m
        update(c)
        if let m, m != .off, !global.searchAllowed { settings.settings.chat.searchAllowed = true }
    }

    /// «Искать» / «Отправить без поиска» в диалоге подтверждения поиска.
    public func resolveSearchConfirmation(search: Bool) { let a = pendingSearchAction; pendingSearchAction = nil; searchConfirmation = nil; a?(search) }
    /// Отмена: ничего не отправляется, текст остаётся в поле ввода.
    public func cancelSearchConfirmation() { pendingSearchAction = nil; searchConfirmation = nil }

    private func performSearch(text: String, quotes: Int, fallback: AIPreparedTurn, rebuild: @escaping (AISearchOutcome?) -> AIPreparedTurn?) {
        let provider = searchProvider()
        let key = provider.flatMap { searchKey($0.id) }
        let http = searchHTTP
        let settings = global.search
        isSearching = true
        searchTask = Task { [weak self] in
            let outcome = await AISearchService.run(text: text, settings: settings, provider: provider, key: key, http: http)
            guard let self else { return }
            self.isSearching = false
            self.searchTask = nil
            if Task.isCancelled { return }
            if outcome.failed, let n = outcome.note {
                self.logError(kind: .search, endpoint: provider?.name, model: fallback.ref.model, message: n)
            }
            if outcome.failed && !settings.continueOnError {
                self.notice = L10n.t("ai.search.stopped", outcome.note ?? "")
                return
            }
            if outcome.failed { self.notice = L10n.t("ai.search.continued", outcome.note ?? "") }
            // Результаты (или их отсутствие) попадают в запрос и в сведения о нём; о неудаче поиска ответ сообщает пометкой.
            guard let p2 = rebuild(outcome) else { return }
            self.gate(p2, text: text, quotes: quotes)
        }
    }

    // MARK: Проверка провайдера

    /// Пробный запрос: число найденных результатов и задержка либо понятная ошибка. Ключ в сообщение не попадает.
    public func testSearchProvider(_ cfg: AISearchProviderConfig) async -> Result<(count: Int, seconds: Double), AISearchError> {
        let started = Date()
        let q = AISearchQuery(text: "test", maxResults: 1, depth: 1, timeRange: .any, language: "", region: "", includeDomains: [], excludeDomains: [])
        do {
            let hits = try await AISearchProviders.search(cfg, key: searchKey(cfg.id), query: q, http: searchHTTP)
            return .success((hits.count, Date().timeIntervalSince(started)))
        } catch let e as AISearchError { return .failure(e) } catch { return .failure(.network(error.localizedDescription)) }
    }

    // MARK: Провайдеры

    public func saveSearchProvider(_ p: AISearchProviderConfig) {
        var list = settings.settings.chat.search.providers
        if let i = list.firstIndex(where: { $0.id == p.id }) { list[i] = p } else { list.append(p) }
        settings.settings.chat.search.providers = list
        if settings.settings.chat.search.providerID == nil { settings.settings.chat.search.providerID = p.id }
    }

    public func deleteSearchProvider(_ id: String) {
        settings.settings.chat.search.providers.removeAll { $0.id == id }
        if settings.settings.chat.search.providerID == id { settings.settings.chat.search.providerID = settings.settings.chat.search.providers.first?.id }
    }
}
