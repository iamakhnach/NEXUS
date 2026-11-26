import Foundation
import SQLite3
import NEXUSKit

/// Транспорт с заранее заданным сценарием.
final class ScriptTransport: AIChatTransport, @unchecked Sendable {
    var events: [AIChatEvent]
    var failure: Error?
    var delayNanos: UInt64 = 0
    var models: [String] = []
    var modelsFailure: Error?
    private(set) var bodies: [Data] = []
    init(events: [AIChatEvent] = [], failure: Error? = nil) { self.events = events; self.failure = failure }
    func listModels() async throws -> [String] { if let f = modelsFailure { throw f }; return models }
    func stream(body: Data) -> AsyncThrowingStream<AIChatEvent, Error> {
        bodies.append(body)
        let ev = events, fail = failure, delay = delayNanos
        return AsyncThrowingStream { c in
            let t = Task {
                for e in ev { if delay > 0 { try? await Task.sleep(nanoseconds: delay) }; if Task.isCancelled { c.finish(throwing: CancellationError()); return }; c.yield(e) }
                if let fail { c.finish(throwing: fail) } else { c.finish() }
            }
            c.onTermination = { _ in t.cancel() }
        }
    }
}

/// Поддельный llama-server на локальном порту (настоящий процесс и настоящий HTTP).
final class FakeHTTPServer {
    let port: Int
    let key: String
    private let proc = Process()
    private let dir: URL
    init?(binary: URL, key: String = "k-\(UUID().uuidString.prefix(10))", env: [String: String] = [:]) {
        port = AIFixture.freePort()
        self.key = key
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("fakehttp-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let model = dir.appendingPathComponent("m.gguf"), keyFile = dir.appendingPathComponent("key")
        try? Data("x".utf8).write(to: model); try? Data((key + "\n").utf8).write(to: keyFile)
        proc.executableURL = binary
        proc.arguments = ["-m", model.path, "--host", "127.0.0.1", "--port", String(port), "--api-key-file", keyFile.path]
        proc.standardOutput = FileHandle.nullDevice; proc.standardError = FileHandle.nullDevice
        if !env.isEmpty { proc.environment = ProcessInfo.processInfo.environment.merging(env) { _, n in n } }
        do { try proc.run() } catch { return nil }
        var ok = false
        for _ in 0..<50 {
            let s = socket(AF_INET, SOCK_STREAM, 0)
            var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = in_port_t(port).bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
            let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            close(s)
            if r == 0 { ok = true; break }
            usleep(100_000)
        }
        if !ok { return nil }
    }
    var baseURL: String { "http://127.0.0.1:\(port)/v1" }
    func stop() { proc.terminate(); proc.waitUntilExit(); try? FileManager.default.removeItem(at: dir) }
}

@MainActor
func runAIChatChecks() async {
    print("\n— AI Studio: чат, потоковые ответы, история диалогов —")
    let caps = LlamaCppRuntime().capabilities

    await test("Чат: тело запроса — обычный Chat Completions без инструментов; параметры только поддерживаемые") {
        let turns = [AIChatTurn(role: .system, content: "кратко"), AIChatTurn(role: .user, content: "привет")]
        let data = try AIChatWire.body(model: "m", turns: turns, params: AIChatParams(temperature: 0.3, topP: 0.9, maxTokens: 64), capabilities: caps)
        let j = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        check(j["model"] as? String == "m" && j["stream"] as? Bool == true && j["temperature"] as? Double == 0.3 && j["top_p"] as? Double == 0.9 && j["max_tokens"] as? Int == 64)
        check(j["tools"] == nil && j["functions"] == nil && j["tool_choice"] == nil && j["function_call"] == nil, "никаких инструментов")
        check((j["messages"] as? [[String: String]])?.map { $0["role"]! } == ["system", "user"])
        var limited = caps; limited.topP = false; limited.temperature = false
        let d2 = try JSONSerialization.jsonObject(with: try AIChatWire.body(model: "m", turns: turns, params: AIChatParams(temperature: 0.3, topP: 0.9, maxTokens: 64), capabilities: limited)) as! [String: Any]
        check(d2["top_p"] == nil && d2["temperature"] == nil && d2["max_tokens"] as? Int == 64, "неподдерживаемое не отправляется")
        let d3 = try JSONSerialization.jsonObject(with: try AIChatWire.body(model: "m", turns: turns, params: AIChatParams(), capabilities: caps)) as! [String: Any]
        check(d3["temperature"] == nil && d3["max_tokens"] == nil, "не заданное не отправляется")
    }

    await test("Чат: разбор SSE — текст, рассуждения, usage, timings, [DONE], ошибки; мусор не ломает") {
        try check(try AIChatWire.events(fromLine: "data: {\"choices\":[{\"delta\":{\"content\":\"при\"}}]}") == [.content("при")])
        try check(try AIChatWire.events(fromLine: "data:{\"choices\":[{\"delta\":{\"reasoning_content\":\"думаю\"}}]}") == [.reasoning("думаю")])
        try check(try AIChatWire.events(fromLine: "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}") == [.finish("stop")])
        try check(try AIChatWire.events(fromLine: "data: {\"choices\":[{\"delta\":{\"content\":null}}]}") == [])
        let u = try AIChatWire.events(fromLine: "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":7},\"timings\":{\"prompt_n\":5,\"predicted_n\":7,\"prompt_per_second\":100.5,\"predicted_per_second\":42.0,\"predicted_ms\":166.0}}")
        check(u.contains(.usage(prompt: 5, completion: 7)) && u.contains(.timings(AIChatTimings(promptTokens: 5, predictedTokens: 7, promptPerSecond: 100.5, predictedPerSecond: 42.0, predictedSeconds: 0.166))), "\(u)")
        try check(try AIChatWire.events(fromLine: "data: [DONE]") == [.done] && AIChatWire.parseModels(Data()) == [])
        let e1 = try AIChatWire.events(fromLine: ""), e2 = try AIChatWire.events(fromLine: ": keep-alive"), e3 = try AIChatWire.events(fromLine: "event: ping"), e4 = try AIChatWire.events(fromLine: "data: не json")
        check(e1 == [] && e2 == [] && e3 == [] && e4 == [])
        check(throwsError { _ = try AIChatWire.events(fromLine: "data: {\"error\":{\"code\":500,\"message\":\"boom\"}}") })
        check(AIChatWire.parseModels(Data("{\"data\":[{\"id\":\"a\"},{\"id\":\"b\"}]}".utf8)) == ["a", "b"] && AIChatWire.parseModels(Data("{\"models\":[{\"model\":\"m1\"}]}".utf8)) == ["m1"])
        check(AIChatError.http(401, body: "") == .unauthorized && AIChatError.http(404, body: "") == .notFound)
        check(AIChatError.http(400, body: "{\"error\":{\"message\":\"unsupported parameter\"}}") == .incompatible("unsupported parameter"))
        check(AIChatError.http(503, body: "{\"error\":{\"message\":\"Loading model\"}}") == .loading)
        let leaky = AIChatError.http(500, body: "{\"error\":{\"message\":\"bad Authorization: Bearer abcdefghijklmnop\"}}")
        check(!(leaky.errorDescription ?? "").contains("abcdefghijklmnop"), "секреты не попадают в сообщения об ошибках")
    }

    await test("Генерация: накопление текста, статистика только из ответа сервера, обрывы сохраняют полученное") {
        let ok = ScriptTransport(events: [.reasoning("думаю "), .content("при"), .content("вет"), .finish("stop"), .usage(prompt: 10, completion: 2), .timings(AIChatTimings(promptTokens: 10, predictedTokens: 2, promptPerSecond: 80, predictedPerSecond: 25, predictedSeconds: 0.08)), .done])
        var updates = 0
        let r = await AIChatGenerator.run(transport: ok, body: Data()) { _, _ in updates += 1 }
        check(r.status == .complete && r.content == "привет" && r.reasoning == "думаю " && r.stats.promptTokens == 10 && r.stats.completionTokens == 2 && r.stats.generationPerSecond == 25 && r.stats.promptPerSecond == 80 && r.stats.finishReason == "stop" && updates == 3, "\(r)")
        let noStats = await AIChatGenerator.run(transport: ScriptTransport(events: [.content("x")]), body: Data()) { _, _ in }
        check(noStats.status == .complete && noStats.stats.generationPerSecond == nil && noStats.stats.completionTokens == nil, "скорость не выдумывается")
        let broken = await AIChatGenerator.run(transport: ScriptTransport(events: [.content("часть ответа")], failure: AIChatError.network("обрыв")), body: Data()) { _, _ in }
        check(broken.status == .partial && broken.content == "часть ответа" && broken.error?.contains("обрыв") == true, "\(broken)")
        let failed = await AIChatGenerator.run(transport: ScriptTransport(failure: AIChatError.unauthorized), body: Data()) { _, _ in }
        check(failed.status == .failed && failed.content.isEmpty && failed.error != nil)
        let empty = await AIChatGenerator.run(transport: ScriptTransport(events: [.finish("stop")]), body: Data()) { _, _ in }
        check(empty.status == .failed && empty.error == AIChatError.empty.errorDescription, "пустой ответ — ошибка, а не пустое сообщение")
        let slow = ScriptTransport(events: (0..<200).map { .content("w\($0) ") }); slow.delayNanos = 5_000_000
        let task = Task { @MainActor in await AIChatGenerator.run(transport: slow, body: Data()) { _, _ in } }
        try? await Task.sleep(nanoseconds: 80_000_000)
        task.cancel()
        let cancelled = await task.value
        check(cancelled.status == .cancelled && !cancelled.content.isEmpty && cancelled.content.count < 200 * 4 && cancelled.error == nil, "остановка: \(cancelled.status), \(cancelled.content.count)")
    }

    await test("История: SQLite — диалоги, сообщения, поиск, переименование, удаление, восстановление после закрытия, очистка") {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chatdb-\(UUID().uuidString.prefix(8))/chat.sqlite")
        var db: AIChatDatabase? = try AIChatDatabase(url: url)
        var a = AIConversation(title: "Рецепт борща", serverID: UUID(), endpointID: "ep-1", model: "m1", systemPrompt: "кратко", params: AIChatParams(temperature: 0.5, topP: nil, maxTokens: 100))
        let b = AIConversation(title: "Код на Swift", endpointID: "ep-2", model: "m2", createdAt: Date().addingTimeInterval(-100), updatedAt: Date().addingTimeInterval(-100))
        try db!.save(a); try db!.save(b)
        try db!.save(AIChatMessage(conversationID: a.id, role: .user, content: "Как сварить борщ? 100% вкусно_"))
        var reply = AIChatMessage(conversationID: a.id, role: .assistant, content: "Сначала бульон", reasoning: "план", status: .streaming, model: "m1")
        try db!.save(reply)
        try db!.save(AIChatMessage(conversationID: b.id, role: .user, content: "func main() {}"))
        try check(try db!.conversations().map(\.id) == [a.id, b.id], "новые сверху")
        try check(try db!.conversations(search: "борщ").map(\.id) == [a.id], "поиск по названию и тексту")
        try check(try db!.conversations(search: "func").map(\.id) == [b.id] && (try db!.conversations(search: "ничего")).isEmpty)
        try check(try db!.conversations(search: "100%").map(\.id) == [a.id] && (try db!.conversations(search: "%")).count == 1, "символы шаблона экранируются")
        try check(try db!.conversations(search: "'; DROP TABLE messages; --").isEmpty && (try db!.messages(conversationID: a.id)).count == 2, "SQL-инъекции нет")
        reply.content = "Сначала бульон, потом свёкла"; reply.status = .complete
        reply.stats = AIChatStats(promptTokens: 12, completionTokens: 30, promptPerSecond: 90, generationPerSecond: 21.5, seconds: 1.4, finishReason: "stop")
        try db!.save(reply)
        a.title = "Борщ"; a.updatedAt = Date().addingTimeInterval(5); try db!.save(a)
        db = nil
        // Закрыли «приложение» во время генерации: статус streaming → partial.
        var db2: AIChatDatabase? = try AIChatDatabase(url: url)
        let mid = AIChatMessage(conversationID: b.id, role: .assistant, content: "недо", status: .streaming)
        try db2!.save(mid); db2 = nil
        let db3 = try AIChatDatabase(url: url)
        let msgs = try db3.messages(conversationID: a.id)
        check(msgs.count == 2 && msgs[1].content == "Сначала бульон, потом свёкла" && msgs[1].reasoning == "план" && msgs[1].stats?.generationPerSecond == 21.5 && msgs[1].status == .complete)
        try check(try db3.messages(conversationID: b.id).last?.status == .partial && (try db3.messages(conversationID: b.id).last?.content) == "недо", "полученное не потеряно")
        let c = try db3.conversation(id: a.id)
        check(c?.title == "Борщ" && c?.systemPrompt == "кратко" && c?.params.temperature == 0.5 && c?.params.topP == nil && c?.params.maxTokens == 100 && c?.endpointID == "ep-1")
        try check((try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int ?? 0) & 0o077 == 0, "файл истории доступен только владельцу")
        try db3.deleteMessage(id: msgs[0].id)
        try check(try db3.messages(conversationID: a.id).count == 1)
        try check(try db3.purge(olderThan: Date().addingTimeInterval(-50)) == 1 && (try db3.conversations()).map(\.id) == [a.id], "старый диалог очищен")
        try db3.deleteConversation(id: a.id)
        try check(try db3.conversations().isEmpty && (try db3.messages(conversationID: a.id)).isEmpty)
        let raw = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        check(!raw.contains("Bearer") && !raw.contains("api-key"), "ключей в истории нет")
    }

    await test("Запрос: время до первого токена, шкала прихода фрагментов, статус отменённого и неудачного запроса") {
        let slow = ScriptTransport(events: [.reasoning("думаю "), .content("а"), .content("б"), .content("в"), .finish("stop"), .timings(AIChatTimings(promptTokens: 7, predictedTokens: 3, promptPerSecond: 70, predictedPerSecond: 20, predictedSeconds: 0.15, promptSeconds: 0.1, cachedTokens: 4)), .done])
        slow.delayNanos = 120_000_000
        let r = await AIChatGenerator.run(transport: slow, body: Data()) { _, _ in }
        check(r.status == .complete && (r.stats.firstTokenSeconds ?? 0) >= 0.1 && (r.stats.firstTokenSeconds ?? 9) < 0.5, "TTFT: \(String(describing: r.stats.firstTokenSeconds))")
        check((r.stats.firstContentSeconds ?? 0) > (r.stats.firstTokenSeconds ?? 9), "первый токен ответа позже первого токена рассуждений")
        check(r.stats.timeline?.reduce(0, +) == 4, "шкала: все 4 фрагмента (рассуждение + 3 текста): \(String(describing: r.stats.timeline))")
        check(r.stats.serverPromptSeconds == 0.1 && r.stats.cachedTokens == 4 && r.stats.promptTokens == 7 && r.stats.generationPerSecond == 20, "серверные показатели из timings")
        check((r.stats.seconds ?? 0) >= (r.stats.firstContentSeconds ?? 99), "общее время не меньше времени до первого токена")
        let none = await AIChatGenerator.run(transport: ScriptTransport(failure: AIChatError.unauthorized), body: Data()) { _, _ in }
        check(none.status == .failed && none.stats.firstTokenSeconds == nil && none.stats.timeline == nil && none.stats.seconds != nil, "неудачный запрос без токенов: TTFT недоступен, время запроса есть")
        let part = await AIChatGenerator.run(transport: ScriptTransport(events: [.content("a"), .content("b")], failure: AIChatError.network("обрыв")), body: Data()) { _, _ in }
        check(part.status == .partial && part.stats.firstTokenSeconds != nil && part.stats.timeline?.reduce(0, +) == 2, "прерванный запрос сохраняет измерения")
        let long = ScriptTransport(events: (0..<200).map { .content("w\($0) ") }); long.delayNanos = 8_000_000
        let task = Task { @MainActor in await AIChatGenerator.run(transport: long, body: Data()) { _, _ in } }
        try? await Task.sleep(nanoseconds: 150_000_000); task.cancel()
        let c = await task.value
        check(c.status == .cancelled && c.stats.firstTokenSeconds != nil && (c.stats.timeline?.reduce(0, +) ?? 0) > 3 && c.stats.finishReason == nil, "отменённый: \(c.status)")
    }

    await test("SQLite v2: миграция со старой схемы, технические показатели запроса сохраняются, старые сообщения без них") {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chatdb2-\(UUID().uuidString.prefix(8))/chat.sqlite")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // База прежней версии (схема v1) с сообщением.
        var h: OpaquePointer?
        check(sqlite3_open(url.path, &h) == SQLITE_OK)
        let v1 = """
        CREATE TABLE conversations (id TEXT PRIMARY KEY, title TEXT NOT NULL, server_id TEXT, endpoint_id TEXT, model TEXT NOT NULL DEFAULT '', system_prompt TEXT NOT NULL DEFAULT '', temperature REAL, top_p REAL, max_tokens INTEGER, created_at REAL NOT NULL, updated_at REAL NOT NULL);
        CREATE TABLE messages (id TEXT PRIMARY KEY, conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE, role TEXT NOT NULL, content TEXT NOT NULL DEFAULT '', reasoning TEXT NOT NULL DEFAULT '', status TEXT NOT NULL, error TEXT, model TEXT, prompt_tokens INTEGER, completion_tokens INTEGER, prompt_tps REAL, gen_tps REAL, seconds REAL, finish_reason TEXT, created_at REAL NOT NULL);
        INSERT INTO conversations VALUES ('c1','Старый',NULL,NULL,'m','',NULL,NULL,NULL,1,1);
        INSERT INTO messages VALUES ('m1','c1','assistant','старый ответ','','complete',NULL,'m',10,20,50.5,21.5,2.0,'stop',1);
        INSERT INTO messages VALUES ('m2','c1','assistant','недописано','','streaming',NULL,'m',NULL,NULL,NULL,NULL,NULL,NULL,2);
        PRAGMA user_version = 1;
        """
        check(sqlite3_exec(h, v1, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(h)
        let db = try AIChatDatabase(url: url)
        var msgs = try db.messages(conversationID: "c1")
        check(msgs.count == 2 && msgs[0].content == "старый ответ" && msgs[0].stats?.generationPerSecond == 21.5 && msgs[0].stats?.firstTokenSeconds == nil && msgs[0].stats?.timeline == nil, "старое сообщение цело, технических данных нет")
        check(msgs[1].status == .partial && msgs[1].content == "недописано", "оборванный в прошлый раз ответ не потерян")
        // Новые показатели: полный набор, прерванный и неудачный запрос.
        let full = AIChatMessage(id: "n1", conversationID: "c1", role: .assistant, content: "ответ", status: .complete, model: "m",
                                 stats: AIChatStats(promptTokens: 12, completionTokens: 6, promptPerSecond: 50, generationPerSecond: 48.5, seconds: 1.25, finishReason: "stop", firstTokenSeconds: 0.42, firstContentSeconds: 0.61, serverPromptSeconds: 0.24, cachedTokens: 5, timeline: [0, 3, 4, 2]), createdAt: Date())
        let cancelled = AIChatMessage(id: "n2", conversationID: "c1", role: .assistant, content: "часть", status: .cancelled, stats: AIChatStats(seconds: 0.9, firstTokenSeconds: 0.3, timeline: [1, 5]), createdAt: Date().addingTimeInterval(1))
        let failed = AIChatMessage(id: "n3", conversationID: "c1", role: .assistant, status: .failed, error: "Ошибка сети", stats: AIChatStats(seconds: 0.2), createdAt: Date().addingTimeInterval(2))
        for m in [full, cancelled, failed] { try db.save(m) }
        msgs = try db.messages(conversationID: "c1")
        let f = msgs.first { $0.id == "n1" }?.stats
        check(f?.firstTokenSeconds == 0.42 && f?.firstContentSeconds == 0.61 && f?.serverPromptSeconds == 0.24 && f?.cachedTokens == 5 && f?.timeline == [0, 3, 4, 2] && f?.finishReason == "stop" && f?.generationPerSecond == 48.5, "\(String(describing: f))")
        let c = msgs.first { $0.id == "n2" }
        check(c?.status == .cancelled && c?.content == "часть" && c?.stats?.timeline == [1, 5] && c?.stats?.generationPerSecond == nil, "отменённый сохранён с измерениями")
        let fl = msgs.first { $0.id == "n3" }
        check(fl?.status == .failed && fl?.error == "Ошибка сети" && fl?.stats?.seconds == 0.2 && fl?.stats?.firstTokenSeconds == nil)
        // Повторное открытие: версия 2, ничего не потеряно, повторная миграция безопасна.
        let again = try AIChatDatabase(url: url)
        try check(try again.messages(conversationID: "c1").count == 5 && AIChatDatabase.schemaVersion == 3)
        var h2: OpaquePointer?; sqlite3_open(url.path, &h2)
        var stmt: OpaquePointer?; sqlite3_prepare_v2(h2, "PRAGMA user_version", -1, &stmt, nil); sqlite3_step(stmt)
        check(sqlite3_column_int(stmt, 0) == 3)
        sqlite3_finalize(stmt); sqlite3_close(h2)
    }

    await test("Хранилище чата: несколько независимых диалогов, отправка, остановка, повтор, обрыв, перезапуск приложения") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chatstore-\(UUID().uuidString.prefix(8))")
        let url = dir.appendingPathComponent("chat.sqlite")
        let settings = AIStudioSettingsStore(url: dir.appendingPathComponent("s.json"))
        var store: AIChatStore? = AIChatStore(databaseURL: url, settings: settings)
        let t1 = ScriptTransport(events: [.content("Ответ "), .content("первый"), .finish("stop")])
        let t2 = ScriptTransport(events: [.content("Начало")], failure: AIChatError.network("нет связи"))
        store!.resolver = { _, ep in ep == "e1" ? AIChatBackend(transport: t1, capabilities: caps) : AIChatBackend(transport: t2, capabilities: caps) }
        check(store!.conversations.isEmpty)
        store!.send("без диалога"); check(store!.messages.isEmpty, "без выбранного диалога ничего не отправляется")
        let c1 = store!.newConversation(serverID: nil, endpointID: "e1", model: "m1")
        let c2 = store!.newConversation(serverID: nil, endpointID: "e2", model: "m2")
        check(store!.selectedID == c2.id && store!.conversations.count == 2)
        store!.send("Привет из второго")
        await checkA(await waitUntil(5) { !store!.isGenerating(c2.id) })
        check(store!.messages.map(\.role) == [.user, .assistant] && store!.messages[1].status == .partial && store!.messages[1].content == "Начало" && store!.messages[1].error?.contains("нет связи") == true, "\(store!.messages)")
        check(store!.selected?.title == "Привет из второго")
        store!.selectedID = c1.id
        check(store!.messages.isEmpty, "диалоги независимы")
        store!.send("  ")
        check(store!.messages.isEmpty)
        store!.send("Вопрос первого")
        await checkA(await waitUntil(5) { !store!.isGenerating(c1.id) })
        check(store!.messages.count == 2 && store!.messages[1].status == .complete && store!.messages[1].content == "Ответ первый" && store!.messages[1].stats?.finishReason == "stop")
        // Повтор ответа: история та же, прежний ответ сохраняется как вариант и не перезаписывается.
        t1.events = [.content("Другой ответ")]
        store!.regenerate()
        await checkA(await waitUntil(5) { !store!.isGenerating(c1.id) })
        check(store!.messages.count == 3 && store!.visible.count == 2 && store!.visible[1].content == "Другой ответ" && store!.messages.contains { $0.content == "Ответ первый" })
        // История попадает в запрос, системная инструкция — первой; инструментов нет.
        var conv = store!.selected!; conv.systemPrompt = "Отвечай кратко"; store!.update(conv)
        store!.send("Второй вопрос")
        await checkA(await waitUntil(5) { !store!.isGenerating(c1.id) })
        let sent = try JSONSerialization.jsonObject(with: t1.bodies.last!) as! [String: Any]
        let roles = (sent["messages"] as! [[String: String]]).map { $0["role"]! }
        check(roles == ["system", "user", "assistant", "user"] && sent["tools"] == nil, "\(roles)")
        // Остановка.
        let slow = ScriptTransport(events: (0..<300).map { .content("w\($0) ") }); slow.delayNanos = 10_000_000
        store!.resolver = { _, _ in AIChatBackend(transport: slow, capabilities: caps) }
        store!.send("долго")
        await checkA(await waitUntil(5) { (store!.messages.last?.content.count ?? 0) > 5 })
        store!.stop()
        await checkA(await waitUntil(5) { !store!.isGenerating(c1.id) })
        check(store!.messages.last?.status == .cancelled && !(store!.messages.last?.content.isEmpty ?? true), "остановленный ответ сохраняет полученное")
        // Не настроен endpoint / модель.
        let c3 = store!.newConversation(serverID: nil, endpointID: nil, model: "")
        store!.send("тест"); check(store!.messages.isEmpty && store!.notice != nil && c3.id == store!.selectedID)
        // Перезапуск приложения: всё на месте.
        let count = store!.conversations.count
        store = nil
        let again = AIChatStore(databaseURL: url, settings: settings)
        check(again.conversations.count == count)
        again.selectedID = c1.id
        check(again.messages.count == 7 && again.messages.last?.status == .cancelled && again.messages.first?.content == "Вопрос первого", "\(again.messages.count)")
        again.searchText = "первого"
        check(again.conversations.map(\.id) == [c1.id])
        again.searchText = ""
        again.rename(c1.id, to: "  Мой диалог  ")
        check(again.conversations.first { $0.id == c1.id }?.title == "Мой диалог")
        again.delete(c1.id)
        check(!again.conversations.contains { $0.id == c1.id })
        try? FileManager.default.removeItem(at: dir)
    }

    await test("Markdown: блоки, незакрытый код при потоковой генерации, подсветка без аварий; строки интерфейса на месте") {
        let md = "# Заголовок\n\nАбзац с **жирным** и `кодом`.\n\n- один\n- два\n  продолжение\n\n1. первый\n2. второй\n\n> цитата\n\n---\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n```swift\nlet x = 1\n```\nхвост"
        let b = MarkdownParser.parse(md)
        check(b.count == 9, "\(b.count): \(b)")
        check(b[0] == .heading(1, "Заголовок") && b[1] == .paragraph("Абзац с **жирным** и `кодом`."))
        if case .list(let l) = b[2] { check(l.count == 2 && l[0].marker == "•" && l[1].text == "два\nпродолжение") } else { check(false, "список") }
        if case .list(let l) = b[3] { check(l.map(\.marker) == ["1.", "2."]) } else { check(false, "нумерованный список") }
        check(b[4] == .quote("цитата") && b[5] == .rule && b[6] == .table([["a", "b"], ["1", "2"]], [.left, .left]) && b[7] == .code(language: "swift", text: "let x = 1") && b[8] == .paragraph("хвост"))
        check(MarkdownParser.parse("```python\nprint(1)") == [.code(language: "python", text: "print(1)")], "незакрытый блок кода — это код")
        check(MarkdownParser.parse("") == [] && MarkdownParser.parse("\n\n") == [] && MarkdownParser.parse("#нетпробела") == [.paragraph("#нетпробела")])
        let big = String(repeating: "строка с `кодом` и *курсивом*\n", count: 20_000)
        check(!MarkdownParser.parse(big).isEmpty)
        // Подсветка: не падает на странном вводе и больших данных.
        let pal = BuiltInThemes.matrix.palette
        _ = CodeHighlighter.highlight("", palette: pal)
        _ = CodeHighlighter.highlight("let s = \"не закрыта\n/* и комментарий", palette: pal)
        _ = CodeHighlighter.highlight(String(repeating: "func a() { return 1 } // ok\n", count: 3000), palette: pal)
        _ = CodeHighlighter.highlight("😀 \u{0} # коммент\n'строка'", palette: pal)
        for t in ["chat", "models", "instances", "diagnostics", "settings"] { check(L10n.t("ai.studio.tab.\(t)") != "ai.studio.tab.\(t)", t) }
        for t in ["instances", "configs", "runtimes", "endpoints"] { check(L10n.t("ai.studio.pane.\(t)") != "ai.studio.pane.\(t)", t) }
        for t in ["starting", "stopping", "restarting", "adopting", "checking"] { check(L10n.t("ai.studio.op.\(t)") != "ai.studio.op.\(t)", t) }
    }

    // Настоящий HTTP: потоковый ответ, ошибки, отмена, обрыв.
    let build = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-ai-build")
    try? FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    try? FileManager.default.removeItem(at: build.appendingPathComponent("fake-llama-server"))
    guard AIFixture.compileFake(source: repo.appendingPathComponent("scripts/fake-llama-server.c").path, into: build), let srv = FakeHTTPServer(binary: build.appendingPathComponent("fake-llama-server")) else {
        print("(cc недоступен: проверки HTTP-чата пропущены)"); return
    }
    defer { srv.stop() }

    await test("Прямой HTTP: список моделей, потоковый ответ с timings, ключ обязателен, ошибки понятны") {
        let t = AIDirectTransport(baseURL: srv.baseURL, key: srv.key)
        let models = try await t.listModels()
        check(models == ["gpt-oss-20b"], "\(models)")
        func body(_ text: String, stream: Bool = true) throws -> Data { try AIChatWire.body(model: "m", turns: [AIChatTurn(role: .user, content: text)], params: AIChatParams(), capabilities: caps) }
        let r = await AIChatGenerator.run(transport: t, body: try body("привет")) { _, _ in }
        check(r.status == .complete && r.content.hasPrefix("слово0 слово1") && r.reasoning == "думаю " && r.stats.promptTokens == 12 && r.stats.completionTokens == 6 && r.stats.generationPerSecond == 50 && r.stats.promptPerSecond == 50 && r.stats.finishReason == "stop", "\(r)")
        let wrong = await AIChatGenerator.run(transport: AIDirectTransport(baseURL: srv.baseURL, key: "неверный"), body: try body("привет")) { _, _ in }
        check(wrong.status == .failed && wrong.error == AIChatError.unauthorized.errorDescription, "\(wrong)")
        let nokey = await AIChatGenerator.run(transport: AIDirectTransport(baseURL: srv.baseURL, key: nil), body: try body("привет")) { _, _ in }
        check(nokey.status == .failed && nokey.error == AIChatError.unauthorized.errorDescription)
        do { _ = try await AIDirectTransport(baseURL: srv.baseURL, key: "x").listModels(); check(false) } catch { check((error as? AIChatError) == .unauthorized) }
        let bad = await AIChatGenerator.run(transport: t, body: try body("[[err400]]")) { _, _ in }
        check(bad.status == .failed && bad.error?.contains("top_p") == true, "несовместимые параметры: \(bad)")
        let empty = await AIChatGenerator.run(transport: t, body: try body("[[empty]]")) { _, _ in }
        check(empty.status == .failed && empty.error == AIChatError.empty.errorDescription)
        let cut = await AIChatGenerator.run(transport: t, body: try body("[[cut]]")) { _, _ in }
        check(cut.content.hasPrefix("слово0") && cut.status == .partial && cut.error == AIChatError.network(L10n.t("ai.chat.error.connectionLost")).errorDescription, "обрыв соединения: \(cut)")
        let dead = await AIChatGenerator.run(transport: AIDirectTransport(baseURL: "http://127.0.0.1:1/v1", key: nil), body: try body("x")) { _, _ in }
        check(dead.status == .failed && dead.error?.isEmpty == false && !(dead.error ?? "").contains("Optional"), "API недоступен: \(dead.error ?? "")")
        // Отмена длинного потока: соединение закрывается, полученное остаётся.
        let task = Task { @MainActor in await AIChatGenerator.run(transport: t, body: try! body("[[long]]")) { _, _ in } }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let t0 = Date(); task.cancel()
        let c = await task.value
        check(c.status == .cancelled && c.content.hasPrefix("слово0") && Date().timeIntervalSince(t0) < 2, "отмена: \(c.status) за \(Date().timeIntervalSince(t0)) с")
        // Время до первого токена: сервер задерживает первый фрагмент на 0,4 с; фиксируется реальное измерение клиента.
        let tt = await AIChatGenerator.run(transport: t, body: try body("[[ttft]] привет")) { _, _ in }
        check(tt.status == .complete && (tt.stats.firstTokenSeconds ?? 0) >= 0.35 && (tt.stats.firstTokenSeconds ?? 9) < 3 && (tt.stats.seconds ?? 0) > (tt.stats.firstTokenSeconds ?? 99), "TTFT по HTTP: \(String(describing: tt.stats.firstTokenSeconds))")
        let fast = await AIChatGenerator.run(transport: t, body: try body("привет")) { _, _ in }
        check((fast.stats.firstTokenSeconds ?? 9) < (tt.stats.firstTokenSeconds ?? 0), "без задержки первый токен раньше")
        check(tt.stats.timeline?.reduce(0, +) == 7, "шкала: 6 фрагментов текста + рассуждение")
        check(tt.stats.serverPromptSeconds == 0.24 && tt.stats.cachedTokens == nil, "серверное время промпта из timings; cache_n сервер не прислал — недоступно")
    }
}
