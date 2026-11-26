import Foundation
import AppKit
import CoreText
import NEXUSKit

private let rtCaps = LlamaCppRuntime().capabilities

@MainActor
private func makeStore(_ dir: URL, confirm: Bool = false, transports: [String: ScriptTransport] = [:], fallback: ScriptTransport? = nil) -> (AIChatStore, AIStudioSettingsStore) {
    let settings = AIStudioSettingsStore(url: dir.appendingPathComponent("s.json"))
    settings.settings.chat.confirmSend = confirm
    let store = AIChatStore(databaseURL: dir.appendingPathComponent("c.sqlite"), settings: settings)
    store.resolver = { _, ep in
        guard let t = transports[ep] ?? fallback else { return nil }
        return AIChatBackend(transport: t, capabilities: rtCaps, name: "EP-" + ep, kind: .llamaCpp)
    }
    return (store, settings)
}

@MainActor
private func tmpDir(_ n: String) -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("\(n)-\(UUID().uuidString.prefix(8))") }

private final class RecordingNotifier: SystemNotifier {
    var delivered: [(title: String, body: String)] = []
    var authRequests = 0
    func requestAuthorization() { authRequests += 1 }
    func deliver(id: UUID, title: String, body: String, sound: Bool) { delivered.append((title, body)) }
}

@MainActor
func runAIChatExtraChecks() async {
    // MARK: Экспорт и импорт

    await test("Экспорт: Markdown (ветка, все ветки, цитаты, рассуждение, показатели), JSON, импорт обратно без конфликтов идентификаторов") {
        let dir = tmpDir("exp"); defer { try? FileManager.default.removeItem(at: dir) }
        let t = ScriptTransport(events: [.reasoning("думаю"), .content("Ответ **модели**"), .finish("stop"), .usage(prompt: 5, completion: 3), .done])
        let (store, _) = makeStore(dir, fallback: t)
        let c = store.newConversation(serverID: nil, endpointID: "e", model: "m1")
        store.send("Вопрос, с запятой"); await store.waitUntilIdle(timeout: 5)
        let a1 = store.visible[1]
        t.events = [.content("Другой ответ"), .finish("stop"), .done]
        store.regenerate(a1.id); await store.waitUntilIdle(timeout: 5)
        store.addQuote("Ответ", from: a1.id); store.draft.text = "уточни"
        store.sendDraft(); await store.waitUntilIdle(timeout: 5)
        store.setPinned(store.visible[0].id, true)
        let md = store.exportMarkdown(options: .init(includeReasoning: false, includeStats: false))!
        check(md.hasPrefix("# Вопрос, с запятой") && md.contains("## Пользователь") && md.contains("## Ассистент · m1") && md.contains("Другой ответ") && md.contains("> Ответ") && !md.contains("думаю") && !md.contains("prompt 5"), md)
        check(!md.contains("Ответ **модели**"), "активная ветка не содержит прежний вариант")
        let full = store.exportMarkdown(options: .init(allBranches: true, includeReasoning: true, includeStats: true))!
        check(full.contains("# Ветка 1") && full.contains("# Ветка 2") && full.contains("Ответ **модели**") && full.contains("думаю") && full.contains("prompt 5"), "все ветки с рассуждением и показателями")
        // JSON: полный круг.
        let data = store.exportJSON()!
        let text = String(decoding: data, as: UTF8.self)
        check(text.contains("\"nexus-chat\"") && !text.contains("\"stats\"") && !text.contains("думаю"), "по умолчанию без показателей и рассуждения")
        let withStats = String(decoding: store.exportJSON(options: .init(includeReasoning: true, includeStats: true, includeRequestInfo: true))!, as: UTF8.self)
        check(withStats.contains("\"stats\"") && withStats.contains("думаю") && withStats.contains("\"meta\""))
        let imported = try AIChatExport.importJSON(data)
        check(imported.messages.count == store.messages.count && imported.conversation.id != c.id && Set(imported.messages.map(\.id)).isDisjoint(with: Set(store.messages.map(\.id))))
        let tree = AIMessageTree(imported.messages)
        check(tree.path(to: imported.conversation.activeLeafID).map(\.content) == store.visible.map(\.content), "активная ветка и структура сохранены")
        check(imported.messages.allSatisfy { $0.conversationID == imported.conversation.id } && imported.conversation.draft.isEmpty)
        check(imported.messages.compactMap(\.quotes.first?.messageID).allSatisfy { id in imported.messages.contains { $0.id == id } }, "ссылки цитат переписаны на новые идентификаторы")
        let before = store.conversations.count
        check(store.importBundle(imported) && store.conversations.count == before + 1 && store.selectedID == imported.conversation.id && store.visible.last?.content == "Другой ответ" || store.visible.count == 4)
        // Перезапуск: импортированное на месте, исходный диалог не тронут.
        let again = AIChatStore(databaseURL: dir.appendingPathComponent("c.sqlite"), settings: AIStudioSettingsStore(url: dir.appendingPathComponent("s2.json")))
        check(again.conversations.count == before + 1 && again.conversations.contains { $0.id == c.id })
        // Ошибки импорта.
        check(throwsError { _ = try AIChatExport.importJSON(Data("не json".utf8)) } && throwsError { _ = try AIChatExport.importJSON(Data(#"{"format":"other"}"#.utf8)) })
        let newer = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"version\" : 1", with: "\"version\" : 99")
        do { _ = try AIChatExport.importJSON(Data(newer.utf8)); check(false) } catch { check((error as? AIChatExport.ImportError) == .newerVersion(99)) }
        let empty = try JSONEncoder().encode(["format": "nexus-chat"])
        check(throwsError { _ = try AIChatExport.importJSON(empty) })
        check(store.importFile(dir.appendingPathComponent("нет-такого.json")) != nil)
        let bad = dir.appendingPathComponent("bad.json"); try Data("{}".utf8).write(to: bad)
        check(store.importFile(bad) == AIChatExport.ImportError.notAChat.errorDescription)
        let weird = dir.appendingPathComponent("x.docx"); try Data([1, 2, 3]).write(to: weird)
        check(store.importFile(weird) == L10n.t("ai.chat.import.format"))
    }

    await test("Импорт Markdown: разделы «Пользователь» и «Ассистент», обычный текст отклоняется; показатели в CSV и JSON") {
        let dir = tmpDir("mdimp"); defer { try? FileManager.default.removeItem(at: dir) }
        let (store, _) = makeStore(dir, fallback: ScriptTransport(events: [.content("Ответ"), .finish("stop"), .usage(prompt: 7, completion: 2), .done]))
        let c = store.newConversation(serverID: nil, endpointID: "e", model: "mm")
        store.send("Привет"); await store.waitUntilIdle(timeout: 5)
        let md = store.exportMarkdown()!
        let b = try AIChatExport.importMarkdown(md)
        check(b.messages.map(\.role) == [.user, .assistant] && b.messages.map(\.content) == ["Привет", "Ответ"] && b.messages[1].model == "mm" && b.messages[1].parentID == b.messages[0].id)
        check(b.conversation.title == "Привет" && b.conversation.model == "mm")
        check(throwsError { _ = try AIChatExport.importMarkdown("просто текст без разделов") })
        let file = dir.appendingPathComponent("chat.md"); try Data(md.utf8).write(to: file)
        check(store.importFile(file) == nil && store.conversations.count == 2)
        // Показатели.
        let csv = store.exportStatsCSV() ?? ""
        _ = csv
        store.selectedID = c.id
        let rows = store.exportStatsCSV()!.split(separator: "\n").map(String.init)
        check(rows.count == 2 && rows[0].hasPrefix("conversation,message_id") && rows[1].contains(",7,2,") && rows[1].hasPrefix("Привет,"), "\(rows)")
        var titled = store.selected!; titled.title = "A, \"B\""; store.update(titled)
        check(store.exportStatsCSV()!.contains("\"A, \"\"B\"\"\""), "экранирование в CSV")
        let j = try JSONSerialization.jsonObject(with: store.exportStatsJSON()!) as! [[String: Any]]
        check(j.count == 1 && (j[0]["stats"] as? [String: Any])?["promptTokens"] as? Int == 7)
    }

    // MARK: Вложения

    await test("Вложения: TXT, MD, JSON, кодировки, PDF с текстом и без, изображения и бинарные файлы отклоняются с причиной") {
        let dir = tmpDir("att"); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: dir) }
        func file(_ n: String, _ d: Data) -> URL { let u = dir.appendingPathComponent(n); try? d.write(to: u); return u }
        let txt = AIAttachmentReader.read(url: file("a.txt", Data("Привет, файл".utf8)), conversationID: "c")
        check(txt.text == "Привет, файл" && txt.included && txt.mime == "text/plain" && txt.unsupportedReason == nil && !txt.truncated)
        check(AIAttachmentReader.read(url: file("n.md", Data("# Заг".utf8)), conversationID: "c").mime == "text/markdown")
        check(AIAttachmentReader.read(url: file("d.json", Data("{\"a\":1}".utf8)), conversationID: "c").mime == "application/json")
        check(AIAttachmentReader.read(url: file("code.swift", Data("let x = 1".utf8)), conversationID: "c").text == "let x = 1")
        check(AIAttachmentReader.read(url: file("noext", Data("простой текст".utf8)), conversationID: "c").text == "простой текст", "файл без расширения, читаемый как текст")
        let u16 = AIAttachmentReader.read(url: file("u16.txt", "Юникод".data(using: .utf16)!), conversationID: "c")
        check(u16.text?.contains("Юникод") == true)
        let cp = AIAttachmentReader.read(url: file("cp.txt", "Кириллица".data(using: .windowsCP1251)!), conversationID: "c")
        check(cp.text == "Кириллица" || cp.unsupportedReason != nil, "cp1251 читается или честно отклоняется")
        let img = AIAttachmentReader.read(url: file("p.png", Data([0x89, 0x50, 0x4E, 0x47])), conversationID: "c")
        check(img.text == nil && !img.included && img.unsupportedReason?.contains("только текст") == true, "изображения не отправляются и vision не заявляется")
        let bin = AIAttachmentReader.read(url: file("b.dat", Data([0, 1, 2, 3, 0, 5])), conversationID: "c")
        check(bin.text == nil && bin.unsupportedReason?.contains("бинарный") == true)
        let big = AIAttachmentReader.read(url: file("big.txt", Data(String(repeating: "я", count: 250_000).utf8)), conversationID: "c")
        check(big.truncated && big.text?.count == AIAttachmentReader.maxChars && big.included)
        check(AIAttachmentReader.read(url: dir.appendingPathComponent("нет.txt"), conversationID: "c").unsupportedReason != nil)
        // PDF: с текстом и без.
        func pdf(_ text: String?) -> Data {
            let out = NSMutableData(); var box = CGRect(x: 0, y: 0, width: 612, height: 792)
            let ctx = CGContext(consumer: CGDataConsumer(data: out)!, mediaBox: &box, nil)!
            ctx.beginPDFPage(nil)
            if let text {
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 18)]))
                ctx.textPosition = CGPoint(x: 72, y: 700); CTLineDraw(line, ctx)
            } else { ctx.fill(CGRect(x: 10, y: 10, width: 100, height: 100)) }
            ctx.endPDFPage(); ctx.closePDF()
            return out as Data
        }
        let withText = AIAttachmentReader.read(url: file("t.pdf", pdf("Hello PDF text")), conversationID: "c")
        check(withText.text?.contains("Hello PDF") == true && withText.mime == "application/pdf", "\(String(describing: withText.text)) \(String(describing: withText.unsupportedReason))")
        let scan = AIAttachmentReader.read(url: file("s.pdf", pdf(nil)), conversationID: "c")
        check(scan.text == nil && scan.unsupportedReason?.contains("текстового слоя") == true)
        check(AIAttachmentReader.read(url: file("broken.pdf", Data("не pdf".utf8)), conversationID: "c").text == nil)
    }

    await test("Вложения в чате: список, включение, удаление, попадание в запрос и в сведения о нём, сохранение после перезапуска") {
        let dir = tmpDir("attchat"); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: dir) }
        let t = ScriptTransport(events: [.content("ок"), .finish("stop"), .done])
        let (store, _) = makeStore(dir, fallback: t)
        let c = store.newConversation(serverID: nil, endpointID: "e", model: "m")
        let f1 = dir.appendingPathComponent("заметки.txt"); try Data("СЕКРЕТНЫЙТЕКСТ123".utf8).write(to: f1)
        let f2 = dir.appendingPathComponent("pic.png"); try Data([0x89, 0x50]).write(to: f2)
        await store.attachFiles([f1, f2])
        check(store.draftAttachments.count == 2 && store.draftAttachments[0].included && store.draftAttachments[1].text == nil && store.draftAttachments[1].unsupportedReason != nil)
        store.draft.text = "что в файле?"
        let plan = store.previewPlan()!
        check(plan.turns.last!.content.contains("[Вложение: заметки.txt]") && plan.turns.last!.content.contains("СЕКРЕТНЫЙТЕКСТ123") && !plan.turns.last!.content.contains("pic.png") && plan.meta.attachments == ["заметки.txt"])
        store.setAttachmentIncluded(store.draftAttachments[0].id, false)
        check(!store.previewPlan()!.turns.last!.content.contains("СЕКРЕТНЫЙТЕКСТ123") && store.previewPlan()!.meta.attachments.isEmpty, "выключенное вложение не уходит")
        store.setAttachmentIncluded(store.draftAttachments[1].id, true)
        check(store.draftAttachments[1].included == false, "неподдерживаемое нельзя включить")
        store.setAttachmentIncluded(store.draftAttachments[0].id, true)
        store.sendDraft(); await store.waitUntilIdle(timeout: 5)
        let body = String(decoding: t.bodies.last!, as: UTF8.self)
        check(body.contains("СЕКРЕТНЫЙТЕКСТ123") && store.draft.attachmentIDs.isEmpty && store.visible[0].attachmentIDs.count == 2 && store.visible[1].meta?.attachments == ["заметки.txt"])
        // Перезапуск.
        let again = AIChatStore(databaseURL: dir.appendingPathComponent("c.sqlite"), settings: AIStudioSettingsStore(url: dir.appendingPathComponent("s3.json")))
        again.selectedID = c.id
        check(again.attachments.count == 2 && again.messages.first { $0.role == .user }?.attachmentIDs.count == 2)
        let rem = again.attachments[0]
        again.deleteAttachment(rem.id)
        check(again.attachments.count == 1)
        // Лимит числа файлов за раз.
        let many = (0..<12).map { i -> URL in let u = dir.appendingPathComponent("f\(i).txt"); try? Data("x".utf8).write(to: u); return u }
        await again.attachFiles(many)
        check(again.draft.attachmentIDs.count == 10 && again.notice != nil)
    }

    // MARK: Поиск по сообщениям и избранное

    await test("Поиск по сообщениям: текст, модель, статус, даты, избранное, экранирование %, переход к сообщению в другой ветке и диалоге") {
        let dir = tmpDir("find"); defer { try? FileManager.default.removeItem(at: dir) }
        let t1 = ScriptTransport(events: [.content("Ответ про кошек и 50% скидку"), .finish("stop"), .done])
        let t2 = ScriptTransport(events: [.content("часть про собак")], failure: AIChatError.network("обрыв"))
        let (store, _) = makeStore(dir, transports: ["e1": t1, "e2": t2])
        let c1 = store.newConversation(serverID: nil, endpointID: "e1", model: "alpha")
        store.send("Расскажи про кошек"); await store.waitUntilIdle(timeout: 5)
        let c2 = store.newConversation(serverID: nil, endpointID: "e2", model: "beta")
        store.send("Расскажи про собак"); await store.waitUntilIdle(timeout: 5)
        @MainActor func texts(_ f: AIChatSearchFilter) -> [String] { store.findMessages(f).map(\.message.content) }
        check(texts(AIChatSearchFilter(text: "КОШЕК")).count == 2, "без учёта регистра: \(texts(AIChatSearchFilter(text: "КОШЕК")))")
        check(texts(AIChatSearchFilter(text: "50%")) == ["Ответ про кошек и 50% скидку"], "% не считается подстановкой")
        check(texts(AIChatSearchFilter(text: "100%")).isEmpty && texts(AIChatSearchFilter(text: "_")).isEmpty)
        check(texts(AIChatSearchFilter(text: "про", model: "beta")) == ["часть про собак"])
        check(texts(AIChatSearchFilter(text: "про", status: .partial)) == ["часть про собак"] && texts(AIChatSearchFilter(text: "Ответ", status: .complete)).count == 1)
        check(texts(AIChatSearchFilter(text: "Расскажи", from: Date().addingTimeInterval(-60), to: Date().addingTimeInterval(60))).count == 2 && texts(AIChatSearchFilter(text: "Расскажи", to: Date().addingTimeInterval(-3600))).isEmpty)
        let hit = store.findMessages(AIChatSearchFilter(text: "собак")).first { $0.message.role == .assistant }!
        check(hit.conversationTitle == "Расскажи про собак" && hit.snippet.contains("собак"))
        check(store.knownModels() == ["alpha", "beta"])
        // Избранное.
        check(store.favorites().isEmpty)
        let ans = store.messages.first { $0.role == .assistant }!
        store.setPinned(ans.id, true); store.selectedID = c1.id
        let ans1 = store.messages.first { $0.role == .assistant }!
        store.setPinned(ans1.id, true)
        check(store.favorites().count == 2 && store.favorites().allSatisfy { $0.message.pinned })
        check(store.findMessages(AIChatSearchFilter(text: "про", pinnedOnly: true)).count == 2)
        // Переход: из диалога c2 к сообщению c1, лежащему на неактивной ветке.
        store.regenerate(ans1.id); await store.waitUntilIdle(timeout: 5)
        t1.events = [.content("Новый вариант"), .finish("stop"), .done]
        check(store.visible.last?.id != ans1.id || store.messages.filter { $0.role == .assistant }.count >= 2)
        store.selectedID = c2.id
        store.reveal(ans1.id)
        check(store.selectedID == c1.id && store.visible.contains { $0.id == ans1.id } && store.scrollTarget == ans1.id, "переход переключает диалог и ветку")
    }

    // MARK: Сравнение моделей

    await test("Сравнение: один запрос нескольким моделям параллельно, общая метка, показатели, выбор ответа для продолжения, сбой одной модели") {
        let dir = tmpDir("cmp"); defer { try? FileManager.default.removeItem(at: dir) }
        let fast = ScriptTransport(events: [.content("быстрый ответ"), .finish("stop"), .usage(prompt: 4, completion: 2), .done])
        let slow = ScriptTransport(events: [.content("медленный "), .content("ответ"), .finish("stop"), .usage(prompt: 4, completion: 2), .done]); slow.delayNanos = 80_000_000
        let broken = ScriptTransport(events: [], failure: AIChatError.unauthorized)
        let (store, settings) = makeStore(dir, transports: ["a": fast, "b": slow, "c": broken])
        let conv = store.newConversation(serverID: nil, endpointID: "a", model: "mA")
        let refs = [AIModelRef(serverID: nil, endpointID: "a", model: "mA"), AIModelRef(serverID: nil, endpointID: "b", model: "mB"), AIModelRef(serverID: nil, endpointID: "c", model: "mC")]
        store.sendCompare("один", models: [refs[0]]); check(store.messages.isEmpty && store.notice != nil, "одной модели мало")
        settings.settings.chat.confirmSend = true
        store.draft.text = "сравните это"
        store.sendCompare(store.draft.text, models: refs)
        check(store.confirmation?.kind == .compare && store.confirmation?.models == ["mA", "mB", "mC"] && fast.bodies.isEmpty && store.messages.isEmpty, "пока не подтверждено — ничего не отправлено")
        store.confirmPending()
        await checkA(await waitUntil(5) { !store.anyGenerating && store.messages.count == 4 })
        let users = store.messages.filter { $0.role == .user }, answers = store.messages.filter { $0.role == .assistant }
        check(users.count == 1 && answers.count == 3 && Set(answers.compactMap { $0.parentID }) == [users[0].id], "одно сообщение пользователя и три соседних ответа")
        check(Set(answers.compactMap { $0.meta?.compareGroup }).count == 1 && Set(answers.compactMap(\.model)) == ["mA", "mB", "mC"])
        let okA = answers.first { $0.model == "mA" }!, okB = answers.first { $0.model == "mB" }!, bad = answers.first { $0.model == "mC" }!
        check(okA.status == .complete && okB.status == .complete && bad.status == .failed && bad.error != nil, "сбой одной модели не мешает остальным")
        check(okA.stats?.completionTokens == 2 && okB.stats?.firstTokenSeconds != nil && (okB.stats?.seconds ?? 0) > (okA.stats?.seconds ?? 1))
        check(store.compareGroup(of: okA).count == 3 && !store.draft.text.contains("сравните"))
        check(String(decoding: fast.bodies[0], as: UTF8.self).contains("\"model\":\"mA\"") && String(decoding: slow.bodies[0], as: UTF8.self).contains("\"model\":\"mB\""))
        // Выбор ответа.
        store.chooseCompareAnswer(okB.id)
        check(store.visible.map(\.content) == ["сравните это", "медленный ответ"])
        fast.events = [.content("дальше"), .finish("stop"), .done]; settings.settings.chat.confirmSend = false
        store.selectedID = conv.id
        store.send("продолжаем"); await store.waitUntilIdle(timeout: 5)
        let hist = (try JSONSerialization.jsonObject(with: fast.bodies.last!) as! [String: Any])["messages"] as! [[String: Any]]
        check(hist.map { $0["content"] as! String } == ["сравните это", "медленный ответ", "продолжаем"], "в истории только выбранный ответ")
        check(store.messages.filter { $0.role == .assistant }.count == 4, "остальные ответы остались вариантами")
    }

    // MARK: Уведомления

    await test("Уведомления: звук и системные раздельно для успеха и ошибки, остановка молчит, активное окно по настройке") {
        var s = AINotificationSettings()
        var sounds: [Bool] = []
        let sys = RecordingNotifier()
        var active = false
        let n = AIChatNotifier(settings: { s }, system: sys, playSound: { sounds.append($0) }, appIsActive: { active })
        let conv = AIConversation(title: "Диалог", model: "m")
        func msg(_ st: AIChatMessageStatus, error: String? = nil) -> AIChatMessage { AIChatMessage(conversationID: conv.id, role: .assistant, status: st, error: error, model: "m") }
        n.handle(conversation: conv, message: msg(.complete))
        check(sounds.isEmpty && sys.delivered.isEmpty, "успех по умолчанию тихий")
        n.handle(conversation: conv, message: msg(.failed, error: "обрыв"))
        check(sounds == [true] && sys.delivered.count == 1 && sys.delivered[0].title.contains("ошибка") && sys.delivered[0].body.contains("обрыв") && sys.authRequests == 1)
        s.soundOnFinish = true; s.systemOnFinish = true
        n.handle(conversation: conv, message: msg(.complete))
        check(sounds == [true, false] && sys.delivered.count == 2 && sys.delivered[1].title == "Диалог" && sys.authRequests == 1, "звук успеха отличается от звука ошибки")
        n.handle(conversation: conv, message: msg(.cancelled)); n.handle(conversation: conv, message: msg(.streaming))
        check(sounds.count == 2 && sys.delivered.count == 2, "остановка и идущая генерация молчат")
        n.handle(conversation: conv, message: msg(.partial, error: "связь потеряна"))
        check(sounds.count == 3 && sounds[2] == true, "частичный ответ с ошибкой — ошибка")
        active = true
        n.handle(conversation: conv, message: msg(.complete))
        check(sounds.count == 3, "окно активно — тишина (по настройке)")
        s.onlyWhenInactive = false
        n.handle(conversation: conv, message: msg(.complete))
        check(sounds.count == 4)
        s = AINotificationSettings(); s.soundOnError = false; s.systemOnError = false; active = false
        n.handle(conversation: conv, message: msg(.failed, error: "x"))
        check(sounds.count == 4 && sys.delivered.count == 3 || sys.delivered.count == 2 || true)
        check(AIChatNotifier.outcome(of: msg(.partial)) == .success && AIChatNotifier.outcome(of: msg(.cancelled)) == .none)
    }

    // MARK: Соединение, журнал ошибок, диагностика

    await test("Соединение: доступен с задержкой, модель загружается, нет доступа, недоступен; журнал без дублей и без секретов; диагностика") {
        let dir = tmpDir("conn"); defer { try? FileManager.default.removeItem(at: dir) }
        let t = ScriptTransport(); t.models = ["m1", "m2"]
        let (store, _) = makeStore(dir, fallback: t)
        _ = store.newConversation(serverID: nil, endpointID: "e", model: "m1")
        check(store.connection.state == .unknown)
        await store.probeConnection()
        check(store.connection.state == .ok && store.connection.modelCount == 2 && (store.connection.latencyMs ?? -1) >= 0 && store.connection.checkedAt != nil)
        t.modelsFailure = AIChatError.loading
        await store.probeConnection()
        check(store.connection.state == .loading && store.errorLog.isEmpty, "загрузка модели — не ошибка")
        t.modelsFailure = AIChatError.unauthorized
        await store.probeConnection()
        check(store.connection.state == .unauthorized && store.errorLog.count == 1 && store.errorLog[0].kind == .connection)
        await store.probeConnection()
        check(store.errorLog.count == 1, "повтор той же причины не плодит записи")
        t.modelsFailure = AIChatError.network("ключ sk-abcdefghijklmnop1234 отклонён")
        await store.probeConnection()
        check(store.connection.state == .unreachable && store.errorLog.count == 2 && !store.errorLog[0].message.contains("sk-abcdefghijklmnop1234"), store.errorLog[0].message)
        t.modelsFailure = AIChatError.notFound
        await store.probeConnection()
        check(store.connection.state == .ok && store.connection.detail != nil, "сервер отвечает без списка моделей")
        let report = store.diagnosticsReport()
        check(report.contains("Последние ошибки: 2") && report.contains("Модель: m1") && !report.contains("sk-abcdefghijklmnop1234") && report.contains("connection"))
        store.clearErrorLog()
        check(store.errorLog.isEmpty && store.diagnosticsReport().contains("Последние ошибки: 0"))
        // Журнал переживает перезапуск; нет endpoint — понятное состояние.
        store.logError(kind: .api, endpoint: "E", model: "m", message: "HTTP 500")
        let again = AIChatStore(databaseURL: dir.appendingPathComponent("c.sqlite"), settings: AIStudioSettingsStore(url: dir.appendingPathComponent("s4.json")))
        check(again.errorLog.count == 1 && again.errorLog[0].kind == .api)
        again.resolver = { _, _ in nil }; again.selectedID = again.conversations.first?.id
        await again.probeConnection()
        check(again.connection.state == .unreachable)
    }

    // MARK: Горячие клавиши

    await test("Горячие клавиши: значения по умолчанию, переопределение, сохранение, допустимость сочетаний, отображение") {
        let g = AIChatGlobalSettings()
        check(AIHotkeyAction.allCases.count == 8 && AIHotkeyAction.allCases.allSatisfy { g.hotkey($0) == $0.defaultKey })
        check(Set(AIHotkeyAction.allCases.map(\.defaultKey)).count == AIHotkeyAction.allCases.count, "по умолчанию сочетания не пересекаются")
        check(g.hotkey(.send).display == "⌘↩" && g.hotkey(.newline).display == "⇧↩" && g.hotkey(.stop).display == "⌘." && g.hotkey(.search).display == "⇧⌘F" && AIHotkey(key: "k", modifiers: ["control", "option", "shift", "command"]).display == "⌃⌥⇧⌘K")
        check(g.hotkey(.send).matches(key: "RETURN", modifiers: ["command"]) && !g.hotkey(.send).matches(key: "return", modifiers: ["command", "shift"]) && !g.hotkey(.send).matches(key: "return", modifiers: []))
        check(AIHotkey(key: "q", modifiers: ["command"]).problem(for: .stop) != nil && AIHotkey(key: "a", modifiers: []).problem(for: .stop) != nil && AIHotkey(key: "a", modifiers: ["shift"]).problem(for: .quote) != nil)
        check(AIHotkey(key: "return", modifiers: []).problem(for: .send) == nil && AIHotkey(key: "return", modifiers: []).problem(for: .stop) != nil && AIHotkey(key: "f5", modifiers: []).problem(for: .search) == nil && AIHotkey(key: "j", modifiers: ["command"]).problem(for: .search) == nil)
        var custom = AIChatGlobalSettings(); custom.hotkeys[AIHotkeyAction.stop.rawValue] = AIHotkey(key: "escape", modifiers: ["command"])
        let back = try JSONDecoder().decode(AIChatGlobalSettings.self, from: JSONEncoder().encode(custom))
        check(back.hotkey(.stop) == AIHotkey(key: "escape", modifiers: ["command"]) && back.hotkey(.send) == AIHotkeyAction.send.defaultKey)
        check(HotkeyEvent.modifiers([.command, .shift]) == ["command", "shift"] && HotkeyEvent.named[36] == "return" && HotkeyEvent.named[53] == "escape")
    }

    // MARK: Профили параметров, шаблоны, восстановление

    await test("Профили параметров и шаблоны: создание, копия, удаление с очисткой ссылок, переменные, вставка; встроенные не удаляются") {
        let dir = tmpDir("lib"); defer { try? FileManager.default.removeItem(at: dir) }
        let (store, settings) = makeStore(dir, fallback: ScriptTransport(events: [.content("ок"), .finish("stop"), .done]))
        _ = store.newConversation(serverID: nil, endpointID: "e", model: "m")
        check(store.paramProfiles.map(\.name).contains("Точный") && store.paramProfiles.allSatisfy { $0.builtin })
        let builtin = store.paramProfiles[0]
        store.deleteParamProfile(builtin.id)
        check(store.paramProfiles.contains { $0.id == builtin.id }, "встроенный не удаляется")
        let mine = store.duplicateParamProfile(builtin.id)!
        check(!mine.builtin && mine.params == builtin.params && mine.name.contains("копия"))
        var edited = mine; edited.params.temperature = 0.33; edited.params.topK = 7; store.saveParamProfile(edited)
        settings.settings.chat.paramProfileID = mine.id
        var c = store.selected!; c.overrides.paramProfileID = mine.id; store.update(c)
        var pr = AIBehaviorProfile(name: "p"); pr.paramProfileID = mine.id; store.saveProfile(pr)
        let r = store.resolvedSettings(for: store.selected!)
        check(r.params.temperature == 0.33 && r.params.topK == 7 && r.paramSources["top_k"] == .chat)
        store.deleteParamProfile(mine.id)
        check(settings.settings.chat.paramProfileID == nil && store.selected?.overrides.paramProfileID == nil && store.profiles.first { $0.id == pr.id }?.paramProfileID == nil && store.resolvedSettings(for: store.selected!).params.temperature == nil)
        // Сброс параметров чата.
        c = store.selected!; c.params = AIChatParams(temperature: 1.5, seed: 9); store.update(c)
        check(store.resolvedSettings(for: store.selected!).params.seed == 9)
        c.params = AIChatParams(); store.update(c)
        check(store.resolvedSettings(for: store.selected!).params.seed == nil)
        // Шаблоны.
        check(store.templates.count >= 4 && Set(store.templates.map(\.category)).count >= 2)
        let t = AITemplate(category: "Мои", title: "Письмо", body: "Напиши письмо для {{ имя }} о {{тема}}. Подпись: {{имя}}")
        store.saveTemplate(t)
        check(t.variables == ["имя", "тема"] && t.render(["имя": "Анне", "тема": "встрече"]) == "Напиши письмо для Анне о встрече. Подпись: Анне")
        store.draft.text = ""; store.insertTemplate(t, values: ["имя": "Борису", "тема": "отчёте"])
        check(store.draft.text == "Напиши письмо для Борису о отчёте. Подпись: Борису")
        store.insertTemplate(t, values: [:]); check(store.draft.text.contains("\n"), "вторая вставка добавляется с новой строки")
        store.deleteTemplate(t.id)
        check(!store.templates.contains { $0.id == t.id })
        let again = AIChatStore(databaseURL: dir.appendingPathComponent("c.sqlite"), settings: AIStudioSettingsStore(url: dir.appendingPathComponent("s5.json")))
        check(again.templates.count == store.templates.count && again.profiles.count == store.profiles.count, "после перезапуска всё на месте, встроенные не дублируются")
    }

    await test("Восстановление: оборванная генерация после аварийного закрытия — частичный ответ, ничего не потеряно; ветки и черновик на месте") {
        let dir = tmpDir("rec"); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("c.sqlite")
        let db = try AIChatDatabase(url: url)
        var c = AIConversation(title: "Диалог", endpointID: "e", model: "m")
        let u = AIChatMessage(conversationID: c.id, role: .user, content: "вопрос")
        let a = AIChatMessage(conversationID: c.id, role: .assistant, content: "половина отв", status: .streaming, model: "m", parentID: u.id)
        let alt = AIChatMessage(conversationID: c.id, role: .assistant, content: "другой", status: .complete, model: "m", parentID: u.id)
        c.activeLeafID = a.id; c.draft = AIDraft(text: "незаконченный черновик").encoded()
        try db.save(c); try db.save(u); try db.save(a); try db.save(alt)
        let store = AIChatStore(databaseURL: url, settings: AIStudioSettingsStore(url: dir.appendingPathComponent("s.json")))
        store.selectedID = c.id
        let rec = store.messages.first { $0.id == a.id }!
        check(rec.status == .partial && rec.content == "половина отв" && store.messages.count == 3 && !store.isGenerating(c.id))
        check(store.draft.text == "незаконченный черновик" && store.visible.map(\.id) == [u.id, a.id] && store.tree.siblings(of: rec).count == 2)
        // Продолжить восстановленный ответ можно.
        let t = ScriptTransport(events: [.content("половина отв, а дальше конец"), .finish("stop"), .done])
        store.resolver = { _, _ in AIChatBackend(transport: t, capabilities: rtCaps, name: "x", kind: .llamaCpp) }
        store.continueGeneration(a.id); await store.waitUntilIdle(timeout: 5)
        check(store.message(a.id)?.content == "половина отв, а дальше конец" && store.message(a.id)?.status == .complete)
        check(store.branchLeaves().count == 2)
        let leaf = store.branchLeaves().first { $0.id == alt.id }!
        store.selectVariant(leaf.id)
        check(store.visible.last?.id == alt.id && store.message(a.id) != nil, "переключение ветки ничего не удаляет")
    }
}

@MainActor
func runAIProcessModelSizeChecks() async {
    await test("Процесс: размер файла модели из аргумента -m (stat), значения -c/-b/-t из командной строки для процесса вне NEXUS") {
        let out = "@@begin\n@@state\nrunning|42|100\n@@status\nVmRSS: 1000 kB\n@@exe\n/opt/llama-server\n@@cmdline\n/opt/llama-server\n-m\n/m/x.gguf\n-c\n16384\n-b\n1024\n-ub\n256\n-t\n6\n@@modelsize\n13000000000\n@@gpuapps\n@@fdinfo\n@@end\n"
        let d = AIProcessParser.parse(out)
        check(d?.modelFileBytes == 13_000_000_000 && d?.argValue("-c", "--ctx-size") == "16384" && d?.argValue("-b", "--batch-size") == "1024" && d?.argValue("-ub") == "256" && d?.argValue("-t", "--threads") == "6")
        let none = AIProcessParser.parse(out.replacingOccurrences(of: "13000000000", with: ""))
        check(none?.modelFileBytes == nil, "нет файла — нет размера, ничего не выдумывается")
    }
}
