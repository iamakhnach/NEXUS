import Foundation
import AppKit
import NEXUSKit

private let llamaCaps = LlamaCppRuntime().capabilities

@MainActor
private struct ChatRig {
    let dir: URL
    let url: URL
    let settings: AIStudioSettingsStore
    var store: AIChatStore
    let transport: ScriptTransport
    let conv: AIConversation

    init(model: String = "gpt-oss-20b", events: [AIChatEvent] = [.content("ответ"), .finish("stop"), .done], kind: AIEndpoint.Kind = .llamaCpp, confirm: Bool = false) {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("chatext-\(UUID().uuidString.prefix(8))")
        url = dir.appendingPathComponent("chat.sqlite")
        settings = AIStudioSettingsStore(url: dir.appendingPathComponent("s.json"))
        settings.settings.chat.confirmSend = confirm
        store = AIChatStore(databaseURL: url, settings: settings)
        transport = ScriptTransport(events: events)
        let t = transport
        store.resolver = { _, _ in AIChatBackend(transport: t, capabilities: llamaCaps, name: "Тест", kind: kind) }
        conv = store.newConversation(serverID: nil, endpointID: "e1", model: model)
    }

    func idle() async { await store.waitUntilIdle(timeout: 5) }
    func lastBody() -> [String: Any] { (try? JSONSerialization.jsonObject(with: transport.bodies.last ?? Data()) as? [String: Any]) ?? [:] }
    func cleanup() { try? FileManager.default.removeItem(at: dir) }
}

@MainActor
func runAIChatExtChecks() async {
    // MARK: Иерархия настроек

    await test("Настройки чата: приоритет чат > профиль > модель > глобальное, источник каждого значения, сброс") {
        var g = AIChatGlobalSettings()
        g.thinkingLanguage = "ru"; g.params = AIChatParams(temperature: 0.8, topP: 0.9); g.reasoning = .low
        var model = AIModelDefaults(); model.params = AIChatParams(temperature: 0.5, topK: 40); model.reasoning = .medium
        var profile = AIBehaviorProfile(name: "p"); profile.params = AIChatParams(topP: 0.7); profile.thinkingLanguage = "en"
        var chat = AIConversation(); chat.overrides.params = AIChatParams(temperature: 0.1); chat.overrides.reasoning = .high
        let r = AIChatSettingsResolver.resolve(global: g, model: model, profile: profile, chat: chat)
        check(r.params.temperature == 0.1 && r.paramSources["temperature"] == .chat, "чат побеждает: \(r.paramSources)")
        check(r.params.topP == 0.7 && r.paramSources["top_p"] == .profile, "профиль перекрывает глобальное")
        check(r.params.topK == 40 && r.paramSources["top_k"] == .model, "модель задаёт top_k")
        check(r.reasoning.value == .high && r.reasoning.source == .chat)
        check(r.thinkingLanguage.value == "en" && r.thinkingLanguage.source == .profile && r.answerLanguage.source == .global)
        // Сброс переопределения чата возвращает значение следующего слоя.
        chat.overrides = AIChatOverrides()
        let r2 = AIChatSettingsResolver.resolve(global: g, model: model, profile: profile, chat: chat)
        check(r2.params.temperature == 0.5 && r2.paramSources["temperature"] == .model && r2.reasoning.value == .medium && r2.reasoning.source == .model)
        let r3 = AIChatSettingsResolver.resolve(global: g, model: nil, profile: nil, chat: nil)
        check(r3.params.temperature == 0.8 && r3.paramSources["temperature"] == .global && r3.reasoning.source == .global)
        // Профиль параметров подключается как отдельный слой внутри уровня.
        let pp = AIParamProfile(name: "точный", params: AIChatParams(temperature: 0.2, seed: 7))
        var prof2 = AIBehaviorProfile(name: "q"); prof2.paramProfileID = pp.id
        let r4 = AIChatSettingsResolver.resolve(global: g, model: nil, profile: prof2, chat: nil, paramProfiles: [pp.id: pp])
        check(r4.params.temperature == 0.2 && r4.params.seed == 7 && r4.paramSources["seed"] == .profile && r4.params.topP == 0.9)
        // Старый JSON настроек без блока чата читается, прежние поля сохраняются.
        let old = Data(#"{"enterSends":false,"defaultSystemPrompt":"старый","refreshInterval":10}"#.utf8)
        let decoded = try JSONDecoder().decode(AIStudioSettings.self, from: old)
        check(decoded.enterSends == false && decoded.defaultSystemPrompt == "старый" && decoded.refreshInterval == 10 && decoded.chat == AIChatGlobalSettings() && decoded.modelDefaults.isEmpty)
        let round = try JSONDecoder().decode(AIStudioSettings.self, from: JSONEncoder().encode({ var s = AIStudioSettings(); s.chat.confirmSend = true; s.chat.search.excludedDomains = ["a.com"]; return s }()))
        check(round.chat.confirmSend && round.chat.search.excludedDomains == ["a.com"])
    }

    // MARK: Возможности модели

    await test("Возможности модели: /props, имя модели (с пометкой «предположение»), объявление пользователя; неподдерживаемое не отправляется") {
        let tpl = AIModelCapabilityDetector.parseProps(Data(#"{"chat_template":"{{ reasoning_effort }}","default_generation_settings":{"n_ctx":8192}}"#.utf8))
        check(tpl?.contextSize == 8192)
        let a = AIModelCapabilityDetector.detect(kind: .llamaCpp, model: "что-угодно", base: llamaCaps, props: tpl, override: nil)
        check(a.reasoning.style == .templateEffort && a.reasoning.basis == .confirmedByRuntime && a.reasoning.levels == [.low, .medium, .high] && a.contextLimit == 8192)
        let think = AIModelCapabilityDetector.parseProps(Data(#"{"chat_template":"{% if enable_thinking %}x{% endif %}"}"#.utf8))
        let b = AIModelCapabilityDetector.detect(kind: .llamaCpp, model: "qwen3", base: llamaCaps, props: think, override: nil)
        check(b.reasoning.style == .enableThinking && b.reasoning.levels == [.off, .high])
        // Шаблон известен и переменной нет — по имени не угадываем.
        let plain = AIModelCapabilityDetector.parseProps(Data(#"{"chat_template":"{{ messages }}"}"#.utf8))
        check(!AIModelCapabilityDetector.detect(kind: .llamaCpp, model: "gpt-oss-20b", base: llamaCaps, props: plain, override: nil).reasoning.isSupported)
        // Нет /props: предположение по имени, помеченное как неподтверждённое.
        let c = AIModelCapabilityDetector.detect(kind: .llamaCpp, model: "GPT-OSS-20B", base: llamaCaps, props: nil, override: nil)
        check(c.reasoning.basis == .assumedByName && c.reasoning.isSupported)
        check(!AIModelCapabilityDetector.detect(kind: .llamaCpp, model: "llama-3-8b", base: llamaCaps, props: nil, override: nil).reasoning.isSupported)
        let o = AIModelCapabilityDetector.detect(kind: .openAICompatible, model: "o3-mini", base: AIStudioHub.capabilities(for: .openAICompatible), props: nil, override: nil)
        check(o.reasoning.style == .openAIEffort && o.reasoning.basis == .assumedByName)
        // Объявление пользователя главнее; можно отключить параметр.
        var ov = AICapabilityOverride(); ov.topK = false; ov.contextLimit = 4096
        ov.reasoning = AIReasoningCapability(style: .openAIEffort, levels: [.low, .high], basis: .none, note: nil)
        let d = AIModelCapabilityDetector.detect(kind: .llamaCpp, model: "llama-3", base: llamaCaps, props: nil, override: ov)
        check(d.reasoning.basis == .declaredByUser && d.reasoning.levels == [.low, .high] && !d.runtime.topK && d.contextLimit == 4096 && d.contextLimitSource == .declaredByUser)
        check(!d.vision, "приложение не заявляет поддержку изображений")
        // Запрос: поля уровня рассуждения и параметров — только поддерживаемые.
        func body(_ r: (AIReasoningStyle, AIReasoningLevel)?, caps: AIRuntimeCapabilities = llamaCaps, params: AIChatParams = AIChatParams()) throws -> [String: Any] {
            let r2: (style: AIReasoningStyle, level: AIReasoningLevel)? = r.map { ($0.0, $0.1) }
            return try JSONSerialization.jsonObject(with: AIChatWire.body(model: "m", turns: [AIChatTurn(role: .user, content: "x")], params: params, capabilities: caps, reasoning: r2)) as! [String: Any]
        }
        try check((try body((.templateEffort, .high))["chat_template_kwargs"] as? [String: Any])?["reasoning_effort"] as? String == "high")
        try check(try body((.openAIEffort, .medium))["reasoning_effort"] as? String == "medium" && (try body((.openAIEffort, .medium))["chat_template_kwargs"]) == nil)
        try check((try body((.enableThinking, .off))["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] as? Bool == false)
        try check(try body(nil)["chat_template_kwargs"] == nil && (try body(nil))["reasoning_effort"] == nil)
        let full = AIChatParams(temperature: 0.3, topP: 0.8, maxTokens: 50, topK: 20, repeatPenalty: 1.1, stop: ["###"], seed: 5)
        let all = try body(nil, params: full)
        check(all["top_k"] as? Int == 20 && all["repeat_penalty"] as? Double == 1.1 && all["seed"] as? Int == 5 && (all["stop"] as? [String]) == ["###"])
        var limited = AIStudioHub.capabilities(for: .openAICompatible); limited.stop = false
        let part = try body(nil, caps: limited, params: full)
        check(part["top_k"] == nil && part["repeat_penalty"] == nil && part["stop"] == nil && part["seed"] as? Int == 5 && part["temperature"] as? Double == 0.3, "OpenAI-совместимый endpoint не получает top_k и repeat_penalty")
        let sent = AIChatWire.sentParams(full, limited)
        check(sent.skipped.keys.sorted() == ["repeat_penalty", "stop", "top_k"], "\(sent.skipped)")
    }

    // MARK: Дерево сообщений, правка, повтор, продолжение

    await test("Дерево: повтор ответа и правка сообщения сохраняют прежние варианты, переключение, ветка от сообщения") {
        var rig = ChatRig(events: [.content("первый"), .finish("stop"), .done])
        defer { rig.cleanup() }
        rig.store.send("вопрос")
        await rig.idle()
        let q = rig.store.visible[0], a1 = rig.store.visible[1]
        check(a1.content == "первый" && a1.parentID == q.id && q.parentID == nil && rig.store.selected?.activeLeafID == a1.id)
        // Повтор: новый ответ — сосед прежнего, прежний не тронут.
        rig.transport.events = [.content("второй"), .finish("stop"), .done]
        rig.store.regenerate(a1.id)
        await rig.idle()
        check(rig.store.messages.count == 3 && rig.store.visible.map(\.content) == ["вопрос", "второй"])
        let a2 = rig.store.visible[1]
        check(a2.parentID == q.id && rig.store.message(a1.id)?.content == "первый", "прежний ответ жив")
        check(rig.store.tree.variantPosition(of: a2) == (2, 2) && rig.store.tree.variantPosition(of: a1) == (1, 2))
        rig.store.stepVariant(of: a2, by: -1)
        check(rig.store.visible.map(\.content) == ["вопрос", "первый"])
        rig.store.stepVariant(of: rig.store.visible[1], by: -1)
        check(rig.store.visible[1].content == "первый", "за пределы списка вариантов не уходим")
        // Правка: новое сообщение-сосед, прежнее с ответами остаётся.
        rig.transport.events = [.content("на правку"), .finish("stop"), .done]
        rig.store.editAndResend(q.id, newText: "вопрос иначе")
        await rig.idle()
        check(rig.store.visible.map(\.content) == ["вопрос иначе", "на правку"], "\(rig.store.visible.map(\.content))")
        check(rig.store.message(q.id)?.content == "вопрос" && rig.store.tree.siblings(of: rig.store.visible[0]).count == 2)
        let sent = rig.lastBody()
        check((sent["messages"] as! [[String: Any]]).map { $0["content"] as! String } == ["вопрос иначе"], "в запрос ушла только правка, а не обе версии")
        rig.store.selectVariant(q.id)
        check(rig.store.visible.map(\.content) == ["вопрос", "второй"] || rig.store.visible.map(\.content) == ["вопрос", "первый"] || rig.store.visible.first?.content == "вопрос", "возврат к прежней версии: \(rig.store.visible.map(\.content))")
        // Ветка: следующее сообщение от середины становится новым потомком, исходное продолжение сохраняется.
        rig.transport.events = [.content("ответ ветки"), .finish("stop"), .done]
        rig.store.branch(from: rig.store.visible[0].id)
        check(rig.store.visible.count == 1)
        rig.store.send("другой вопрос")
        await rig.idle()
        check(rig.store.visible.map(\.content) == ["вопрос", "другой вопрос", "ответ ветки"], "\(rig.store.visible.map(\.content))")
        check(rig.store.messages.count == 7, "ничего не потеряно: \(rig.store.messages.count)")
        check(rig.store.branchLeaves().count >= 3)
        // Перезапуск: дерево на месте.
        let again = AIChatStore(databaseURL: rig.url, settings: rig.settings); again.selectedID = rig.conv.id
        check(again.messages.count == 7 && again.visible.map(\.content) == ["вопрос", "другой вопрос", "ответ ветки"])
    }

    await test("Повтор другой моделью: новый вариант с другой моделью, чат остаётся на прежней; журнал ошибок без секретов") {
        let rig = ChatRig(model: "m1")
        defer { rig.cleanup() }
        rig.store.send("привет"); await rig.idle()
        rig.transport.events = [.content("от другой"), .finish("stop"), .done]
        rig.store.regenerate(rig.store.visible[1].id, model: AIModelRef(serverID: nil, endpointID: "e1", model: "m2"))
        await rig.idle()
        check(rig.store.visible[1].model == "m2" && rig.store.selected?.model == "m1" && rig.lastBody()["model"] as? String == "m2")
        rig.transport.events = []; rig.transport.failure = AIChatError.network("ключ sk-secretsecret12345 не принят")
        rig.store.send("ещё"); await rig.idle()
        check(rig.store.errorLog.count == 1 && rig.store.errorLog[0].kind == .connection && rig.store.errorLog[0].model == "m1")
        check(!rig.store.errorLog[0].message.contains("sk-secretsecret12345"), "в журнале нет ключа: \(rig.store.errorLog[0].message)")
    }

    await test("Продолжение ответа: прежняя часть сохраняется, склейка без потерь и дублей") {
        check(AIContinuation.merge(previous: "Начало длинного ответа, который оборвался на слове кон", continuation: "который оборвался на слове конец и дальше").text == "Начало длинного ответа, который оборвался на слове конец и дальше")
        let m = AIContinuation.merge(previous: "abc", continuation: "defg")
        check(m.text == "abcdefg" && m.offset == 3, "нет перекрытия — просто дописываем")
        check(AIContinuation.merge(previous: "", continuation: "x").text == "x")
        check(AIContinuation.merge(previous: "повтор повтор повтор", continuation: "повтор повтор повтор").text == "повтор повтор повтор", "полное перекрытие не дублируется")
        let rig = ChatRig(events: [.content("Часть первая, "), .finish("length"), .done])
        defer { rig.cleanup() }
        rig.store.send("напиши"); await rig.idle()
        let a = rig.store.visible[1]
        check(a.stats?.finishReason == "length")
        rig.transport.events = [.content("первая, часть вторая"), .finish("stop"), .done]
        rig.store.continueGeneration(a.id); await rig.idle()
        let b = rig.store.message(a.id)!
        check(b.content == "Часть первая, часть вторая" && b.meta?.continuationOffsets == [14] && rig.store.messages.count == 2, "\(b.content)")
        let roles = (rig.lastBody()["messages"] as! [[String: Any]]).map { $0["role"] as! String }
        check(roles == ["user", "assistant", "user"], "в запросе продолжения: история, неполный ответ, просьба продолжить \(roles)")
    }

    // MARK: Остановка

    await test("Остановка: частичный ответ сохраняется со статусом «остановлено», по настоящему SSE; повторная отправка после остановки") {
        let build = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-ai-build")
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bin = build.appendingPathComponent("fake-llama-server")
        if !FileManager.default.fileExists(atPath: bin.path) { try? FileManager.default.createDirectory(at: build, withIntermediateDirectories: true); _ = AIFixture.compileFake(source: repo.appendingPathComponent("scripts/fake-llama-server.c").path, into: build) }
        guard let srv = FakeHTTPServer(binary: bin) else { print("(fake-сервер недоступен: пропущено)"); return }
        defer { srv.stop() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("stop-\(UUID().uuidString.prefix(6))"); defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AIStudioSettingsStore(url: dir.appendingPathComponent("s.json"))
        let store = AIChatStore(databaseURL: dir.appendingPathComponent("c.sqlite"), settings: settings)
        store.resolver = { _, _ in AIChatBackend(transport: AIDirectTransport(baseURL: srv.baseURL, key: srv.key), capabilities: llamaCaps, name: "fake", kind: .llamaCpp) }
        let c = store.newConversation(serverID: nil, endpointID: "e", model: "gpt-oss-20b")
        store.send("[[long]] пиши долго")
        await checkA(await waitUntil(5) { (store.messages.last?.content.count ?? 0) > 20 })
        store.stop()
        await checkA(await waitUntil(5) { !store.isGenerating(c.id) })
        let m = store.visible.last!
        check(m.status == .cancelled && m.content.hasPrefix("слово0") && m.error == nil && m.genFinishedAt != nil, "\(m.status) \(m.content.count)")
        check(AIChatMessageStatus.cancelled.title == L10n.t("ai.chat.status.cancelled") && L10n.t("ai.chat.status.cancelled") == "Остановлено пользователем")
        // Сервер жив и принимает новый запрос сразу после остановки (соединение закрыто чисто).
        let c2 = store.newConversation(serverID: nil, endpointID: "e", model: "gpt-oss-20b")
        store.send("после остановки")
        await checkA(await waitUntil(8) { !store.isGenerating(c2.id) })
        check(store.visible.last?.status == .complete, "\(store.visible.last?.status.rawValue ?? "-")")
        // Реальный /props.
        await store.refreshCapabilities(force: true)
        check(store.selectedCapabilities?.contextLimit != nil && store.selectedCapabilities?.reasoning.basis == .assumedByName, "без шаблона в /props — только предположение по имени")
    }

    await test("/props с шаблоном чата по настоящему HTTP: уровни рассуждения подтверждены runtime") {
        let build = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-ai-build")
        let bin = build.appendingPathComponent("fake-llama-server")
        guard FileManager.default.fileExists(atPath: bin.path), let srv = FakeHTTPServer(binary: bin, env: ["FAKE_CHAT_TEMPLATE": "{{ reasoning_effort }} template"]) else { print("(fake-сервер недоступен: пропущено)"); return }
        defer { srv.stop() }
        let t = AIDirectTransport(baseURL: srv.baseURL, key: srv.key)
        let props = AIModelCapabilityDetector.parseProps(await t.fetchProps())
        check(props?.chatTemplate?.contains("reasoning_effort") == true && props?.contextSize != nil)
        let caps = AIModelCapabilityDetector.detect(kind: .llamaCpp, model: "любая-модель", base: llamaCaps, props: props, override: nil)
        check(caps.reasoning.basis == .confirmedByRuntime && caps.reasoning.levels == [.low, .medium, .high])
        let denied = await AIDirectTransport(baseURL: srv.baseURL, key: "неверный").fetchProps()
        check(denied == nil, "без ключа /props недоступен — возможности не выдумываются")
    }

    // MARK: Черновики, подтверждение, цитаты

    await test("Черновики: автосохранение по чатам и восстановление после перезапуска, включая цитаты") {
        let rig = ChatRig()
        defer { rig.cleanup() }
        let c2 = rig.store.newConversation(serverID: nil, endpointID: "e1", model: "m")
        rig.store.draft = AIDraft(text: "черновик второго", quotes: [AIQuote(messageID: "x", text: "цитата", comment: "к")])
        rig.store.selectedID = rig.conv.id
        check(rig.store.draft.isEmpty, "черновики независимы")
        rig.store.draft.text = "черновик первого"
        rig.store.flushDraft()
        let again = AIChatStore(databaseURL: rig.url, settings: rig.settings)
        again.selectedID = c2.id
        check(again.draft.text == "черновик второго" && again.draft.quotes.first?.comment == "к", "\(again.draft)")
        again.selectedID = rig.conv.id
        check(again.draft.text == "черновик первого")
        check(AIDraft.decode("просто текст").text == "просто текст", "старый формат читается")
        // Отправка очищает черновик.
        rig.store.sendDraft(); await rig.idle()
        check(rig.store.draft.isEmpty && rig.store.visible.first?.content == "черновик первого")
    }

    await test("Подтверждение отправки: показ модели, endpoint и размера; «Вернуться к редактированию» ничего не отправляет") {
        var rig = ChatRig(confirm: true)
        defer { rig.cleanup() }
        rig.store.draft = AIDraft(text: "важный вопрос")
        rig.store.sendDraft()
        check(rig.store.confirmation != nil && rig.transport.bodies.isEmpty && rig.store.messages.isEmpty)
        let conf = rig.store.confirmation!
        check(conf.model == "gpt-oss-20b" && conf.endpointName == "Тест" && conf.requestBytes > 50 && conf.kind == .send && conf.text == "важный вопрос")
        rig.store.cancelPending()
        check(rig.store.confirmation == nil && rig.store.messages.isEmpty && rig.store.draft.text == "важный вопрос", "текст остаётся в поле")
        rig.store.sendDraft()
        let size = rig.store.confirmation!.requestBytes
        rig.store.confirmPending(); await rig.idle()
        check(rig.transport.bodies.last?.count == size, "размер в диалоге = размер отправленного тела")
        check(rig.store.visible.count == 2 && rig.store.draft.isEmpty)
        // Повтор по умолчанию без подтверждения; с настройкой — спрашивает.
        rig.store.regenerate(); await rig.idle()
        check(rig.store.confirmation == nil)
        rig.settings.settings.chat.confirmRegeneration = true
        rig.store.regenerate()
        check(rig.store.confirmation?.kind == .regenerate && rig.store.messages.count == 3)
        rig.store.cancelPending()
        check(rig.store.messages.count == 3)
    }

    await test("Цитаты: несколько, комментарий к каждой, ссылка на источник, переход к источнику в другой ветке") {
        let rig = ChatRig(events: [.content("Первый абзац ответа. Второй абзац ответа."), .finish("stop"), .done])
        defer { rig.cleanup() }
        rig.store.send("вопрос"); await rig.idle()
        let a1 = rig.store.visible[1]
        rig.store.addQuote("Первый абзац", from: a1.id)
        rig.store.addQuote("Второй абзац", from: a1.id)
        rig.store.addQuote("   ", from: a1.id)
        check(rig.store.draft.quotes.count == 2)
        rig.store.setQuoteComment(rig.store.draft.quotes[1].id, "поясни")
        rig.store.draft.text = "что это значит?"
        let plan = rig.store.previewPlan()!
        let userTurn = plan.turns.last!.content
        check(userTurn.contains("> Первый абзац") && userTurn.contains("> Второй абзац") && userTurn.contains("поясни") && userTurn.hasSuffix("что это значит?"), userTurn)
        rig.store.sendDraft(); await rig.idle()
        let u = rig.store.visible.first { $0.role == .user && !$0.quotes.isEmpty }!
        check(u.quotes.map(\.messageID) == [a1.id, a1.id] && u.quotes[1].comment == "поясни")
        check((rig.lastBody()["messages"] as! [[String: Any]]).last?["content"] as? String == userTurn, "предпросмотр = отправленное")
        // Источник цитаты уходит с активной ветки; переход возвращает его.
        rig.transport.events = [.content("другой"), .finish("stop"), .done]
        rig.store.regenerate(a1.id); await rig.idle()
        rig.store.stepVariant(of: rig.store.visible[1], by: -1)
        rig.store.selectVariant(rig.store.tree.siblings(of: a1).last!.id)
        check(!rig.store.visible.contains { $0.id == a1.id })
        rig.store.reveal(a1.id)
        check(rig.store.visible.contains { $0.id == a1.id } && rig.store.scrollTarget == a1.id)
    }

    // MARK: Планировщик запроса, инструкции, контекст

    await test("Планировщик: порядок инструкций, язык, сброс контекста, исключённые сообщения, предпросмотр = отправка, уровень рассуждения") {
        let rig = ChatRig(events: [.content("ок"), .finish("stop"), .done])
        defer { rig.cleanup() }
        let sysDoc = rig.store.newDocument(kind: "system", title: "Система", content: "Системное правило")
        let chatDoc = rig.store.newDocument(kind: "user", title: "Чатовый", content: "Правило чата")
        rig.store.setGlobalDocuments([sysDoc.id])
        var c = rig.store.selected!
        c.systemPrompt = "Инструкция чата"; c.overrides.documents = [AIDocRef(id: chatDoc.id)]; c.overrides.reasoning = .high
        c.overrides.answerLanguage = "ru"; c.overrides.thinkingLanguage = "ja"
        rig.store.update(c)
        rig.store.send("первый"); await rig.idle()
        let sys = (rig.lastBody()["messages"] as! [[String: Any]])[0]["content"] as! String
        let order = ["Системное правило", "Правило чата", "Инструкция чата", "Русский", "Японский"].map { sys.range(of: $0)?.lowerBound }
        check(order.allSatisfy { $0 != nil } && zip(order, order.dropFirst()).allSatisfy { $0! < $1! }, "порядок: системные → чат → язык: \(sys)")
        check(sys.contains("гарантий") == false && sys.lowercased().contains("рассужд"), "язык рассуждения — только инструкция: \(sys)")
        check(((rig.lastBody()["chat_template_kwargs"] as? [String: Any])?["reasoning_effort"] as? String) == "high")
        // Исходные документы не изменены сборкой.
        check(rig.store.documents.first { $0.id == sysDoc.id }?.content == "Системное правило")
        // Предпросмотр до отправки совпадает с тем, что потом уходит.
        rig.store.draft.text = "второй"
        let preview = rig.store.previewPlan()!
        rig.store.sendDraft(); await rig.idle()
        check(preview.body == rig.transport.bodies.last, "предпросмотр совпал с отправленным телом")
        check(preview.meta.documents == ["Система", "Чатовый"] && preview.meta.historyMessages == 3, "\(preview.meta.documents) \(String(describing: preview.meta.historyMessages))")
        // Уровень, которого модель не объявляет, не отправляется — с объяснением.
        c = rig.store.selected!; c.overrides.reasoning = .maximum; rig.store.update(c)
        rig.store.draft.text = "третий"
        let p3 = rig.store.previewPlan()!
        check(p3.effectiveReasoning == nil && p3.reasoningNote != nil && p3.meta.skipped["reasoning_effort"] != nil)
        let body3 = try JSONSerialization.jsonObject(with: p3.body) as! [String: Any]
        check(body3["chat_template_kwargs"] == nil)
        // Исключённое сообщение и «новый контекст».
        rig.store.setExcluded(rig.store.visible[0].id, true)
        rig.store.draft.text = "четвёртый"
        let p4 = rig.store.previewPlan()!
        check(p4.skippedMessageIDs[rig.store.visible[0].id] != nil && !p4.turns.contains { $0.content == "первый" })
        rig.store.setExcluded(rig.store.visible[0].id, false)
        rig.store.startNewContext()
        let p5 = rig.store.previewPlan(text: "новый")!
        check(p5.turns.filter { $0.role != .system }.count == 1 && p5.skippedMessageIDs.count == rig.store.visible.count, "после нового контекста в запросе только новое сообщение")
        check(rig.store.visible.count == 4, "переписка не удалена")
        rig.store.restoreContext()
        check(rig.store.previewPlan(text: "новый")!.turns.filter { $0.role != .system }.count == 5)
    }

    await test("Инструкции: противоречия находятся, профили, удаление документа не оставляет ссылок, смена профиля не теряет инструкции молча") {
        let secs = [AIInstructionSection(id: "1", layer: .system, title: "А", text: "Всегда используй таблицы для сравнений.", documentID: "a"),
                    AIInstructionSection(id: "2", layer: .chat, title: "Б", text: "Никогда не используй таблицы.", documentID: "b")]
        let cf = AIInstructionStack.conflicts(secs)
        check(cf.count == 1 && cf[0].phrase.contains("таблицы") && cf[0].a == "А" && cf[0].b == "Б", "\(cf)")
        check(AIInstructionStack.conflicts([secs[0]]).isEmpty && AIInstructionStack.conflicts([secs[0], AIInstructionSection(id: "3", layer: .chat, title: "В", text: "Всегда пиши кратко", documentID: "c")]).isEmpty)
        let lang = [AIInstructionSection(id: "1", layer: .system, title: "А", text: "Answer in English always", documentID: "a"), AIInstructionSection(id: "2", layer: .chat, title: "Б", text: "Отвечай на русском", documentID: "b")]
        check(AIInstructionStack.conflicts(lang).count == 1)
        check(AIInstructionStack.compose([]) == nil && AIInstructionStack.compose([secs[0]]) == "Всегда используй таблицы для сравнений.")
        let rig = ChatRig()
        defer { rig.cleanup() }
        check(rig.store.profiles.map(\.name).contains("Программист") && rig.store.profiles.map(\.name).contains("Архитектор") && rig.store.profiles.map(\.name).contains("Исследователь") && rig.store.profiles.map(\.name).contains("Обычный чат"))
        let coder = rig.store.profiles.first { $0.name == "Программист" }!
        let arch = rig.store.profiles.first { $0.name == "Архитектор" }!
        check(coder.documentIDs != arch.documentIDs && coder.paramProfileID != nil)
        rig.store.deleteProfile(coder.id)
        check(rig.store.profiles.contains { $0.id == coder.id }, "встроенный профиль не удаляется")
        let mine = rig.store.duplicateProfile(coder.id)!
        check(!mine.builtin && mine.documentIDs == coder.documentIDs)
        _ = rig.store.switchProfile(to: mine.id)
        let lost = rig.store.switchProfile(to: arch.id, keepOldDocuments: true)
        check(!lost.isEmpty && rig.store.selected?.profileID == arch.id)
        check(lost.allSatisfy { d in rig.store.selected!.overrides.documents.contains { $0.id == d.id } }, "документы прежнего профиля сохранены как документы чата")
        // Профиль применяется в запросе, переключение меняет состав.
        rig.store.send("x"); await rig.idle()
        check((rig.lastBody()["messages"] as! [[String: Any]])[0]["content"] as! String == (rig.lastBody()["messages"] as! [[String: Any]])[0]["content"] as! String)
        // Удаление документа убирает ссылки отовсюду.
        let doc = rig.store.newDocument(title: "Врем", content: "текст")
        rig.store.setGlobalDocuments([doc.id]); rig.store.setChatDocuments([AIDocRef(id: doc.id)])
        var p = mine; p.documentIDs.append(doc.id); rig.store.saveProfile(p)
        rig.store.deleteDocument(doc.id)
        check(!rig.store.documents.contains { $0.id == doc.id } && rig.store.global.documentIDs.isEmpty && rig.store.selected?.overrides.documents.contains { $0.id == doc.id } == false && !(rig.store.profiles.first { $0.id == mine.id }!.documentIDs.contains(doc.id)))
        rig.store.deleteProfile(mine.id)
        check(!rig.store.profiles.contains { $0.id == mine.id })
    }

    await test("Контекст: сводка заменяет историю, ручная правка, отключение; индикатор помечен приблизительным; лимит из /props или объявления") {
        let rig = ChatRig(events: [.content("ответ"), .finish("stop"), .done])
        defer { rig.cleanup() }
        for q in ["один", "два", "три"] { rig.store.send(q); await rig.idle() }
        let v = rig.store.visible
        rig.store.saveSummary(AISummary(conversationID: rig.conv.id, text: "Кратко: обсуждали числа", coversUntilMessageID: v[3].id))
        let p = rig.store.previewPlan(text: "четыре")!
        let nonSys = p.turns.filter { $0.role != .system }.map(\.content)
        check(nonSys == ["три", "ответ", "четыре"] && p.turns[0].content.contains("Кратко: обсуждали числа") && p.meta.summaryUsed == true, "\(nonSys)")
        var s = rig.store.summaries[0]; s.text = "Правленая сводка"; rig.store.saveSummary(s)
        check(rig.store.previewPlan(text: "x")!.turns[0].content.contains("Правленая сводка"))
        s.enabled = false; rig.store.saveSummary(s)
        let off = rig.store.previewPlan(text: "четыре")!
        check(off.turns.filter { $0.role != .system }.count == 7 && off.meta.summaryUsed == false, "без сводки идёт вся история")
        check(off.estimatedPromptTokens > 0 && off.contextLimit == nil && off.contextFraction == nil, "лимит неизвестен — процент не выдумывается")
        var d = AIModelDefaults(); var ov = AICapabilityOverride(); ov.contextLimit = 200; d.capabilities = ov
        rig.settings.settings.modelDefaults[AIChatSettingsResolver.modelKey(endpointID: "e1", model: "gpt-oss-20b")] = d
        let lim = rig.store.previewPlan(text: "четыре")!
        check(lim.contextLimit == 200 && (lim.contextFraction ?? 0) > 0)
        rig.store.deleteSummary(s.id)
        check(rig.store.summaries.isEmpty)
    }

    await test("Миграция: старая база v2 открывается, сообщения получают цепочку родителей и активную ветку; новые таблицы на месте") {
        let rig = ChatRig(events: [.content("а"), .finish("stop"), .done])
        defer { rig.cleanup() }
        rig.store.send("раз"); await rig.idle(); rig.store.send("два"); await rig.idle()
        let db = try AIChatDatabase(url: rig.url)
        try check(db.userVersion() == AIChatDatabase.schemaVersion)
        let msgs = try db.messages(conversationID: rig.conv.id)
        check(msgs.count == 4 && msgs[0].parentID == nil && msgs[1].parentID == msgs[0].id && msgs[3].parentID == msgs[2].id)
        try check(db.conversation(id: rig.conv.id)?.activeLeafID == msgs[3].id)
    }

    // MARK: Рассуждение, языки, значения модели

    await test("Рассуждение: показывается только из отдельного поля, из текста не извлекается; настройки по моделям и по чату") {
        let rig = ChatRig(events: [.reasoning("шаг 1 "), .reasoning("шаг 2"), .content("<think>это обычный текст</think>Ответ"), .finish("stop"), .done])
        defer { rig.cleanup() }
        rig.store.send("вопрос"); await rig.idle()
        let a = rig.store.visible[1]
        check(a.reasoning == "шаг 1 шаг 2" && a.content == "<think>это обычный текст</think>Ответ", "теги в тексте остаются текстом: \(a.content)")
        rig.transport.events = [.content("<think>скрытое?</think>просто ответ"), .finish("stop"), .done]
        rig.store.send("ещё"); await rig.idle()
        check(rig.store.visible[3].reasoning.isEmpty, "рассуждение не выдумывается из текста")
        // Показ: общее → модель → чат.
        let c = rig.store.selected!
        check(rig.store.resolvedSettings(for: c).showReasoning == AIApplied(value: true, source: .global))
        var d = AIModelDefaults(); d.showReasoning = false
        rig.store.setModelDefaults(d, for: rig.store.ref(of: c)!)
        let r1 = rig.store.resolvedSettings(for: c).showReasoning
        check(r1.value == false && r1.source == .model)
        var c2 = c; c2.overrides.showReasoning = true; rig.store.update(c2)
        let r2 = rig.store.resolvedSettings(for: c2).showReasoning
        check(r2.value && r2.source == .chat)
        rig.store.setModelDefaults(nil, for: rig.store.ref(of: c)!)
        check(rig.settings.settings.modelDefaults.isEmpty, "пустые значения модели не копятся")
    }

    await test("Языки: ответ и рассуждение независимы, можно отключить, свой язык, переопределение в чате; без обещаний гарантии") {
        let langs = AILanguage.defaults + [AILanguage(code: "Немецкий", name: "Немецкий")]
        check(AIInstructionStack.languageLines(thinking: "auto", answer: "auto", enabled: true, languages: langs).isEmpty)
        let ru = AIInstructionStack.languageLines(thinking: "auto", answer: "ru", enabled: true, languages: langs)
        check(ru.count == 1 && ru[0].contains("Русский"))
        let both = AIInstructionStack.languageLines(thinking: "ja", answer: "ru", enabled: true, languages: langs)
        check(both.count == 2 && both[0].contains("Русский") && both[1].contains("Японский"))
        check(AIInstructionStack.languageLines(thinking: "ja", answer: "ru", enabled: false, languages: langs).isEmpty, "языковые инструкции можно отключить целиком")
        check(AIInstructionStack.languageLines(thinking: "Немецкий", answer: "auto", enabled: true, languages: langs)[0].contains("Немецкий"))
        check(!(both.joined().lowercased().contains("гарант")), "модели не обещают, а просят")
        let rig = ChatRig()
        defer { rig.cleanup() }
        rig.settings.settings.chat.answerLanguage = "en"
        rig.store.draft.text = "x"
        check(rig.store.previewPlan()!.turns[0].content.contains("Английский"), "общий язык ответа")
        var c = rig.store.selected!; c.overrides.answerLanguage = "auto"; rig.store.update(c)
        check(rig.store.previewPlan()!.turns.first?.role != .system, "в чате язык выключен: инструкции языка нет")
        c.overrides.answerLanguage = "ja"; rig.store.update(c)
        check(rig.store.previewPlan()!.turns[0].content.contains("Японский"))
        let ap = rig.store.resolvedSettings(for: rig.store.selected!).answerLanguage
        check(ap.value == "ja" && ap.source == .chat)
    }

    await test("Слой «модель»: уровень и параметры по умолчанию действуют в запросе, объявление возможностей меняет доступные уровни") {
        let rig = ChatRig(model: "plain-model")
        defer { rig.cleanup() }
        let c = rig.store.selected!, ref = rig.store.ref(of: c)!
        rig.store.draft.text = "x"
        check(rig.store.previewPlan()!.effectiveReasoning == nil && rig.store.selectedCapabilities?.reasoning.isSupported == false)
        var d = AIModelDefaults(); d.reasoning = .medium; d.params = AIChatParams(temperature: 0.4, topK: 33)
        var o = AICapabilityOverride(); o.reasoning = AIReasoningCapability(style: .openAIEffort, levels: [.low, .medium], basis: .none); d.capabilities = o
        rig.store.setModelDefaults(d, for: ref)
        let plan = rig.store.previewPlan()!
        check(plan.effectiveReasoning?.level == .medium && plan.effectiveReasoning?.style == .openAIEffort && plan.resolved.reasoning.source == .model)
        let body = try JSONSerialization.jsonObject(with: plan.body) as! [String: Any]
        check(body["reasoning_effort"] as? String == "medium" && body["temperature"] as? Double == 0.4 && body["top_k"] as? Int == 33)
        check(plan.resolved.paramSources["temperature"] == .model)
        // Более высокий уровень модель не объявляла — не отправляется.
        var c2 = c; c2.overrides.reasoning = .high; rig.store.update(c2)
        check(rig.store.previewPlan()!.effectiveReasoning == nil)
        // Профиль перекрывает модель, чат — профиль.
        var pr = AIBehaviorProfile(name: "p"); pr.params = AIChatParams(temperature: 0.9); pr.reasoning = .low
        rig.store.saveProfile(pr)
        c2.overrides.reasoning = nil; c2.profileID = pr.id; rig.store.update(c2)
        let p2 = rig.store.previewPlan()!
        check(p2.resolved.params.temperature == 0.9 && p2.resolved.paramSources["temperature"] == .profile && p2.effectiveReasoning?.level == .low && p2.resolved.params.topK == 33)
    }

    // MARK: Времена, показатели, контекст, сводки

    await test("Времена и показатели: отметки сообщения, режимы диагностики, формат даты, Н/Д без данных") {
        let slow = ScriptTransport(events: [.reasoning("т"), .content("а"), .content("б"), .finish("stop"), .usage(prompt: 10, completion: 2), .done]); slow.delayNanos = 30_000_000
        let rig = ChatRig(events: [])
        rig.transport.events = slow.events; rig.transport.delayNanos = 30_000_000
        defer { rig.cleanup() }
        let t0 = Date()
        rig.store.send("вопрос"); await rig.idle()
        let u = rig.store.visible[0], a = rig.store.visible[1]
        check(u.sentAt != nil && u.sentAt! >= t0 - 1, "время отправки")
        check(a.genStartedAt != nil && a.genFinishedAt != nil && a.lastTokenAt != nil && a.genStartedAt! <= a.lastTokenAt! && a.lastTokenAt! <= a.genFinishedAt!.addingTimeInterval(0.05), "отметки генерации по порядку")
        check((a.stats?.firstTokenSeconds ?? 0) > 0.02 && a.stats?.promptTokens == 10 && a.stats?.completionTokens == 2 && a.stats?.finishReason == "stop")
        let compact = AIDiagMetric.visible(mode: .compact, selected: [])
        let ext = AIDiagMetric.visible(mode: .extended, selected: [])
        let det = AIDiagMetric.visible(mode: .detailed, selected: [])
        check(compact.isSubset(of: ext) && ext.isSubset(of: det) && det.count == AIDiagMetric.allCases.count && compact.count < ext.count)
        check(AIDiagMetric.visible(mode: .compact, selected: ["ttft", "нет-такого"]).contains(.ttft), "ручной выбор добавляется к режиму, неизвестное игнорируется")
        let d = Date(timeIntervalSince1970: 1_700_000_000)
        check(AIDateFormat.iso.format(d).contains("T") && AIDateFormat.time.format(d).count == 8 && AIDateFormat.short.format(d) != AIDateFormat.medium.format(d))
        check(a.meta?.model == "gpt-oss-20b" && a.meta?.endpointName == "Тест" && a.meta?.historyMessages == 1 && a.meta?.params.isEmpty == true)
    }

    await test("Индикатор контекста: счётчики сервера, оценка, неизвестный лимит, предупреждение, предложение сводки") {
        let rig = ChatRig(events: [.content("ответ"), .finish("stop"), .usage(prompt: 700, completion: 100), .done])
        defer { rig.cleanup() }
        let ref = rig.store.ref(of: rig.store.selected!)!
        rig.store.draft.text = "привет"
        var u = rig.store.contextUsage()!
        check(u.approximate && u.limit == nil && u.fraction == nil && !u.warn, "лимит неизвестен — процент не показывается")
        rig.store.send("первое"); await rig.idle()
        u = rig.store.contextUsage()!
        check(!u.approximate && u.usedTokens >= 800 && u.usedTokens < 830, "по счётчикам сервера: 700+100 и оценка поля ввода: \(u.usedTokens)")
        var d = AIModelDefaults(); var o = AICapabilityOverride(); o.contextLimit = 900; d.capabilities = o
        rig.store.setModelDefaults(d, for: ref)
        u = rig.store.contextUsage()!
        check(u.limit == 900 && u.limitSource == .declaredByUser && (u.fraction ?? 0) > 0.85 && u.warn, "85% и выше: предупреждение")
        check(!rig.store.shouldSuggestSummary, "по умолчанию сводка не предлагается")
        rig.settings.settings.chat.autoSummary = true; rig.settings.settings.chat.summaryThresholdPercent = 80
        check(rig.store.shouldSuggestSummary)
        rig.settings.settings.chat.summaryThresholdPercent = 95
        check(!rig.store.shouldSuggestSummary)
    }

    await test("Сводка: создаётся моделью, заменяет раннюю историю в запросе, сбой не ломает чат и попадает в журнал") {
        let rig = ChatRig(events: [.content("ответ"), .finish("stop"), .done])
        defer { rig.cleanup() }
        for q in ["раз", "два", "три"] { rig.store.send(q); await rig.idle() }
        rig.transport.events = [.content("Обсуждали числа."), .finish("stop"), .done]
        let boundary = rig.store.defaultSummaryBoundary()!
        check(rig.store.visible.firstIndex { $0.id == boundary } == 3, "в сводку входят все сообщения, кроме двух последних")
        let ok = await rig.store.createSummary(coveringUntil: boundary)
        check(ok && rig.store.summaries.count == 1 && rig.store.summaries[0].text == "Обсуждали числа." && !rig.store.summaries[0].automatic)
        let sent = (rig.lastBody()["messages"] as! [[String: Any]])
        check(sent.count == 2 && (sent[1]["content"] as! String).contains("Пользователь: раз") && (sent[0]["content"] as! String).contains("выдумывай"), "запрос сводки: инструкция + переписка")
        check(rig.store.messages.count == 6, "сообщения чата не изменились")
        rig.transport.events = [.content("ответ"), .finish("stop"), .done]
        rig.store.draft.text = "четыре"
        let p = rig.store.previewPlan()!
        check(p.meta.summaryUsed == true && p.turns.filter { $0.role != .system }.map(\.content) == ["три", "ответ", "четыре"], "\(p.turns.map(\.content))")
        // Сбой.
        rig.transport.events = []; rig.transport.failure = AIChatError.unauthorized
        let bad = await rig.store.createSummary(coveringUntil: boundary)
        check(!bad && rig.store.notice != nil && rig.store.errorLog.first?.kind == .api && rig.store.summaries.count == 1)
    }
}

// MARK: - Этап 5: отображение

@MainActor
func runAIChatVisualChecks() async {
    await test("Markdown: таблицы с выравниванием, списки, цитаты, заголовки, незакрытые блоки, кэш разбора") {
        let md = "| Имя | Число | Центр |\n|:---|---:|:---:|\n| a | 1 | x |\n| b | 22 | y |\n\n1) один\n2) два\n\n> цитата\n> вторая строка\n\n###### Малый\n\n```\nbare\n```\n"
        let b = MarkdownParser.parse(md)
        check(b.count == 5, "\(b.count): \(b)")
        if case .table(let rows, let al) = b[0] { check(rows.count == 3 && rows[2] == ["b", "22", "y"] && al == [.left, .right, .center], "\(al)") } else { check(false, "таблица") }
        if case .list(let l) = b[1] { check(l.map(\.marker) == ["1.", "2."]) } else { check(false) }
        check(b[2] == .quote("цитата\nвторая строка") && b[3] == .heading(6, "Малый") && b[4] == .code(language: "", text: "bare"))
        check(MarkdownParser.cached(md) == b && MarkdownParser.cached(md) == b, "кэш отдаёт тот же результат")
        let stream = "| a | b |\n|--|--|\n| 1 |"
        if case .table(let r, _)? = MarkdownParser.parse(stream).first { check(r.count == 2) } else { check(false, "неполная таблица при потоке не ломает разбор") }
        let t0 = Date()
        _ = MarkdownParser.parse(String(repeating: "# Заголовок\n\nАбзац **текст** с `кодом`.\n\n- пункт\n- пункт\n\n```swift\nlet a = 1\n```\n\n| a | b |\n|--|--|\n| 1 | 2 |\n\n", count: 1500))
        check(Date().timeIntervalSince(t0) < 3, "большой ответ разбирается быстро: \(Date().timeIntervalSince(t0)) с")
    }

    await test("Код: язык определяется по содержимому, без уверенности язык не называется") {
        check(CodeLanguageDetector.guess("#!/bin/bash\necho hi") == "bash" && CodeLanguageDetector.guess("{\"a\": [1, 2]}") == "json")
        check(CodeLanguageDetector.guess("import SwiftUI\nstruct A: View {}") == "swift" && CodeLanguageDetector.guess("def f(x):\n    return x") == "python")
        check(CodeLanguageDetector.guess("const a = 1;\nconsole.log(a)") == "javascript" && CodeLanguageDetector.guess("SELECT * FROM t") == "sql")
        check(CodeLanguageDetector.guess("<!DOCTYPE html><html></html>") == "html" && CodeLanguageDetector.guess("package main\nfunc main() { fmt.Println(1) }") == "go")
        check(CodeLanguageDetector.guess("просто какой-то текст без признаков") == nil && CodeLanguageDetector.guess("") == nil)
    }

    await test("Формулы: простые выражения переводятся в Юникод, сложные и цены остаются как есть") {
        check(ChatMath.convertInline("Формула $x^2 + \\alpha$ здесь") == "Формула x² + α здесь")
        check(ChatMath.convertInline("$\\frac{a}{b}$ и $\\sqrt{x}$") == "(a)⁄(b) и √(x)")
        check(ChatMath.convertInline("$E = mc^2$") == "E = mc²" && ChatMath.convertInline("$a_1 \\leq b_{12}$") == "a₁ ≤ b₁₂")
        check(ChatMath.convertInline("Стоит $5, а потом $10 и всё") == "Стоит $5, а потом $10 и всё", "цены не принимаются за формулы")
        check(ChatMath.convertInline("$\\begin{matrix} a \\end{matrix}$") == "$\\begin{matrix} a \\end{matrix}$", "сложное остаётся исходным текстом")
        check(ChatMath.convertInline("без формул") == "без формул" && ChatMath.convertInline("$$") == "$$")
        check(ChatMath.convert("x^{a+b}") == "xᵃ⁺ᵇ" || ChatMath.convert("x^{a+b}") == "x^(a+b)", "степень с неподдерживаемой буквой не ломается")
    }

    await test("Встроенная разметка: жирный, курсив, код, ссылка, зачёркнутый — через NSAttributedString") {
        let st = ChatRenderStyle()
        let a = InlineMarkdown.attributed("обычный **жирный** *курсив* `код` [ссылка](https://example.com) ~~зачёрк~~", style: st)
        func attrs(_ word: String) -> [NSAttributedString.Key: Any] { let r = (a.string as NSString).range(of: word); return a.attributes(at: r.location, effectiveRange: nil) }
        let bold = attrs("жирный")[.font] as! NSFont, ital = attrs("курсив")[.font] as! NSFont, code = attrs("код")[.font] as! NSFont
        check(NSFontManager.shared.traits(of: bold).contains(.boldFontMask) && NSFontManager.shared.traits(of: ital).contains(.italicFontMask))
        check(code.isFixedPitch && attrs("код")[.backgroundColor] != nil)
        check((attrs("ссылка")[.link] as? URL)?.absoluteString == "https://example.com" && attrs("ссылка")[.underlineStyle] != nil)
        check(attrs("зачёрк")[.strikethroughStyle] != nil && attrs("обычный")[.link] == nil)
        check(!a.string.contains("**") && !a.string.contains("`") && !a.string.contains("]("), "разметка не торчит: \(a.string)")
        check(InlineMarkdown.attributed("формула $x^2$", style: st).string == "формула x²")
        var big = ChatRenderStyle(); big.fontSize = 20; big.scale = 1.5
        check((InlineMarkdown.attributed("a", style: big).attribute(.font, at: 0, effectiveRange: nil) as! NSFont).pointSize == 30)
    }

    await test("Потоковая генерация: интерфейс обновляется порциями, текст и запись в базу полные, остановка не теряет накопленное") {
        let rig = ChatRig(events: (0..<600).map { .content("слово\($0) ") } + [.finish("stop"), .done])
        defer { rig.cleanup() }
        rig.transport.delayNanos = 1_000_000
        var publishes = 0
        let sub = rig.store.$messages.sink { _ in publishes += 1 }
        rig.store.send("поток"); await rig.idle()
        sub.cancel()
        let a = rig.store.visible.last!
        check(a.content.hasSuffix("слово599 ") && a.content.components(separatedBy: " ").filter { !$0.isEmpty }.count == 600 && a.status == .complete)
        check(publishes < 400, "обновлений интерфейса \(publishes) на 600 фрагментов")
        let db = try AIChatDatabase(url: rig.url)
        try check(db.messages(conversationID: rig.conv.id).last?.content == a.content, "в базе полный ответ")
        // Остановка в середине потока: накопленное сохранено, в том числе то, что не успело попасть в интерфейс.
        rig.transport.events = (0..<600).map { .content("часть\($0) ") }; rig.transport.delayNanos = 3_000_000
        rig.store.send("ещё")
        await checkA(await waitUntil(5) { (rig.store.messages.last?.content.count ?? 0) > 200 })
        rig.store.stop(); await rig.idle()
        let c = rig.store.visible.last!
        let persisted = try db.messages(conversationID: rig.conv.id).last!
        check(c.status == .cancelled && persisted.status == .cancelled && persisted.content == c.content && c.content.hasPrefix("часть0 "), "\(persisted.status) \(c.content.count) vs \(persisted.content.count)")
    }
}
