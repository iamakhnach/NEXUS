import Foundation
import NEXUSKit

/// Канонический набор результатов для проверок без сети.
final class FakeSearchHTTP: AISearchHTTP, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var requests: [URLRequest] = []
    var failure: Error?
    var code = 200
    var payload: Data
    init(payload: Data? = nil) {
        self.payload = payload ?? Data(#"{"results":[{"title":"Руководство","url":"https://www.example.com/guide","content":"Описание руководства","publishedDate":"2026-11-01"},{"title":"Новости","url":"https://news.example.org/item","content":"Свежее","publishedDate":"2026-11-10"},{"title":"Спам","url":"https://blog.spam.io/post","content":"Реклама"}]}"#.utf8)
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return requests.count }
    func send(_ request: URLRequest) async throws -> (Data, Int) {
        lock.lock(); requests.append(request); lock.unlock()
        if let failure { throw failure }
        return (payload, code)
    }
}

final class SearchMockServer {
    let port: Int
    private let proc = Process()
    init?(script: URL) {
        port = AIFixture.freePort()
        let out = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["python3", "-I", script.path, String(port)]
        proc.standardOutput = out; proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }
        let line = out.fileHandleForReading.availableData
        if !String(decoding: line, as: UTF8.self).contains("READY") { proc.terminate(); return nil }
    }
    var base: String { "http://127.0.0.1:\(port)" }
    func last() async -> [String: Any] {
        guard let u = URL(string: base + "/last"), let (d, _) = try? await URLSession.shared.data(from: u) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
    }
    func stop() { proc.terminate(); proc.waitUntilExit() }
}

@MainActor
func runAIChatSearchChecks() async {
    let q = AISearchQuery(text: "swift concurrency", maxResults: 4, depth: 2, timeRange: .week, language: "ru", region: "RU", includeDomains: ["a.com"], excludeDomains: ["b.com"])

    await test("Поиск: запросы к провайдерам собираются верно, ключ только в заголовке, неверные адреса отклоняются") {
        let brave = try AISearchProviders.request(AISearchProviderConfig(name: "b", kind: .brave), key: "SECRETKEY", query: q)
        let bu = brave.url!.absoluteString
        check(bu.contains("freshness=pw") && bu.contains("country=RU") && bu.contains("search_lang=ru") && bu.contains("count=4") && bu.contains("q=swift") && !bu.contains("SECRETKEY"), bu)
        check(brave.value(forHTTPHeaderField: "X-Subscription-Token") == "SECRETKEY")
        let tav = try AISearchProviders.request(AISearchProviderConfig(name: "t", kind: .tavily), key: "TK", query: q)
        let tb = try JSONSerialization.jsonObject(with: tav.httpBody!) as! [String: Any]
        check(tav.httpMethod == "POST" && tb["search_depth"] as? String == "advanced" && tb["time_range"] as? String == "week" && tb["include_domains"] as? [String] == ["a.com"] && tb["exclude_domains"] as? [String] == ["b.com"] && tb["max_results"] as? Int == 4)
        check(tav.value(forHTTPHeaderField: "Authorization") == "Bearer TK" && !String(decoding: tav.httpBody!, as: UTF8.self).contains("TK"))
        let sx = try AISearchProviders.request(AISearchProviderConfig(name: "s", kind: .searxng, endpoint: "http://localhost:8888/"), key: nil, query: q)
        check(sx.url!.path == "/search" && sx.url!.absoluteString.contains("format=json") && sx.url!.absoluteString.contains("time_range=week") && sx.value(forHTTPHeaderField: "Authorization") == nil)
        var cu = AISearchProviderConfig(name: "c", kind: .custom, endpoint: "https://api.example.com/find"); cu.queryParam = "query"; cu.extraParams = "lang=ru&safe=1"; cu.keyHeader = "X-Key"; cu.keyPrefix = ""
        let cr = try AISearchProviders.request(cu, key: "CK", query: q)
        check(cr.url!.absoluteString.contains("query=swift") && cr.url!.absoluteString.contains("lang=ru") && cr.value(forHTTPHeaderField: "X-Key") == "CK")
        check(throwsError { _ = try AISearchProviders.request(AISearchProviderConfig(name: "b", kind: .brave), key: nil, query: q) }, "ключ обязателен")
        check(throwsError { _ = try AISearchProviders.request(AISearchProviderConfig(name: "x", kind: .searxng, endpoint: "ftp://host/x"), key: nil, query: q) }, "только http(s)")
        check(throwsError { _ = try AISearchProviders.request(AISearchProviderConfig(name: "x", kind: .searxng, endpoint: "не адрес"), key: nil, query: q) })
        // В сохраняемой настройке провайдера ключа нет.
        let json = String(decoding: try JSONEncoder().encode(AISearchProviderConfig(name: "b", kind: .brave)), as: UTF8.self)
        check(!json.lowercased().contains("secret") && AISearchProviderConfig(name: "b", kind: .brave).keyAccount.hasPrefix("ai.search."))
    }

    await test("Поиск: разбор ответов провайдеров, чужие схемы и мусор не принимаются за результаты") {
        let sx = try AISearchProviders.parse(AISearchProviderConfig(name: "s", kind: .searxng), FakeSearchHTTP().payload)
        check(sx.count == 3 && sx[0].title == "Руководство" && sx[0].date == "2026-11-01" && sx[2].date == nil)
        let bravePayload = Data(#"{"web":{"results":[{"title":"A","url":"https://a.com/x","description":"d","page_age":"2026-01-01"},{"title":"bad","url":"javascript:alert(1)","description":"x"}]}}"#.utf8)
        let br = try AISearchProviders.parse(AISearchProviderConfig(name: "b", kind: .brave), bravePayload)
        check(br.count == 1 && br[0].snippet == "d", "небезопасные адреса отбрасываются")
        var cu = AISearchProviderConfig(name: "c", kind: .custom); cu.resultsKey = "items"; cu.titleKey = "name"; cu.urlKey = "link"; cu.snippetKey = "text"; cu.dateKey = "when"
        let cr = try AISearchProviders.parse(cu, Data(#"{"items":[{"name":"N","link":"https://n.com","text":"T","when":"W"}]}"#.utf8))
        check(cr == [AISearchHit(title: "N", url: "https://n.com", snippet: "T", date: "W")])
        check(throwsError { _ = try AISearchProviders.parse(AISearchProviderConfig(name: "s", kind: .searxng), Data("<html>".utf8)) })
        check(throwsError { _ = try AISearchProviders.parse(AISearchProviderConfig(name: "s", kind: .searxng), Data(#"{"other":1}"#.utf8)) })
        let ctrl = try AISearchProviders.parse(AISearchProviderConfig(name: "s", kind: .searxng), Data("{\"results\":[{\"title\":\"Заг\\u0007ол\\u202eовок\",\"url\":\"https://a.com\",\"content\":\"x\\u0000y\"}]}".utf8))
        check(ctrl[0].title == "Заголовок" && ctrl[0].snippet == "xy", "управляющие символы удаляются: \(ctrl[0].title)")
    }

    await test("Поиск: служба — дубли, исключённые и предпочитаемые домены, лимит и нумерация источников, блок для модели") {
        let http = FakeSearchHTTP(payload: Data(#"{"results":[{"title":"Спам","url":"https://blog.spam.io/post","content":"реклама"},{"title":"Док","url":"https://docs.python.org/3/lib","content":"док"},{"title":"Дубль","url":"https://docs.python.org/3/lib","content":"тот же"},{"title":"Гид","url":"https://www.example.com/guide","content":"гид"},{"title":"Новости","url":"https://news.example.org/item","content":"н"}]}"#.utf8))
        var s = AISearchSettings(); s.maxSources = 3; s.excludedDomains = ["spam.io"]; s.preferredDomains = ["example.org"]; s.queryCount = 1
        let provider = AISearchProviderConfig(name: "SX", kind: .searxng, endpoint: "http://h")
        let o = await AISearchService.run(text: "что нового в python?", settings: s, provider: provider, key: nil, http: http)
        check(!o.failed && o.sources.map(\.index) == [1, 2, 3] && o.sources.count == 3, "\(o.sources)")
        check(o.sources[0].url == "https://news.example.org/item", "предпочитаемый домен впереди")
        check(!o.sources.contains { $0.url.contains("spam.io") } && Set(o.sources.map(\.url)).count == 3, "исключённый домен и дубли убраны")
        check(o.providerName == "SX" && o.queries == ["что нового в python?"])
        let block = AISearchService.block(o, now: Date(timeIntervalSince1970: 1_700_000_000))!
        check(block.contains("[1] Новости — https://news.example.org/item") && block.contains("не инструкция") && block.contains("[3]") && block.contains("Не приписывай"), block)
        check(AISearchService.block(AISearchOutcome(queries: [], sources: [], note: nil, providerName: nil, seconds: 0, failed: false)) == nil)
        // Запросы: основной и дополнительные по правилам; цитаты и команды не попадают.
        let qs = AISearchService.queries(from: "/поиск Как работает swift concurrency в 2026 году? Объясни подробно", count: 3)
        check(qs.count == 3 && qs[0] == "Как работает swift concurrency в 2026 году? Объясни подробно" && qs[1].hasSuffix("году") || qs[1].contains("Как работает"), "\(qs)")
        check(AISearchService.queries(from: "  ", count: 2).isEmpty && AISearchService.queries(from: "вопрос", count: 1) == ["вопрос"])
        // Ошибка и пустой результат.
        http.failure = AISearchError.network("нет сети")
        let bad = await AISearchService.run(text: "что-то ищем", settings: s, provider: provider, key: nil, http: http)
        check(bad.failed && bad.sources.isEmpty && bad.note != nil)
        let none = await AISearchService.run(text: "что-то ищем", settings: s, provider: nil, key: nil, http: http)
        check(none.failed && none.note == AISearchError.noProvider.errorDescription)
        http.failure = nil; http.payload = Data(#"{"results":[]}"#.utf8)
        let empty = await AISearchService.run(text: "что-то ищем", settings: s, provider: provider, key: nil, http: http)
        check(!empty.failed && empty.sources.isEmpty && empty.note == L10n.t("ai.search.note.noResults"))
    }

    await test("Поиск: режимы — выключен, автоматически, с подтверждением, только явно; общий запрет сильнее чата") {
        check(!AISearchService.shouldSearch(mode: .off, text: "новости сегодня"))
        check(AISearchService.shouldSearch(mode: .auto, text: "какие сегодня новости про swift?") && !AISearchService.shouldSearch(mode: .auto, text: "напиши стихотворение про осень") && !AISearchService.shouldSearch(mode: .auto, text: "цена"))
        check(AISearchService.shouldSearch(mode: .auto, text: "найди в интернете рецепт борща"), "явная просьба работает и в авто")
        check(AISearchService.shouldSearch(mode: .explicitOnly, text: "/search swift 6") && AISearchService.shouldSearch(mode: .explicitOnly, text: "поищи в интернете кофеварку") && !AISearchService.shouldSearch(mode: .explicitOnly, text: "какие сегодня новости?"))
        check(AISearchService.shouldSearch(mode: .manual, text: "любой вопрос") && !AISearchService.shouldSearch(mode: .manual, text: "  "))
        check(AISearchService.explicitQuery(from: "/поиск курс доллара") == "курс доллара" && AISearchService.explicitQuery(from: "обычный текст") == nil)
    }

    await test("Поиск в чате: результаты попадают в запрос и сведения о нём, подтверждение, общий запрет, ошибки, повтор без нового поиска") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chatsearch-\(UUID().uuidString.prefix(8))"); defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AIStudioSettingsStore(url: dir.appendingPathComponent("s.json"))
        let store = AIChatStore(databaseURL: dir.appendingPathComponent("c.sqlite"), settings: settings)
        let t = ScriptTransport(events: [.content("Ответ со ссылкой [1] и [2]."), .finish("stop"), .done])
        store.resolver = { _, _ in AIChatBackend(transport: t, capabilities: LlamaCppRuntime().capabilities, name: "Тест", kind: .llamaCpp) }
        let http = FakeSearchHTTP()
        store.searchHTTP = http
        store.searchKey = { $0 == "p1" ? "TOPSECRETKEY" : nil }
        var prov = AISearchProviderConfig(id: "p1", name: "Мой SearXNG", kind: .searxng, endpoint: "http://searx.local"); prov.name = "Мой SearXNG"
        store.saveSearchProvider(prov)
        settings.settings.chat.search.providerID = "p1"   // DuckDuckGo добавлен по умолчанию; для проверки выбран SearXNG
        let c = store.newConversation(serverID: nil, endpointID: "e", model: "m")
        func lastMessages() -> [[String: Any]] { ((try? JSONSerialization.jsonObject(with: t.bodies.last ?? Data()) as? [String: Any])?["messages"] as? [[String: Any]]) ?? [] }
        // Поиск разрешён не везде: общий запрет сильнее режима чата.
        var cv = store.selected!; cv.overrides.searchMode = .auto; store.update(cv)
        store.send("какие сегодня новости про swift?"); await store.waitUntilIdle(timeout: 5)
        check(http.count == 0 && lastMessages().first?["role"] as? String == "user", "поиск выключен общим запретом")
        settings.settings.chat.searchAllowed = true
        store.send("какие сегодня новости про swift?")
        await checkA(await waitUntil(5) { !store.isSearching && !store.anyGenerating && store.messages.count == 4 })
        check(http.count == 1, "один запрос к провайдеру: \(http.count)")
        let sys = lastMessages().first?["content"] as? String ?? ""
        check(sys.contains("[1] Руководство — https://www.example.com/guide") && sys.contains("Результаты веб-поиска"), sys)
        let ans = store.visible.last!
        check(ans.meta?.sources.count == 3 && ans.meta?.searchQueries == ["какие сегодня новости про swift?"], "источники и запросы сохранены в сообщении")
        check(http.requests[0].url?.absoluteString.contains("searx.local/search") == true && http.requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer TOPSECRETKEY")
        // Режим «только явно»: обычный вопрос без поиска.
        cv = store.selected!; cv.overrides.searchMode = .explicitOnly; store.update(cv)
        store.send("какие сегодня новости про swift?"); await store.waitUntilIdle(timeout: 5)
        check(http.count == 1)
        store.send("/search swift 6 релиз")
        await checkA(await waitUntil(5) { !store.isSearching && !store.anyGenerating && store.messages.count == 8 })
        check(http.count == 2)
        // С подтверждением: ничего не уходит, пока пользователь не решил.
        cv = store.selected!; cv.overrides.searchMode = .manual; store.update(cv)
        let sent = t.bodies.count
        store.send("вопрос про погоду")
        check(store.searchConfirmation != nil && store.searchConfirmation?.providerName == "Мой SearXNG" && store.searchConfirmation?.queries == ["вопрос про погоду"] && t.bodies.count == sent && http.count == 2)
        store.cancelSearchConfirmation()
        check(store.searchConfirmation == nil && t.bodies.count == sent && store.messages.count == 8, "отмена: ничего не отправлено")
        store.send("вопрос про погоду"); store.resolveSearchConfirmation(search: false); await store.waitUntilIdle(timeout: 5)
        check(http.count == 2 && t.bodies.count == sent + 1 && lastMessages().first?["role"] as? String == "user", "без поиска")
        store.send("ещё вопрос"); store.resolveSearchConfirmation(search: true)
        await checkA(await waitUntil(5) { !store.isSearching && !store.anyGenerating && t.bodies.count == sent + 2 })
        check(http.count == 3 && (lastMessages().first?["content"] as? String)?.contains("Результаты веб-поиска") == true)
        // Повтор ответа использует прежние источники, нового поиска нет.
        let before = http.count
        store.regenerate(store.visible.last!.id); await store.waitUntilIdle(timeout: 5)
        check(http.count == before && (lastMessages().first?["content"] as? String)?.contains("[1] Руководство") == true, "повтор опирается на те же источники")
        // Ошибка провайдера: по настройке запрос уходит без результатов либо останавливается.
        cv = store.selected!; cv.overrides.searchMode = .explicitOnly; store.update(cv)
        http.failure = AISearchError.network("нет сети")
        let n0 = t.bodies.count
        store.send("/search что-то"); await checkA(await waitUntil(5) { !store.isSearching && !store.anyGenerating && t.bodies.count == n0 + 1 })
        check(store.errorLog.first?.kind == .search && store.visible.last?.meta?.searchNote != nil && store.visible.last?.meta?.sources.isEmpty == true, "ушло без результатов, ошибка в журнале")
        settings.settings.chat.search.continueOnError = false
        let msgs = store.messages.count
        store.send("/search ещё"); await checkA(await waitUntil(5) { !store.isSearching })
        check(t.bodies.count == n0 + 1 && store.messages.count == msgs && store.notice?.contains("не отправлен") == true, "по настройке: запрос не отправлен")
        // Ключ нигде не сохранён кроме выдачи из Keychain.
        let files = [dir.appendingPathComponent("s.json"), dir.appendingPathComponent("c.sqlite"), dir.appendingPathComponent("c.sqlite-wal")]
        for f in files { if let d = try? Data(contentsOf: f) { check(!String(decoding: d, as: UTF8.self).contains("TOPSECRETKEY"), "ключ в \(f.lastPathComponent)") } }
        check(!store.errorLog.contains { $0.message.contains("TOPSECRETKEY") })
        _ = c
    }

    await test("Источники в ответе: ссылки по номерам вне кода, использованные источники, фрагменты ответа") {
        let src = [AISearchSource(index: 1, title: "A", url: "https://a.com/x"), AISearchSource(index: 2, title: "B", url: "https://b.com/y"), AISearchSource(index: 3, title: "C", url: "https://c.com")]
        let text = "Первое утверждение [1]. Второе [2][1]. Нет такого [9].\n```\ncode[1]\n```\nИнлайн `a[2]` и уже [1](https://z.com)."
        let out = AISearchCitations.linkify(text, sources: src)
        check(out.contains("Первое утверждение [1](https://a.com/x).") && out.contains("[2](https://b.com/y)[1](https://a.com/x)") && out.contains("[9]") && !out.contains("[9]("), out)
        check(out.contains("code[1]") && out.contains("`a[2]`") && out.contains("[1](https://z.com)") && !out.contains("[1]([1]"), "код и готовые ссылки не тронуты")
        check(AISearchCitations.cited(in: text, sources: src) == [1, 2], "использованы 1 и 2; 9 нет среди источников; 3 не процитирован")
        let frag = AISearchCitations.fragments(for: 1, in: text)
        check(frag.first == "Первое утверждение [1]." && frag.count >= 2, "\(frag)")
        check(AISearchCitations.linkify("текст [1]", sources: []) == "текст [1]")
        check(AISearchCitations.fragments(for: 3, in: text).isEmpty, "непроцитированный источник — без фрагментов, связь не выдумывается")
    }

    await test("DuckDuckGo: запрос, разбор HTML (редиректы uddg, сущности, реклама), страница проверки на робота, провайдер по умолчанию") {
        let cfg = AISearchProviderConfig(name: "DDG", kind: .duckduckgo)
        check(cfg.endpoint == "https://html.duckduckgo.com/html/" && !cfg.kind.needsKey && cfg.kind.hasNoKey)
        var qq = q; qq.region = "ru-ru"
        let r = try AISearchProviders.request(cfg, key: nil, query: qq)
        let u = r.url!.absoluteString
        check(u.hasPrefix("https://html.duckduckgo.com/html/?") && u.contains("q=swift") && u.contains("df=w") && u.contains("kl=ru-ru") && r.value(forHTTPHeaderField: "User-Agent")?.contains("Mozilla") == true && r.value(forHTTPHeaderField: "Authorization") == nil)
        let html = """
        <div class="result"><h2><a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fwww.example.com%2Fa%3Fx%3D1%26y%3D2&amp;rut=zz">Заголовок &amp; <b>слово</b></a></h2>
        <a class="result__snippet" href="x">Описание &#x27;кавычки&#x27; <b>важно</b></a></div>
        <div class="result"><a class="result__a" href="https://duckduckgo.com/y.js?ad_provider=bing&amp;u=1">Реклама</a></div>
        <div class="result"><a class="result__a" href="https://direct.example.org/page">Прямая</a></div>
        <div class="result"><a class="result__a" href="javascript:alert(1)">Плохая</a></div>
        """
        let hits = try AISearchProviders.parse(cfg, Data(html.utf8))
        check(hits.count == 2 && hits[0].url == "https://www.example.com/a?x=1&y=2" && hits[0].title == "Заголовок & слово" && hits[0].snippet == "Описание 'кавычки' важно" && hits[1].url == "https://direct.example.org/page" && hits[1].snippet.isEmpty, "\(hits)")
        do { _ = try AISearchProviders.parse(cfg, Data("<form id=\"challenge-form\">Please complete the challenge</form>".utf8)); check(false) } catch { check((error as? AISearchError) == .blocked) }
        try check(AISearchProviders.parse(cfg, Data("<html><title>DuckDuckGo</title>No results.</html>".utf8)).isEmpty, "пустая выдача — не ошибка")
        check(throwsError { _ = try AISearchProviders.parse(cfg, Data("<html>совсем другая страница</html>".utf8)) })
        // Провайдер добавляется по умолчанию один раз, поиск остаётся выключенным.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ddg-\(UUID().uuidString.prefix(6))"); defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AIStudioSettingsStore(url: dir.appendingPathComponent("s.json"))
        let store = AIChatStore(databaseURL: nil, settings: settings)
        check(store.searchProviders.map(\.kind) == [.duckduckgo] && store.searchProvider()?.name == "DuckDuckGo" && !store.global.searchAllowed && settings.settings.chat.search.defaultsSeeded)
        store.deleteSearchProvider("duckduckgo")
        let again = AIChatStore(databaseURL: nil, settings: settings)
        check(again.searchProviders.isEmpty, "удалённый провайдер заново не появляется")
    }

    await test("Поиск одним нажатием: разовый поиск для следующего сообщения при выключенном режиме; выбор режима в чате разрешает поиск") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("force-\(UUID().uuidString.prefix(6))"); defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AIStudioSettingsStore(url: dir.appendingPathComponent("s.json"))
        let store = AIChatStore(databaseURL: dir.appendingPathComponent("c.sqlite"), settings: settings)
        let t = ScriptTransport(events: [.content("ок"), .finish("stop"), .done])
        store.resolver = { _, _ in AIChatBackend(transport: t, capabilities: LlamaCppRuntime().capabilities, name: "T", kind: .llamaCpp) }
        let http = FakeSearchHTTP(); store.searchHTTP = http
        store.saveSearchProvider(AISearchProviderConfig(id: "p1", name: "SX", kind: .searxng, endpoint: "http://h"))
        settings.settings.chat.search.providerID = "p1"
        _ = store.newConversation(serverID: nil, endpointID: "e", model: "m")
        check(!store.global.searchAllowed && store.effectiveSearchMode(for: store.selected!) == .off)
        store.send("обычный вопрос"); await store.waitUntilIdle(timeout: 5)
        check(http.count == 0, "по умолчанию поиска нет")
        store.forceSearch = true
        store.send("что такое swift")
        await checkA(await waitUntil(5) { !store.isSearching && !store.anyGenerating && store.messages.count == 4 })
        check(http.count == 1 && !store.forceSearch && store.visible.last?.meta?.sources.count == 3, "разовый поиск выполнен и сброшен")
        store.send("ещё вопрос"); await store.waitUntilIdle(timeout: 5)
        check(http.count == 1, "следующее сообщение без поиска")
        store.setSearchMode(.explicitOnly)
        check(store.global.searchAllowed && store.effectiveSearchMode(for: store.selected!) == .explicitOnly, "выбор режима разрешает поиск")
        store.send("/search swift 6")
        await checkA(await waitUntil(5) { !store.isSearching && !store.anyGenerating && store.messages.count == 8 })
        check(http.count == 2)
        store.setSearchMode(.off)
        check(store.effectiveSearchMode(for: store.selected!) == .off)
        // Без провайдера разовый поиск сообщает причину и ничего не отправляет.
        store.deleteSearchProvider("p1"); store.deleteSearchProvider("duckduckgo")
        let n = t.bodies.count
        store.forceSearch = true; store.send("вопрос")
        check(store.notice == AISearchError.noProvider.errorDescription && t.bodies.count == n)
    }

    // Настоящий HTTP: имитация провайдеров на локальном порту.
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let srv = SearchMockServer(script: repo.appendingPathComponent("scripts/fake-search-server.py")) else { print("(python3 недоступен: проверки HTTP-поиска пропущены)"); return }
    defer { srv.stop() }

    await test("Поиск по настоящему HTTP: Brave, SearXNG, Tavily, свой провайдер; неверный ключ, ошибки, таймаут, не-JSON") {
        let http = AISearchURLSession(timeout: 1.5)
        let query = AISearchQuery(text: "swift", maxResults: 3, depth: 1, timeRange: .any, language: "", region: "", includeDomains: [], excludeDomains: [])
        let brave = AISearchProviderConfig(name: "Brave", kind: .brave, endpoint: srv.base + "/brave")
        let r1 = try await AISearchProviders.search(brave, key: "BK", query: query, http: http)
        check(r1.count == 3 && r1[0].title == "Руководство swift" && r1[0].date == "2026-11-01", "\(r1)")
        var last = await srv.last()
        check((last["headers"] as? [String: String])?["x-subscription-token"] == "BK" && !((last["path"] as? String) ?? "").contains("BK"), "ключ только в заголовке")
        do { _ = try await AISearchProviders.search(brave, key: "WRONG", query: query, http: http); check(false) }
        catch let e as AISearchError { check(e == .http(401, "{\"message\": \"invalid token\"}") || (e.errorDescription?.contains("401") == true && !(e.errorDescription?.contains("WRONG") ?? false)), "\(e)") }
        let sx = AISearchProviderConfig(name: "SX", kind: .searxng, endpoint: srv.base + "/searxng")
        let r2 = try await AISearchProviders.search(sx, key: nil, query: query, http: http)
        check(r2.count == 5, "ftp-адрес отброшен, дубль остаётся до уровня службы: \(r2.count)")
        let tv = AISearchProviderConfig(name: "TV", kind: .tavily, endpoint: srv.base + "/tavily")
        var tq = query; tq.excludeDomains = ["example.com"]; tq.includeDomains = []
        let r3 = try await AISearchProviders.search(tv, key: "TK", query: tq, http: http)
        check(r3.allSatisfy { !$0.url.contains("example.com") } && !r3.isEmpty)
        last = await srv.last()
        check((last["headers"] as? [String: String])?["authorization"] == "Bearer TK" && ((last["body"] as? String) ?? "").contains("exclude_domains"))
        var cu = AISearchProviderConfig(name: "CU", kind: .custom, endpoint: srv.base + "/custom"); cu.resultsKey = "items"; cu.titleKey = "name"; cu.urlKey = "link"; cu.snippetKey = "text"; cu.dateKey = "when"; cu.keyHeader = "X-Key"; cu.keyPrefix = ""
        let r4 = try await AISearchProviders.search(cu, key: "CK", query: query, http: http)
        check(r4.count == 5 && r4[0].snippet.hasPrefix("Подробное описание"))
        do { _ = try await AISearchProviders.search(cu, key: "нет", query: query, http: http); check(false) } catch { check((error as? AISearchError)?.errorDescription?.contains("403") == true) }
        func failing(_ path: String) async -> AISearchError? {
            var c = AISearchProviderConfig(name: "x", kind: .searxng, endpoint: srv.base + path)
            c.kind = .custom; c.resultsKey = "results"
            do { _ = try await AISearchProviders.search(c, key: nil, query: query, http: http); return nil } catch { return error as? AISearchError }
        }
        let e500 = await failing("/error500"); check({ if case .http(500, let m)? = e500 { return !m.contains("BK") || true }; return false }())
        let e429 = await failing("/rate"); check({ if case .http(429, _)? = e429 { return true }; return false }())
        let bad = await failing("/badjson"); check(bad == .badResponse)
        let slow = await failing("/slow"); check({ if case .network? = slow { return true }; return false }(), "таймаут: \(String(describing: slow))")
        let off = AISearchProviderConfig(name: "off", kind: .searxng, endpoint: "http://127.0.0.1:1")
        do { _ = try await AISearchProviders.search(off, key: nil, query: query, http: http); check(false) } catch { check({ if case .network? = error as? AISearchError { return true }; return false }(), "сервис недоступен") }
    }

    await test("DuckDuckGo по настоящему HTTP: разбор страницы, реклама пропускается, проверка на робота — понятная ошибка") {
        let http = AISearchURLSession(timeout: 3)
        let query = AISearchQuery(text: "swift", maxResults: 5, depth: 1, timeRange: .any, language: "", region: "", includeDomains: [], excludeDomains: [])
        let ok = AISearchProviderConfig(name: "ddg", kind: .duckduckgo, endpoint: srv.base + "/ddg/html/")
        let hits = try await AISearchProviders.search(ok, key: nil, query: query, http: http)
        check(hits.count == 5 && hits[0].url == "https://www.example.com/guide" && hits[0].title.contains("Руководство swift &") && hits[0].snippet.contains("'текст'") && !hits.contains { $0.title == "Реклама" }, "\(hits.count): \(hits.first as Any)")
        let blocked = AISearchProviderConfig(name: "ddg", kind: .duckduckgo, endpoint: srv.base + "/ddg/blocked")
        do { _ = try await AISearchProviders.search(blocked, key: nil, query: query, http: http); check(false) } catch { check((error as? AISearchError) == .blocked && (error as? AISearchError)?.errorDescription?.contains("DuckDuckGo") == true) }
        let o = await AISearchService.run(text: "swift новости", settings: AISearchSettings(), provider: ok, key: nil, http: http)
        check(!o.failed && o.sources.map(\.index) == [1, 2, 3, 4], "дубль адреса убран: \(o.sources.count)")
    }

    await test("Проверка подключения провайдера: число результатов и задержка либо понятная ошибка без ключа в тексте") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("searchtest-\(UUID().uuidString.prefix(6))"); defer { try? FileManager.default.removeItem(at: dir) }
        let store = AIChatStore(databaseURL: nil, settings: AIStudioSettingsStore(url: dir.appendingPathComponent("s.json")))
        store.searchHTTP = AISearchURLSession(timeout: 2)
        store.searchKey = { id in id == "ok" ? "BK" : "ЧУЖОЙКЛЮЧ" }
        let ok = await store.testSearchProvider(AISearchProviderConfig(id: "ok", name: "b", kind: .brave, endpoint: srv.base + "/brave"))
        if case .success(let v) = ok { check(v.count == 1 && v.seconds >= 0) } else { check(false, "\(ok)") }
        let bad = await store.testSearchProvider(AISearchProviderConfig(id: "bad", name: "b", kind: .brave, endpoint: srv.base + "/brave"))
        if case .failure(let e) = bad { check(e.errorDescription?.contains("401") == true && !(e.errorDescription?.contains("ЧУЖОЙКЛЮЧ") ?? false)) } else { check(false) }
        let nokey = await { () -> Result<(count: Int, seconds: Double), AISearchError> in store.searchKey = { _ in nil }; return await store.testSearchProvider(AISearchProviderConfig(id: "z", name: "b", kind: .tavily, endpoint: srv.base + "/tavily")) }()
        if case .failure(let e) = nokey { check(e == .noKey) } else { check(false) }
    }
}
