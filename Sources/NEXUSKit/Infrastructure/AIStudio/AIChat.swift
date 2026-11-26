import Foundation

// Чат — обычные запросы Chat Completions к выбранной модели. Никаких инструментов, function calling, доступа к файлам и терминалу:
// в запрос уходят только сообщения диалога и параметры генерации.

public enum AIChatRole: String, Codable, Sendable { case system, user, assistant }

public struct AIChatTurn: Equatable, Sendable {
    public var role: AIChatRole
    public var content: String
    public init(role: AIChatRole, content: String) { self.role = role; self.content = content }
}

/// Параметры генерации диалога. nil — не отправлять (использовать значения сервера).
public struct AIChatParams: Codable, Equatable, Sendable {
    public var temperature: Double?
    public var topP: Double?
    public var maxTokens: Int?
    public var topK: Int?
    public var repeatPenalty: Double?
    public var stop: [String]?
    public var seed: Int?
    public init(temperature: Double? = nil, topP: Double? = nil, maxTokens: Int? = nil, topK: Int? = nil, repeatPenalty: Double? = nil, stop: [String]? = nil, seed: Int? = nil) {
        self.temperature = temperature; self.topP = topP; self.maxTokens = maxTokens; self.topK = topK; self.repeatPenalty = repeatPenalty; self.stop = stop; self.seed = seed
    }

    /// Поверх этих параметров накладываются заданные в `over` (nil в `over` оставляет значение как есть).
    public func overlaid(by over: AIChatParams?) -> AIChatParams {
        guard let o = over else { return self }
        return AIChatParams(temperature: o.temperature ?? temperature, topP: o.topP ?? topP, maxTokens: o.maxTokens ?? maxTokens, topK: o.topK ?? topK,
                            repeatPenalty: o.repeatPenalty ?? repeatPenalty, stop: o.stop ?? stop, seed: o.seed ?? seed)
    }
    public var isEmpty: Bool { self == AIChatParams() }
}

public struct AIChatTimings: Equatable, Sendable {
    public var promptTokens: Int?
    public var predictedTokens: Int?
    public var promptPerSecond: Double?
    public var predictedPerSecond: Double?
    public var predictedSeconds: Double?
    /// Время обработки промпта на сервере (`prompt_ms`) и число токенов промпта, взятых из кэша (`cache_n`).
    public var promptSeconds: Double?
    public var cachedTokens: Int?
    public init(promptTokens: Int? = nil, predictedTokens: Int? = nil, promptPerSecond: Double? = nil, predictedPerSecond: Double? = nil, predictedSeconds: Double? = nil,
                promptSeconds: Double? = nil, cachedTokens: Int? = nil) {
        self.promptTokens = promptTokens; self.predictedTokens = predictedTokens; self.promptPerSecond = promptPerSecond
        self.predictedPerSecond = predictedPerSecond; self.predictedSeconds = predictedSeconds; self.promptSeconds = promptSeconds; self.cachedTokens = cachedTokens
    }
}

/// Фактические показатели ответа — только то, что прислал сервер (без оценок приложения).
public struct AIChatStats: Codable, Equatable, Sendable {
    public var promptTokens: Int?
    public var completionTokens: Int?
    public var promptPerSecond: Double?
    public var generationPerSecond: Double?
    public var seconds: Double?
    public var finishReason: String?
    /// Время до первого токена (любого: рассуждения или текста) и до первого токена ответа. Измеряет приложение от отправки запроса:
    /// в значение входят сеть и SSH, поэтому оно приблизительное.
    public var firstTokenSeconds: Double?
    public var firstContentSeconds: Double?
    /// Серверное время обработки промпта (`timings.prompt_ms`) и токены промпта из кэша (`timings.cache_n`).
    public var serverPromptSeconds: Double?
    public var cachedTokens: Int?
    /// Приход фрагментов ответа по интервалам `timelineStep` секунд от начала запроса (токены ≈ фрагменты).
    public var timeline: [Int]?
    public static let timelineStep = 0.25
    public init(promptTokens: Int? = nil, completionTokens: Int? = nil, promptPerSecond: Double? = nil, generationPerSecond: Double? = nil, seconds: Double? = nil, finishReason: String? = nil,
                firstTokenSeconds: Double? = nil, firstContentSeconds: Double? = nil, serverPromptSeconds: Double? = nil, cachedTokens: Int? = nil, timeline: [Int]? = nil) {
        self.promptTokens = promptTokens; self.completionTokens = completionTokens; self.promptPerSecond = promptPerSecond
        self.generationPerSecond = generationPerSecond; self.seconds = seconds; self.finishReason = finishReason
        self.firstTokenSeconds = firstTokenSeconds; self.firstContentSeconds = firstContentSeconds; self.serverPromptSeconds = serverPromptSeconds; self.cachedTokens = cachedTokens; self.timeline = timeline
    }
}

public enum AIChatEvent: Equatable, Sendable {
    case content(String)
    case reasoning(String)
    case finish(String)
    case usage(prompt: Int?, completion: Int?)
    case timings(AIChatTimings)
    case done
}

public enum AIChatError: Error, Equatable, LocalizedError, Sendable {
    case network(String)
    case unauthorized
    case notFound
    case incompatible(String)
    case server(code: Int, message: String)
    case loading
    case empty
    case notConnected

    public var errorDescription: String? {
        switch self {
        case .network(let m): return L10n.t("ai.chat.error.network", m)
        case .unauthorized: return L10n.t("ai.chat.error.unauthorized")
        case .notFound: return L10n.t("ai.chat.error.notFound")
        case .incompatible(let m): return L10n.t("ai.chat.error.incompatible", m)
        case .server(let c, let m): return L10n.t("ai.chat.error.server", c, m)
        case .loading: return L10n.t("ai.chat.error.loading")
        case .empty: return L10n.t("ai.chat.error.empty")
        case .notConnected: return L10n.t("ai.chat.error.notConnected")
        }
    }

    /// Ошибка по коду HTTP и телу ответа.
    public static func http(_ code: Int, body: String) -> AIChatError {
        var message = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if let d = message.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            if let e = j["error"] as? [String: Any], let m = e["message"] as? String { message = m }
            else if let m = j["error"] as? String { message = m }
            else if let m = j["message"] as? String { message = m }
        }
        message = AIRedactor.clean(message, maxLength: 300)
        switch code {
        case 401, 403: return .unauthorized
        case 404: return .notFound
        case 503: return message.lowercased().contains("loading") ? .loading : .server(code: code, message: message)
        case 400, 422: return .incompatible(message)
        default: return .server(code: code, message: message)
        }
    }
}

// MARK: - Запрос и разбор потока

public enum AIChatWire {
    /// Тело запроса Chat Completions. Параметры, которые runtime не поддерживает, не отправляются.
    public static func body(model: String, turns: [AIChatTurn], params: AIChatParams, capabilities: AIRuntimeCapabilities, stream: Bool = true, disablePromptCache: Bool = false,
                            reasoning: (style: AIReasoningStyle, level: AIReasoningLevel)? = nil) throws -> Data {
        var b: [String: Any] = ["model": model, "messages": turns.map { ["role": $0.role.rawValue, "content": $0.content] }, "stream": stream]
        if stream { b["stream_options"] = ["include_usage": true] }
        let sent = sentParams(params, capabilities)
        for (k, v) in sent.values { b[k] = v }
        // Для замеров скорости: кэш промпта выключается (только у runtime, который его знает), чтобы промпт обрабатывался заново.
        if disablePromptCache, capabilities.timingsInResponse { b["cache_prompt"] = false }
        if let r = reasoning { for (k, v) in reasoningFields(r.style, r.level) { b[k] = v } }
        return try JSONSerialization.data(withJSONObject: b, options: [.sortedKeys])
    }

    /// Какие параметры генерации реально уйдут в запрос и какие пропущены (с причиной) — одно место для отправки и для предпросмотра.
    public static func sentParams(_ p: AIChatParams, _ c: AIRuntimeCapabilities) -> (values: [String: Any], skipped: [String: String]) {
        var v: [String: Any] = [:], skip: [String: String] = [:]
        let why = L10n.t("ai.chat.param.unsupported")
        func put(_ key: String, _ supported: Bool, _ value: Any?) {
            guard let value else { return }
            if supported { v[key] = value } else { skip[key] = why }
        }
        put("temperature", c.temperature, p.temperature); put("top_p", c.topP, p.topP); put("max_tokens", c.maxTokens, p.maxTokens)
        put("top_k", c.topK, p.topK); put("repeat_penalty", c.repeatPenalty, p.repeatPenalty); put("seed", c.seed, p.seed)
        if let s = p.stop, !s.isEmpty { put("stop", c.stop, s) }
        return (v, skip)
    }

    /// Поля запроса для уровня рассуждения. Какой стиль доступен модели, определяет `AIModelCapabilities`; неподдерживаемый стиль сюда не попадает.
    static func reasoningFields(_ style: AIReasoningStyle, _ level: AIReasoningLevel) -> [String: Any] {
        switch style {
        case .none: return [:]
        case .openAIEffort: return ["reasoning_effort": level.wire]
        case .templateEffort: return ["chat_template_kwargs": ["reasoning_effort": level.wire]]
        case .enableThinking: return ["chat_template_kwargs": ["enable_thinking": level != .off]]
        }
    }

    /// Строка потока SSE → события. Пустые строки, комментарии и служебные поля игнорируются.
    public static func events(fromLine raw: String) throws -> [AIChatEvent] {
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("data:") else { return [] }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { return [.done] }
        guard let d = payload.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [] }
        if let e = j["error"] { throw AIChatError.http((e as? [String: Any])?["code"] as? Int ?? 500, body: payload) }
        var out: [AIChatEvent] = []
        if let ch = (j["choices"] as? [[String: Any]])?.first {
            if let delta = ch["delta"] as? [String: Any] {
                if let r = (delta["reasoning_content"] ?? delta["reasoning"]) as? String, !r.isEmpty { out.append(.reasoning(r)) }
                if let c = delta["content"] as? String, !c.isEmpty { out.append(.content(c)) }
            }
            if let f = ch["finish_reason"] as? String { out.append(.finish(f)) }
        }
        if let u = j["usage"] as? [String: Any] { out.append(.usage(prompt: u["prompt_tokens"] as? Int, completion: u["completion_tokens"] as? Int)) }
        if let t = j["timings"] as? [String: Any] {
            func num(_ k: String) -> Double? { (t[k] as? NSNumber)?.doubleValue }
            out.append(.timings(AIChatTimings(promptTokens: (t["prompt_n"] as? NSNumber)?.intValue, predictedTokens: (t["predicted_n"] as? NSNumber)?.intValue,
                                              promptPerSecond: num("prompt_per_second"), predictedPerSecond: num("predicted_per_second"), predictedSeconds: num("predicted_ms").map { $0 / 1000 },
                                              promptSeconds: num("prompt_ms").map { $0 / 1000 }, cachedTokens: (t["cache_n"] as? NSNumber)?.intValue)))
        }
        return out
    }

    /// Список моделей из ответа /v1/models (OpenAI: data[].id; llama.cpp: models[].model).
    public static func parseModels(_ data: Data) -> [String] {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        if let list = j["data"] as? [[String: Any]] { return list.compactMap { $0["id"] as? String }.map { Sanitize.text($0, maxLength: 200) } }
        if let list = j["models"] as? [[String: Any]] { return list.compactMap { ($0["model"] ?? $0["name"]) as? String }.map { Sanitize.text($0, maxLength: 200) } }
        return []
    }
}

// MARK: - Транспорт

public protocol AIChatTransport: Sendable {
    func listModels() async throws -> [String]
    /// Потоковый запрос. Ошибки приходят как завершение потока с ошибкой; отмена задачи закрывает соединение.
    func stream(body: Data) -> AsyncThrowingStream<AIChatEvent, Error>
    /// Сырой ответ /props (llama.cpp) или nil, если endpoint его не отдаёт. Нужен только для определения возможностей модели.
    func fetchProps() async -> Data?
}

public extension AIChatTransport {
    func fetchProps() async -> Data? { nil }
}

enum AIEndpointPaths {
    /// /props лежит в корне сервера, а базовый адрес API заканчивается на /v1.
    static func root(_ base: String) -> String { base.hasSuffix("/v1") ? String(base.dropLast(3)) : base }
}

/// Прямое HTTP-подключение с Mac. Ключ берётся из Keychain и уходит только в заголовке Authorization.
public final class AIDirectTransport: AIChatTransport, @unchecked Sendable {
    private let base: String
    private let key: String?
    private let session: URLSession

    public init(baseURL: String, key: String?, session: URLSession? = nil) {
        base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        self.key = (key?.isEmpty == false) ? key : nil
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 3600
        cfg.waitsForConnectivity = false
        self.session = session ?? URLSession(configuration: cfg)
    }

    private func request(_ path: String, method: String = "GET", body: Data? = nil) throws -> URLRequest {
        guard let url = URL(string: base + path) else { throw AIChatError.network(L10n.t("ai.studio.error.url")) }
        var r = URLRequest(url: url)
        r.httpMethod = method
        if let key { r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        if let body { r.httpBody = body; r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return r
    }

    private func mapNetwork(_ e: Error) -> AIChatError {
        if let u = e as? URLError, u.code == .cancelled { return .network(L10n.t("ai.chat.error.cancelledShort")) }
        return .network(AIRedactor.clean((e as NSError).localizedDescription, maxLength: 200))
    }

    public func listModels() async throws -> [String] {
        do {
            let (data, resp) = try await session.data(for: try request("/models", method: "GET"))
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { throw AIChatError.http(code, body: String(decoding: data.prefix(2000), as: UTF8.self)) }
            return AIChatWire.parseModels(data)
        } catch let e as AIChatError { throw e } catch { throw mapNetwork(error) }
    }

    public func fetchProps() async -> Data? {
        guard let url = URL(string: AIEndpointPaths.root(base) + "/props") else { return nil }
        var r = URLRequest(url: url); r.timeoutInterval = 8
        if let key { r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        guard let (data, resp) = try? await session.data(for: r), (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data.prefix(2_000_000).count == data.count ? data : Data(data.prefix(2_000_000))
    }

    public func stream(body: Data) -> AsyncThrowingStream<AIChatEvent, Error> {
        AsyncThrowingStream { cont in
            let task = Task {
                do {
                    var req = try request("/chat/completions", method: "POST", body: body)
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    let (bytes, resp) = try await session.bytes(for: req)
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if code != 200 {
                        var text = ""
                        for try await line in bytes.lines { text += line + "\n"; if text.count > 4000 { break } }
                        throw AIChatError.http(code, body: text)
                    }
                    var ended = false
                    for try await line in bytes.lines {
                        for e in try AIChatWire.events(fromLine: line) {
                            if e == .done { ended = true }
                            if case .finish = e { ended = true }
                            cont.yield(e)
                        }
                    }
                    // Поток закончился без [DONE] и причины остановки: соединение оборвано, ответ неполный.
                    if !ended { throw AIChatError.network(L10n.t("ai.chat.error.connectionLost")) }
                    cont.finish()
                } catch let e as AIChatError { cont.finish(throwing: e) }
                catch is CancellationError { cont.finish(throwing: CancellationError()) }
                catch { cont.finish(throwing: mapNetwork(error)) }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }
}

/// Подключение через SSH: curl выполняется на сервере, ключ читается самим сервером из файла. Тело запроса передаётся
/// через stdin SSH-канала (одной строкой base64), поэтому текст диалога не попадает в аргументы процессов сервера.
public final class AISSHTransport: AIChatTransport, @unchecked Sendable {
    private let executor: RemoteExecutor
    private let base: String
    private let keyFile: String?

    public init(executor: RemoteExecutor, baseURL: String, keyFile: String?) {
        self.executor = executor
        base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        self.keyFile = (keyFile?.isEmpty == false) ? keyFile : nil
    }

    private func ready() async -> Bool { let e = executor; return await MainActor.run { e.isReadyForCommands } }

    private var keyHeader: String {
        guard let f = keyFile, RemotePath.isValid(f) else { return "printf ''" }
        return "printf 'Authorization: Bearer %s\\n' \"$(cat \(RemotePath.shell(f)) 2>/dev/null)\""
    }

    public func listModels() async throws -> [String] {
        guard await ready() else { throw AIChatError.notConnected }
        let script = """
        T=$(mktemp) || exit 1; trap 'rm -f "$T"' EXIT
        _c=$(\(keyHeader) | curl -sS -m 10 -H @- -o "$T" -w '%{http_code}' \(ShellQuote.quote(base + "/models")) 2>/dev/null)
        echo "CODE|${_c:-000}"; head -c 262144 "$T"
        """
        do {
            let r = try await executor.exec(script, timeout: 20)
            let text = r.stdoutString
            guard let nl = text.firstIndex(of: "\n") else { throw AIChatError.network(L10n.t("ai.chat.error.noAnswer")) }
            let code = Int(text[text.startIndex..<nl].replacingOccurrences(of: "CODE|", with: "")) ?? 0
            let body = String(text[text.index(after: nl)...])
            if code == 0 { throw AIChatError.network(L10n.t("ai.chat.error.noAnswer")) }
            guard code == 200 else { throw AIChatError.http(code, body: body) }
            return AIChatWire.parseModels(Data(body.utf8))
        } catch let e as AIChatError { throw e } catch is CancellationError { throw CancellationError() } catch {
            throw AIChatError.network(AIRedactor.clean((error as? LocalizedError)?.errorDescription ?? error.localizedDescription, maxLength: 200))
        }
    }

    public func fetchProps() async -> Data? {
        guard await ready() else { return nil }
        let script = """
        T=$(mktemp) || exit 1; trap 'rm -f "$T"' EXIT
        _c=$(\(keyHeader) | curl -sS -m 8 -H @- -o "$T" -w '%{http_code}' \(ShellQuote.quote(AIEndpointPaths.root(base) + "/props")) 2>/dev/null)
        echo "CODE|${_c:-000}"; head -c 2000000 "$T"
        """
        guard let r = try? await executor.exec(script, timeout: 15) else { return nil }
        let text = r.stdoutString
        guard let nl = text.firstIndex(of: "\n"), text[text.startIndex..<nl] == "CODE|200" else { return nil }
        return Data(text[text.index(after: nl)...].utf8)
    }

    public func stream(body: Data) -> AsyncThrowingStream<AIChatEvent, Error> {
        AsyncThrowingStream { cont in
            let box = StreamBox()
            let task = Task {
                do {
                    guard await ready() else { throw AIChatError.notConnected }
                    let script = """
                    umask 077
                    B=$(mktemp) || exit 1; trap 'rm -f "$B"' EXIT
                    read -r L; printf %s "$L" | base64 -d > "$B"
                    \(keyHeader) | curl -sS -N --no-buffer -m 3600 -H @- -H 'Content-Type: application/json' -H 'Accept: text/event-stream' --data-binary @"$B" -w '\\n@@NEXUS_HTTP|%{http_code}\\n' \(ShellQuote.quote(base + "/chat/completions"))
                    """
                    let transport = try await executor.openStream(script)
                    box.set(transport)
                    if Task.isCancelled { transport.close(); throw CancellationError() }
                    try transport.send(body.base64EncodedString())
                    var finished = false, errorBody = "", code = 0, ended = false
                    for await line in transport.lines {
                        if line.hasPrefix("@@NEXUS_HTTP|") { code = Int(line.dropFirst(13)) ?? 0; finished = true; continue }
                        if line.hasPrefix("data:") || line.hasPrefix(":") || line.isEmpty {
                            for e in try AIChatWire.events(fromLine: line) {
                                if e == .done { ended = true }
                                if case .finish = e { ended = true }
                                cont.yield(e)
                            }
                            continue
                        }
                        if errorBody.count < 4000 { errorBody += line + "\n" }
                    }
                    transport.close()
                    if Task.isCancelled { throw CancellationError() }
                    if !finished { throw AIChatError.network(L10n.t("ai.chat.error.connectionLost")) }
                    if code != 200 { throw code == 0 ? AIChatError.network(AIRedactor.clean(errorBody, maxLength: 200)) : AIChatError.http(code, body: errorBody) }
                    if !ended { throw AIChatError.network(L10n.t("ai.chat.error.connectionLost")) }
                    cont.finish()
                } catch let e as AIChatError { cont.finish(throwing: e) }
                catch is CancellationError { cont.finish(throwing: CancellationError()) }
                catch { cont.finish(throwing: AIChatError.network(AIRedactor.clean((error as? LocalizedError)?.errorDescription ?? error.localizedDescription, maxLength: 200))) }
            }
            cont.onTermination = { _ in box.close(); task.cancel() }
        }
    }

    private final class StreamBox: @unchecked Sendable {
        private let lock = NSLock()
        private var t: AgentTransport?
        func set(_ x: AgentTransport) { lock.lock(); t = x; lock.unlock() }
        func close() { lock.lock(); let x = t; lock.unlock(); x?.close() }
    }
}

// MARK: - Генерация одного ответа

public enum AIChatMessageStatus: String, Codable, Sendable { case streaming, complete, partial, failed, cancelled }

public struct AIChatOutcome: Equatable, Sendable {
    public var content: String
    public var reasoning: String
    public var status: AIChatMessageStatus
    public var error: String?
    public var stats: AIChatStats
    public var errorKind: AIChatErrorEntry.Kind? = nil
}

public extension AIChatError {
    var logKind: AIChatErrorEntry.Kind {
        switch self {
        case .network, .notConnected, .loading: return .connection
        case .unauthorized, .notFound, .server, .incompatible: return .api
        case .empty: return .generation
        }
    }
}

public enum AIChatGenerator {
    /// Выполняет запрос и накапливает ответ. Полученные части не теряются при обрыве: статус «partial», текст сохраняется.
    /// `onUpdate` вызывается на каждое изменение текста.
    @MainActor
    public static func run(transport: AIChatTransport, body: Data, onUpdate: (String, String) -> Void) async -> AIChatOutcome {
        var content = "", reasoning = ""
        var stats = AIChatStats()
        var timings: AIChatTimings?
        let started = Date()
        var firstToken: Double?, firstContent: Double?
        var buckets: [Int] = []
        func arrived(_ isContent: Bool) {
            let t = Date().timeIntervalSince(started)
            if firstToken == nil { firstToken = t }
            if isContent, firstContent == nil { firstContent = t }
            let i = min(Int(t / AIChatStats.timelineStep), 4000)
            if buckets.count <= i { buckets.append(contentsOf: [Int](repeating: 0, count: i + 1 - buckets.count)) }
            buckets[i] += 1
        }
        func finalize(_ status: AIChatMessageStatus, _ error: AIChatError?) -> AIChatOutcome {
            stats.seconds = Date().timeIntervalSince(started)
            stats.firstTokenSeconds = firstToken; stats.firstContentSeconds = firstContent; stats.timeline = buckets.isEmpty ? nil : buckets
            if let t = timings {
                stats.promptTokens = stats.promptTokens ?? t.promptTokens
                stats.completionTokens = stats.completionTokens ?? t.predictedTokens
                stats.promptPerSecond = t.promptPerSecond
                stats.generationPerSecond = t.predictedPerSecond
                stats.serverPromptSeconds = t.promptSeconds; stats.cachedTokens = t.cachedTokens
            }
            return AIChatOutcome(content: content, reasoning: reasoning, status: status, error: error?.errorDescription, stats: stats, errorKind: error?.logKind)
        }
        do {
            for try await e in transport.stream(body: body) {
                switch e {
                case .content(let s): arrived(true); content += s; onUpdate(content, reasoning)
                case .reasoning(let s): arrived(false); reasoning += s; onUpdate(content, reasoning)
                case .finish(let f): stats.finishReason = f
                case .usage(let p, let c): stats.promptTokens = p ?? stats.promptTokens; stats.completionTokens = c ?? stats.completionTokens
                case .timings(let t): timings = t
                case .done: break
                }
            }
        } catch is CancellationError {
            return finalize(.cancelled, nil)
        } catch let e as AIChatError {
            return finalize(content.isEmpty && reasoning.isEmpty ? .failed : .partial, e)
        } catch {
            let e = AIChatError.network(AIRedactor.clean(error.localizedDescription, maxLength: 200))
            return finalize(content.isEmpty && reasoning.isEmpty ? .failed : .partial, e)
        }
        if Task.isCancelled { return finalize(.cancelled, nil) }
        if content.isEmpty { return finalize(.failed, .empty) }
        return finalize(.complete, nil)
    }
}
