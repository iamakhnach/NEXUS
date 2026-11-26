import Foundation

// Подсистема веб-поиска. Она не зависит от модели: запросы к провайдеру выполняет приложение, а результаты вставляются в запрос как справочный
// текст. Модель не вызывает инструменты. Ключи провайдеров — только в Keychain (`ai.search.<id>`), в настройках и базе их нет.

public enum AISearchProviderKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case duckduckgo, brave, searxng, tavily, custom
    public var id: String { rawValue }
    public var title: String { L10n.t("ai.search.provider.kind.\(rawValue)") }
    public var defaultEndpoint: String {
        switch self {
        case .brave: return "https://api.search.brave.com/res/v1/web/search"
        case .tavily: return "https://api.tavily.com/search"
        case .duckduckgo: return "https://html.duckduckgo.com/html/"
        case .searxng: return "http://localhost:8888"
        case .custom: return ""
        }
    }
    public var needsKey: Bool { self == .brave || self == .tavily }
    /// У провайдера вообще нет ключа (поле ключа не показывается).
    public var hasNoKey: Bool { self == .duckduckgo }
}

public struct AISearchProviderConfig: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var kind: AISearchProviderKind
    public var endpoint: String
    // Только для kind == .custom (GET с JSON-ответом): как называются параметры и поля.
    public var keyHeader = "Authorization"
    public var keyPrefix = "Bearer "
    public var queryParam = "q"
    public var resultsKey = "results"
    public var titleKey = "title"
    public var urlKey = "url"
    public var snippetKey = "content"
    public var dateKey = "date"
    public var extraParams = ""

    public init(id: String = UUID().uuidString, name: String, kind: AISearchProviderKind, endpoint: String? = nil) {
        self.id = id; self.name = name; self.kind = kind; self.endpoint = endpoint ?? kind.defaultEndpoint
    }

    public static func account(_ id: String) -> String { "ai.search.\(id)" }
    public var keyAccount: String { Self.account(id) }

    enum CodingKeys: String, CodingKey { case id, name, kind, endpoint, keyHeader, keyPrefix, queryParam, resultsKey, titleKey, urlKey, snippetKey, dateKey, extraParams }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id); name = try c.decode(String.self, forKey: .name); kind = try c.decode(AISearchProviderKind.self, forKey: .kind)
        endpoint = try c.decodeIfPresent(String.self, forKey: .endpoint) ?? kind.defaultEndpoint
        keyHeader = try c.decodeIfPresent(String.self, forKey: .keyHeader) ?? "Authorization"; keyPrefix = try c.decodeIfPresent(String.self, forKey: .keyPrefix) ?? "Bearer "
        queryParam = try c.decodeIfPresent(String.self, forKey: .queryParam) ?? "q"; resultsKey = try c.decodeIfPresent(String.self, forKey: .resultsKey) ?? "results"
        titleKey = try c.decodeIfPresent(String.self, forKey: .titleKey) ?? "title"; urlKey = try c.decodeIfPresent(String.self, forKey: .urlKey) ?? "url"
        snippetKey = try c.decodeIfPresent(String.self, forKey: .snippetKey) ?? "content"; dateKey = try c.decodeIfPresent(String.self, forKey: .dateKey) ?? "date"
        extraParams = try c.decodeIfPresent(String.self, forKey: .extraParams) ?? ""
    }
}

public struct AISearchQuery: Equatable, Sendable {
    public var text: String
    public var maxResults: Int
    public var depth: Int
    public var timeRange: AISearchSettings.TimeRange
    public var language: String
    public var region: String
    public var includeDomains: [String]
    public var excludeDomains: [String]
    public init(text: String, maxResults: Int, depth: Int, timeRange: AISearchSettings.TimeRange, language: String, region: String, includeDomains: [String], excludeDomains: [String]) {
        self.text = text; self.maxResults = maxResults; self.depth = depth; self.timeRange = timeRange; self.language = language; self.region = region; self.includeDomains = includeDomains; self.excludeDomains = excludeDomains
    }
}

public struct AISearchHit: Equatable, Sendable {
    public var title: String
    public var url: String
    public var snippet: String
    public var date: String?
    public init(title: String, url: String, snippet: String, date: String?) { self.title = title; self.url = url; self.snippet = snippet; self.date = date }
}

public enum AISearchError: Error, Equatable, LocalizedError, Sendable {
    case noProvider, noKey, badEndpoint, http(Int, String), network(String), badResponse, cancelled, blocked
    public var errorDescription: String? {
        switch self {
        case .noProvider: return L10n.t("ai.search.error.noProvider")
        case .noKey: return L10n.t("ai.search.error.noKey")
        case .badEndpoint: return L10n.t("ai.search.error.badEndpoint")
        case .http(let c, let m): return L10n.t("ai.search.error.http", c, m)
        case .network(let m): return L10n.t("ai.search.error.network", m)
        case .badResponse: return L10n.t("ai.search.error.badResponse")
        case .cancelled: return L10n.t("ai.search.error.cancelled")
        case .blocked: return L10n.t("ai.search.error.blocked")
        }
    }
}

public protocol AISearchHTTP: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, Int)
}

public struct AISearchURLSession: AISearchHTTP {
    private let session: URLSession
    public init(timeout: TimeInterval = 15) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout; cfg.timeoutIntervalForResource = timeout * 2; cfg.waitsForConnectivity = false
        session = URLSession(configuration: cfg)
    }
    public func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (d, r) = try await session.data(for: request)
        return (d, (r as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

// MARK: - Провайдеры

public enum AISearchProviders {
    /// Запрос к провайдеру. Ключ попадает только в заголовок; адреса — только http(s).
    public static func request(_ cfg: AISearchProviderConfig, key: String?, query q: AISearchQuery) throws -> URLRequest {
        guard var comps = URLComponents(string: cfg.endpoint.trimmingCharacters(in: .whitespaces)), let scheme = comps.scheme?.lowercased(), ["http", "https"].contains(scheme), comps.host != nil else { throw AISearchError.badEndpoint }
        if cfg.kind.needsKey, (key ?? "").isEmpty { throw AISearchError.noKey }
        var req: URLRequest
        func rangeCode(_ r: AISearchSettings.TimeRange, _ map: [AISearchSettings.TimeRange: String]) -> String? { map[r] }
        switch cfg.kind {
        case .duckduckgo:
            // У DuckDuckGo нет официального API поиска: используется их HTML-версия (без JavaScript), страница разбирается как текст.
            var items = [URLQueryItem(name: "q", value: q.text)]
            if let f = rangeCode(q.timeRange, [.day: "d", .week: "w", .month: "m", .year: "y"]) { items.append(URLQueryItem(name: "df", value: f)) }
            if !q.region.isEmpty { items.append(URLQueryItem(name: "kl", value: q.region.lowercased().contains("-") ? q.region.lowercased() : "wt-wt")) }
            comps.queryItems = (comps.queryItems ?? []) + items
            guard let url = comps.url else { throw AISearchError.badEndpoint }
            req = URLRequest(url: url)
            req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
            req.setValue("text/html", forHTTPHeaderField: "Accept")
            req.setValue("ru,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        case .brave:
            var items = [URLQueryItem(name: "q", value: q.text), URLQueryItem(name: "count", value: String(min(max(q.maxResults, 1), 20)))]
            if let f = rangeCode(q.timeRange, [.day: "pd", .week: "pw", .month: "pm", .year: "py"]) { items.append(URLQueryItem(name: "freshness", value: f)) }
            if !q.region.isEmpty { items.append(URLQueryItem(name: "country", value: q.region)) }
            if !q.language.isEmpty { items.append(URLQueryItem(name: "search_lang", value: q.language)) }
            comps.queryItems = (comps.queryItems ?? []) + items
            guard let url = comps.url else { throw AISearchError.badEndpoint }
            req = URLRequest(url: url)
            req.setValue(key, forHTTPHeaderField: "X-Subscription-Token")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
        case .searxng:
            if !comps.path.hasSuffix("/search") { comps.path = (comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path) + "/search" }
            var items = [URLQueryItem(name: "q", value: q.text), URLQueryItem(name: "format", value: "json"), URLQueryItem(name: "categories", value: "general")]
            if let r = rangeCode(q.timeRange, [.day: "day", .week: "week", .month: "month", .year: "year"]) { items.append(URLQueryItem(name: "time_range", value: r)) }
            if !q.language.isEmpty { items.append(URLQueryItem(name: "language", value: q.language)) }
            comps.queryItems = (comps.queryItems ?? []) + items
            guard let url = comps.url else { throw AISearchError.badEndpoint }
            req = URLRequest(url: url)
            if let k = key, !k.isEmpty { req.setValue("Bearer " + k, forHTTPHeaderField: "Authorization") }
        case .tavily:
            guard let url = comps.url else { throw AISearchError.badEndpoint }
            req = URLRequest(url: url); req.httpMethod = "POST"
            var body: [String: Any] = ["query": q.text, "max_results": min(max(q.maxResults, 1), 20), "search_depth": q.depth >= 2 ? "advanced" : "basic"]
            if let r = rangeCode(q.timeRange, [.day: "day", .week: "week", .month: "month", .year: "year"]) { body["time_range"] = r }
            if !q.includeDomains.isEmpty { body["include_domains"] = q.includeDomains }
            if !q.excludeDomains.isEmpty { body["exclude_domains"] = q.excludeDomains }
            req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer " + (key ?? ""), forHTTPHeaderField: "Authorization")
        case .custom:
            var items = [URLQueryItem(name: cfg.queryParam.isEmpty ? "q" : cfg.queryParam, value: q.text)]
            for pair in cfg.extraParams.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                if kv.count == 2 { items.append(URLQueryItem(name: kv[0], value: kv[1])) }
            }
            comps.queryItems = (comps.queryItems ?? []) + items
            guard let url = comps.url else { throw AISearchError.badEndpoint }
            req = URLRequest(url: url)
            if let k = key, !k.isEmpty { req.setValue(cfg.keyPrefix + k, forHTTPHeaderField: cfg.keyHeader.isEmpty ? "Authorization" : cfg.keyHeader) }
        }
        req.timeoutInterval = 15
        return req
    }

    public static func parse(_ cfg: AISearchProviderConfig, _ data: Data) throws -> [AISearchHit] {
        if cfg.kind == .duckduckgo { return try DuckDuckGoParser.parse(data) }
        guard let j = try? JSONSerialization.jsonObject(with: data) else { throw AISearchError.badResponse }
        func str(_ d: [String: Any], _ keys: [String]) -> String? { for k in keys { if let s = d[k] as? String, !s.isEmpty { return s } }; return nil }
        var rows: [[String: Any]] = []
        var titleK = ["title"], urlK = ["url"], snipK = ["content", "description", "snippet"], dateK = ["publishedDate", "published_date", "page_age", "age", "date"]
        switch cfg.kind {
        case .brave:
            guard let o = j as? [String: Any] else { throw AISearchError.badResponse }
            rows = ((o["web"] as? [String: Any])?["results"] as? [[String: Any]]) ?? []
            snipK = ["description"]; dateK = ["page_age", "age"]
        case .duckduckgo: throw AISearchError.badResponse
        case .searxng, .tavily:
            guard let o = j as? [String: Any], let r = o["results"] as? [[String: Any]] else { throw AISearchError.badResponse }
            rows = r
        case .custom:
            guard let o = j as? [String: Any], let r = o[cfg.resultsKey] as? [[String: Any]] else { throw AISearchError.badResponse }
            rows = r; titleK = [cfg.titleKey]; urlK = [cfg.urlKey]; snipK = [cfg.snippetKey]; dateK = [cfg.dateKey]
        }
        return rows.compactMap { r in
            guard let url = str(r, urlK), let u = URL(string: url), let s = u.scheme?.lowercased(), ["http", "https"].contains(s), u.host != nil else { return nil }
            let title = Sanitize.text(str(r, titleK) ?? u.host ?? url, maxLength: 200)
            return AISearchHit(title: title, url: url, snippet: Sanitize.text(str(r, snipK) ?? "", maxLength: 1500), date: str(r, dateK).map { Sanitize.text($0, maxLength: 60) })
        }
    }

    /// Выполняет один запрос. Тело ошибки обрезается и очищается: ключ в сообщение не попадает.
    public static func search(_ cfg: AISearchProviderConfig, key: String?, query: AISearchQuery, http: AISearchHTTP) async throws -> [AISearchHit] {
        let req = try request(cfg, key: key, query: query)
        do {
            let (data, code) = try await http.send(req)
            guard (200..<300).contains(code) else {
                var body = Sanitize.text(String(decoding: data.prefix(300), as: UTF8.self), maxLength: 200)
                if let k = key, !k.isEmpty { body = body.replacingOccurrences(of: k, with: "***") }
                throw AISearchError.http(code, body)
            }
            return try parse(cfg, data)
        } catch let e as AISearchError { throw e }
        catch is CancellationError { throw AISearchError.cancelled }
        catch let e as URLError where e.code == .cancelled { throw AISearchError.cancelled }
        catch { throw AISearchError.network(AIRedactor.clean((error as NSError).localizedDescription, maxLength: 160)) }
    }
}

// MARK: - Служба поиска

public struct AISearchOutcome: Equatable, Sendable {
    public var queries: [String]
    public var sources: [AISearchSource]
    public var note: String?
    public var providerName: String?
    public var seconds: Double
    public var failed: Bool
    public init(queries: [String], sources: [AISearchSource], note: String?, providerName: String?, seconds: Double, failed: Bool) {
        self.queries = queries; self.sources = sources; self.note = note; self.providerName = providerName; self.seconds = seconds; self.failed = failed
    }
}

public enum AISearchService {
    /// Явная просьба искать: «/search …», «/поиск …» или фразы вроде «найди в интернете». Возвращает текст запроса без команды.
    public static func explicitQuery(from text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for p in ["/search ", "/поиск ", "/web "] where t.lowercased().hasPrefix(p) { return String(t.dropFirst(p.count)).trimmingCharacters(in: .whitespaces) }
        let l = t.lowercased()
        let phrases = ["найди в интернете", "поищи в интернете", "поищи в сети", "найди в сети", "загугли", "search the web", "search online", "look it up online"]
        return phrases.contains { l.contains($0) } ? t : nil
    }

    /// «Автоматически»: поиск по признакам актуальности (новости, цены, версии, годы, «сейчас»). Это эвристика приложения, а не решение модели.
    public static func looksTimeSensitive(_ text: String) -> Bool {
        let l = text.lowercased()
        guard l.count >= 12 else { return false }
        let keys = ["сегодня", "сейчас", "новост", "последн", "актуальн", "свеж", "курс ", "цена", "стоимость", "погода", "вышел", "выйдет", "релиз", "версия", "кто выиграл", "2024", "2025", "2026", "2027",
                    "latest", "current", "news", "price", "release", "today", "recent", "who won", "weather"]
        return keys.contains { l.contains($0) }
    }

    /// Нужен ли поиск для этого текста при данном режиме. `manual` всегда требует подтверждения, поэтому решение о запуске принимает пользователь.
    public static func shouldSearch(mode: AISearchMode, text: String) -> Bool {
        switch mode {
        case .off: return false
        case .explicitOnly: return explicitQuery(from: text) != nil
        case .auto: return explicitQuery(from: text) != nil || looksTimeSensitive(text)
        case .manual: return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Поисковые запросы по тексту сообщения. Это простые текстовые правила, не модель: основной запрос — сам вопрос; дополнительные — его ключевые слова
    /// и первое предложение. Цитаты и вложения в запрос не попадают.
    public static func queries(from text: String, count: Int) -> [String] {
        var base = explicitQuery(from: text) ?? text
        for p in ["/search ", "/поиск ", "/web "] where base.lowercased().hasPrefix(p) { base = String(base.dropFirst(p.count)) }
        let main = shorten(base.trimmingCharacters(in: .whitespacesAndNewlines), 220)
        guard !main.isEmpty else { return [] }
        var out = [main]
        guard count > 1 else { return out }
        let sentence = shorten(base.split(whereSeparator: { ".?!\n".contains($0) }).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? "", 160)
        if !sentence.isEmpty, !out.contains(sentence) { out.append(sentence) }
        let stop: Set<String> = ["что", "как", "где", "когда", "почему", "это", "для", "или", "про", "при", "the", "and", "for", "what", "how", "with", "that", "this"]
        let words = main.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count > 3 && !stop.contains($0) }
        let keywords = Array(NSOrderedSet(array: words)).compactMap { $0 as? String }.prefix(8).joined(separator: " ")
        if !keywords.isEmpty, !out.contains(keywords) { out.append(keywords) }
        return Array(out.prefix(count))
    }

    private static func shorten(_ s: String, _ n: Int) -> String { s.count <= n ? s : String(s.prefix(n)).trimmingCharacters(in: .whitespaces) }

    static func domain(_ url: String) -> String { (URL(string: url)?.host ?? "").lowercased().replacingOccurrences(of: "www.", with: "") }
    static func matches(_ host: String, _ pattern: String) -> Bool {
        let p = pattern.lowercased().trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "www.", with: "")
        return !p.isEmpty && (host == p || host.hasSuffix("." + p))
    }

    /// Выполняет поиск по всем запросам, убирает дубли и исключённые домены, ставит предпочитаемые впереди, нумерует источники.
    public static func run(text: String, settings s: AISearchSettings, provider: AISearchProviderConfig?, key: String?, http: AISearchHTTP, now: Date = Date()) async -> AISearchOutcome {
        let started = Date()
        guard let provider else { return AISearchOutcome(queries: [], sources: [], note: AISearchError.noProvider.errorDescription, providerName: nil, seconds: 0, failed: true) }
        let qs = queries(from: text, count: max(1, min(s.queryCount, 3)))
        var hits: [AISearchHit] = [], errors: [String] = []
        let perQuery = max(s.maxSources, 1)
        for q in qs {
            if Task.isCancelled { break }
            let query = AISearchQuery(text: q, maxResults: perQuery, depth: s.depth, timeRange: s.timeRange, language: s.language, region: s.region, includeDomains: s.preferredDomains, excludeDomains: s.excludedDomains)
            do { hits += try await AISearchProviders.search(provider, key: key, query: query, http: http) }
            catch let e as AISearchError { errors.append(e.errorDescription ?? "") }
            catch { errors.append(error.localizedDescription) }
        }
        var seen = Set<String>(), unique: [AISearchHit] = []
        for h in hits {
            let host = domain(h.url)
            if s.excludedDomains.contains(where: { matches(host, $0) }) { continue }
            if seen.insert(h.url).inserted { unique.append(h) }
        }
        let preferred = unique.filter { h in s.preferredDomains.contains { matches(domain(h.url), $0) } }
        let rest = unique.filter { h in !preferred.contains(h) }
        let limit = s.depth >= 2 ? 800 : 300
        let sources = (preferred + rest).prefix(max(s.maxSources, 1)).enumerated().map { i, h in
            AISearchSource(index: i + 1, title: h.title, url: h.url, date: h.date, snippet: String(h.snippet.prefix(limit)))
        }
        let failedAll = sources.isEmpty && !errors.isEmpty
        var note: String?
        if failedAll { note = errors.first } else if sources.isEmpty { note = L10n.t("ai.search.note.noResults") } else if !errors.isEmpty { note = L10n.t("ai.search.note.partial", errors.count) }
        return AISearchOutcome(queries: qs, sources: Array(sources), note: note, providerName: provider.name, seconds: Date().timeIntervalSince(started), failed: failedAll)
    }

    /// Блок результатов для запроса к модели. Результаты — недоверенный текст из интернета: об этом сказано модели.
    public static func block(_ o: AISearchOutcome, now: Date = Date()) -> String? {
        guard !o.sources.isEmpty else { return nil }
        let f = DateFormatter(); f.locale = Locale(identifier: "ru_RU"); f.dateFormat = "d MMMM yyyy"
        var lines = [L10n.t("ai.search.block.head", f.string(from: now), o.queries.joined(separator: "; "))]
        for s in o.sources {
            lines.append("[\(s.index)] \(s.title) — \(s.url)" + (s.date.map { " (\($0))" } ?? ""))
            if !s.snippet.isEmpty { lines.append("    " + s.snippet.replacingOccurrences(of: "\n", with: " ")) }
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Ссылки на источники в ответе

public enum AISearchCitations {
    /// Номера источников, на которые модель сослалась в ответе ([1], [2][3]).
    public static func cited(in text: String, sources: [AISearchSource]) -> [Int] {
        let valid = Set(sources.map(\.index))
        guard let re = try? NSRegularExpression(pattern: #"\[(\d{1,2})\]"#) else { return [] }
        let ns = text as NSString
        var out: [Int] = []
        re.enumerateMatches(in: text, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let m, let n = Int(ns.substring(with: m.range(at: 1))), valid.contains(n), !out.contains(n) else { return }
            out.append(n)
        }
        return out.sorted()
    }

    /// Превращает [n] в ссылку на источник вне блоков кода. Номера, которых нет среди источников, остаются обычным текстом.
    public static func linkify(_ text: String, sources: [AISearchSource]) -> String {
        guard !sources.isEmpty, text.contains("[") else { return text }
        let urls = Dictionary(sources.map { ($0.index, $0.url) }, uniquingKeysWith: { a, _ in a })
        var out: [String] = [], inFence = false
        for line in text.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") || t.hasPrefix("~~~") { inFence.toggle(); out.append(line); continue }
            if inFence { out.append(line); continue }
            // Не трогаем уже оформленные ссылки [n](...) и инлайн-код.
            let parts = line.components(separatedBy: "`")
            out.append(parts.enumerated().map { i, part in i % 2 == 1 ? part : replaceRefs(part, urls) }.joined(separator: "`"))
        }
        return out.joined(separator: "\n")
    }

    private static func replaceRefs(_ s: String, _ urls: [Int: String]) -> String {
        guard let re = try? NSRegularExpression(pattern: #"\[(\d{1,2})\](?!\()"#) else { return s }
        let ns = s as NSString
        var out = "", last = 0
        re.enumerateMatches(in: s, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let m, let n = Int(ns.substring(with: m.range(at: 1))), let u = urls[n] else { return }
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += "[\(n)](\(u))"
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }

    /// Фрагменты ответа (предложения), в которых модель сослалась на источник. Приложение показывает связь «источник ↔ фрагмент» по ссылкам модели
    /// и не проверяет, что источник действительно содержит это утверждение.
    public static func fragments(for index: Int, in text: String, limit: Int = 3) -> [String] {
        let marker = "[\(index)]"
        var out: [String] = []
        var cur = ""
        for ch in text {
            cur.append(ch)
            if ".!?\n".contains(ch) {
                let t = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.contains(marker) { out.append(String(t.prefix(240))) }
                cur = ""
            }
        }
        let t = cur.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.contains(marker) { out.append(String(t.prefix(240))) }
        return Array(out.prefix(limit))
    }
}


/// Разбор HTML-страницы результатов DuckDuckGo (html.duckduckgo.com). Это не API: вёрстка может измениться, тогда разбор вернёт «ответ не распознан».
public enum DuckDuckGoParser {
    public static func parse(_ data: Data) throws -> [AISearchHit] {
        let html = String(decoding: data.prefix(3_000_000), as: UTF8.self)
        let lower = html.lowercased()
        // Страница проверки на робота: результатов нет, повторять запросы бессмысленно.
        if lower.contains("anomaly-modal") || lower.contains("challenge-form") || lower.contains("unusual traffic") || lower.contains("not a robot") { throw AISearchError.blocked }
        guard let titleRe = try? NSRegularExpression(pattern: #"<a[^>]*class="[^"]*result__a[^"]*"[^>]*href="([^"]+)"[^>]*>(.*?)</a>"#, options: [.dotMatchesLineSeparators]),
              let snipRe = try? NSRegularExpression(pattern: #"class="[^"]*result__snippet[^"]*"[^>]*>(.*?)</a>"#, options: [.dotMatchesLineSeparators]) else { throw AISearchError.badResponse }
        let ns = html as NSString
        let titles = titleRe.matches(in: html, range: NSRange(location: 0, length: ns.length))
        let snips = snipRe.matches(in: html, range: NSRange(location: 0, length: ns.length))
        var out: [AISearchHit] = []
        for (i, m) in titles.enumerated() {
            let href = ns.substring(with: m.range(at: 1))
            guard let url = realURL(decodeEntities(href)) else { continue }
            // Рекламные блоки ведут через y.js: пропускаем.
            if url.contains("duckduckgo.com/y.js") || url.contains("ad_provider") { continue }
            // Описание берётся из ближайшего блока после заголовка (до следующего заголовка).
            var snippet = ""
            let end = i + 1 < titles.count ? titles[i + 1].range.location : ns.length
            if let sm = snips.first(where: { $0.range.location > m.range.location && $0.range.location < end }) { snippet = strip(ns.substring(with: sm.range(at: 1))) }
            let title = strip(ns.substring(with: m.range(at: 2)))
            out.append(AISearchHit(title: Sanitize.text(title.isEmpty ? url : title, maxLength: 200), url: url, snippet: Sanitize.text(snippet, maxLength: 1500), date: nil))
        }
        if out.isEmpty {
            // Пустая выдача — не обязательно ошибка (запрос без результатов), но страница без признаков DuckDuckGo — не распознана.
            if lower.contains("no results") || lower.contains("no more results") || lower.contains("duckduckgo") { return [] }
            throw AISearchError.badResponse
        }
        return out
    }

    /// Ссылки результатов идут через редирект //duckduckgo.com/l/?uddg=<адрес>&rut=...: берём настоящий адрес.
    static func realURL(_ href: String) -> String? {
        var h = href
        if h.hasPrefix("//") { h = "https:" + h }
        if let c = URLComponents(string: h), c.host?.hasSuffix("duckduckgo.com") == true, c.path.hasPrefix("/l/"), let u = c.queryItems?.first(where: { $0.name == "uddg" })?.value { h = u }
        guard let u = URL(string: h), let s = u.scheme?.lowercased(), ["http", "https"].contains(s), u.host != nil else { return nil }
        return h
    }

    static func strip(_ s: String) -> String {
        let noTags = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return decodeEntities(noTags).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func decodeEntities(_ s: String) -> String {
        var out = s
        for (k, v) in [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#x27;", "'"), ("&#39;", "'"), ("&nbsp;", " "), ("&hellip;", "…"), ("&mdash;", "—"), ("&ndash;", "–")] { out = out.replacingOccurrences(of: k, with: v) }
        return out
    }
}
