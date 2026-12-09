import Foundation
import CryptoKit

/// Клиент протокола агента: запросы и ответы по `id`, события (`sample`, `export.chunk`…).
/// Транспорт — любой построчный канал: в приложении это SSH-поток, в проверках — канал в памяти.
public actor AgentClient {
    private let transport: AgentTransport
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    private var hello: AgentHello?
    private var helloWaiters: [UUID: CheckedContinuation<AgentHello, Error>] = [:]
    private var finished = false
    private var reader: Task<Void, Never>?
    private var subscribers: [UUID: AsyncStream<AgentEvent>.Continuation] = [:]
    private var exportBuffers: [Int: [Int: String]] = [:]

    public init(transport: AgentTransport) {
        self.transport = transport
        Task { await self.startReading() }
    }

    private func startReading() {
        let lines = transport.lines
        reader = Task { [weak self] in
            for await line in lines {
                guard let self else { return }
                await self.handle(line)
            }
            await self?.streamEnded()
        }
    }

    public var isOpen: Bool { !finished }

    // MARK: Приём

    private func handle(_ line: String) {
        guard !line.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
        if let name = obj["event"] as? String {
            let data = (try? JSONSerialization.data(withJSONObject: obj["data"] ?? [:], options: .fragmentsAllowed)) ?? Data()
            if name == "hello", let h = try? JSONDecoder().decode(AgentHello.self, from: data) {
                hello = h
                helloWaiters.values.forEach { $0.resume(returning: h) }
                helloWaiters.removeAll()
            }
            if name == "export.chunk",
               let o = obj["data"] as? [String: Any], let id = (o["id"] as? NSNumber)?.intValue,
               let seq = (o["seq"] as? NSNumber)?.intValue, let text = o["data"] as? String,
               exportBuffers[id] != nil {
                exportBuffers[id]?[seq] = text      // порции собираются по id запроса
                return
            }
            let ev = AgentEvent(name: name, data: data)
            for c in subscribers.values { c.yield(ev) }
            return
        }
        guard let id = (obj["id"] as? NSNumber)?.intValue, let cont = pending.removeValue(forKey: id) else { return }
        if let err = obj["error"] as? [String: Any] {
            cont.resume(throwing: AgentError.remote(code: err["code"] as? String ?? "error",
                                                    message: err["message"] as? String ?? ""))
        } else if let result = obj["result"],
                  let data = try? JSONSerialization.data(withJSONObject: result, options: .fragmentsAllowed) {
            cont.resume(returning: data)
        } else {
            cont.resume(throwing: AgentError.badResponse("нет result"))
        }
    }

    private func streamEnded() {
        finished = true
        for (_, c) in pending { c.resume(throwing: AgentError.connectionLost) }
        pending.removeAll()
        helloWaiters.values.forEach { $0.resume(throwing: AgentError.connectionLost) }
        helloWaiters.removeAll()
        subscribers.values.forEach { $0.finish() }
        subscribers.removeAll()
    }

    /// Отдельный поток событий для каждого потребителя (подписки не отбирают события друг у друга).
    public func eventStream() -> AsyncStream<AgentEvent> { makeEventStream(id: UUID()) }

    private func makeEventStream(id: UUID) -> AsyncStream<AgentEvent> {
        AsyncStream(bufferingPolicy: .unbounded) { cont in
            if finished { cont.finish(); return }
            subscribers[id] = cont
            cont.onTermination = { [weak self] _ in Task { await self?.removeSubscriber(id) } }
        }
    }

    private func removeSubscriber(_ id: UUID) { subscribers.removeValue(forKey: id)?.finish() }

    // MARK: Запросы

    /// Приветствие агента (версия, протокол). Агент присылает его сам сразу после запуска.
    public func waitForHello(timeout: TimeInterval = 15) async throws -> AgentHello {
        if let hello { return hello }
        if finished { throw AgentError.connectionLost }
        let id = UUID()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<AgentHello, Error>) in
            helloWaiters[id] = cont
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                await self?.expireHello(id)
            }
        }
    }

    private func expireHello(_ id: UUID) {
        if let c = helloWaiters.removeValue(forKey: id) { c.resume(throwing: AgentError.timeout) }
    }

    public func call<R: Decodable>(_ method: String, _ params: (any Encodable)? = nil, as type: R.Type = R.self,
                                   timeout: TimeInterval = 20) async throws -> R {
        let data = try await raw(method, params, timeout: timeout)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do { return try decoder.decode(R.self, from: data) }
        catch { throw AgentError.badResponse("\(method): \(error.localizedDescription)") }
    }

    public func raw(_ method: String, _ params: (any Encodable)? = nil, timeout: TimeInterval = 20) async throws -> Data {
        try await perform(method, params, timeout: timeout, prepare: nil)
    }

    private func perform(_ method: String, _ params: (any Encodable)?, timeout: TimeInterval,
                         prepare: ((Int) -> Void)?) async throws -> Data {
        guard !finished else { throw AgentError.connectionLost }
        let id = nextID
        nextID += 1
        prepare?(id)
        var envelope: [String: Any] = ["id": id, "method": method]
        if let params, let pd = try? JSONEncoder().encode(AnyEncodable(params)),
           let obj = try? JSONSerialization.jsonObject(with: pd) { envelope["params"] = obj }
        guard let body = try? JSONSerialization.data(withJSONObject: envelope),
              let line = String(data: body, encoding: .utf8) else { throw AgentError.badResponse("запрос") }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            pending[id] = cont
            do { try transport.send(line) } catch {
                pending[id] = nil
                cont.resume(throwing: AgentError.connectionLost)
                return
            }
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                await self?.expire(id)
            }
        }
    }

    private func expire(_ id: Int) {
        if let c = pending.removeValue(forKey: id) { c.resume(throwing: AgentError.timeout) }
    }

    public func close() {
        transport.close()
        reader?.cancel()
        if !finished { streamEnded() }
    }

    // MARK: Типизированные вызовы

    public func status() async throws -> AgentStatus { try await call("status") }
    public func info() async throws -> SystemInfo { try await call("info") }
    public func getConfig() async throws -> AgentConfig { try await call("config.get") }

    public func setConfig(_ c: AgentConfig) async throws -> AgentConfig {
        guard c.isValid else { throw AgentError.invalidConfig }
        return try await call("config.set", c)
    }

    public func snapshot() async throws -> AgentSampleEvent {
        struct R: Decodable { var ts: Int64; var snapshot: MetricSnapshot }
        let r: R = try await call("snapshot")
        return AgentSampleEvent(ts: r.ts, snapshot: r.snapshot)
    }

    public func metrics() async throws -> [AgentMetricInfo] { try await call("metrics") }

    public func history(metric: String, label: String = "", from: Date, to: Date, maxPoints: Int = 300) async throws -> AgentHistory {
        struct P: Encodable { var metric: String; var label: String; var fromMs: Int64; var toMs: Int64; var maxPoints: Int }
        return try await call("history", P(metric: metric, label: label, fromMs: Int64(from.timeIntervalSince1970 * 1000),
                                           toMs: Int64(to.timeIntervalSince1970 * 1000), maxPoints: maxPoints))
    }

    public func batch(tier: String, after: AgentCursor, limit: Int = 5000) async throws -> AgentBatch {
        struct P: Encodable { var tier: String; var after: AgentCursor; var limit: Int }
        return try await call("history.batch", P(tier: tier, after: after, limit: limit))
    }

    public func prune() async throws { _ = try await raw("prune") }

    /// Подписка на новые снимки. Поток завершается при потере связи.
    public func subscribe(intervalMs: Int = 1000) async throws -> AsyncStream<AgentSampleEvent> {
        struct P: Encodable { var intervalMs: Int }
        // Получатель событий заводится до отправки запроса: пока вызывающий ждёт ответ,
        // актор уже разбирает следующие строки, и снимки вплотную за ответом иначе терялись бы.
        let subscriber = UUID()
        let source = makeEventStream(id: subscriber)
        do { _ = try await raw("subscribe", P(intervalMs: intervalMs)) }
        catch { removeSubscriber(subscriber); throw error }
        return AsyncStream { continuation in
            let task = Task {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                struct E: Decodable { var ts: Int64; var snapshot: MetricSnapshot }
                for await ev in source where ev.name == "sample" {
                    if let e = try? decoder.decode(E.self, from: ev.data) {
                        continuation.yield(AgentSampleEvent(ts: e.ts, snapshot: e.snapshot))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Выгрузка ряда в CSV или JSON: порции приходят событиями (по id запроса) и собираются в одну строку.
    public func export(format: String, metric: String, label: String = "", from: Date, to: Date) async throws -> String {
        struct P: Encodable { var format: String; var metric: String; var label: String; var fromMs: Int64; var toMs: Int64 }
        var requestID = 0
        let params = P(format: format, metric: metric, label: label,
                       fromMs: Int64(from.timeIntervalSince1970 * 1000), toMs: Int64(to.timeIntervalSince1970 * 1000))
        defer { exportBuffers[requestID] = nil }
        let data = try await perform("export", params, timeout: 120) { id in
            requestID = id
            self.exportBuffers[id] = [:]
        }
        _ = try? JSONDecoder().decode(AgentExportResult.self, from: data)
        // Порции и ответ идут по одному каналу по порядку: к моменту ответа все порции уже собраны.
        return (exportBuffers[requestID] ?? [:]).sorted { $0.key < $1.key }.map(\.value).joined()
    }
}

private struct AnyEncodable: Encodable {
    let value: any Encodable
    init(_ v: any Encodable) { value = v }
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}
