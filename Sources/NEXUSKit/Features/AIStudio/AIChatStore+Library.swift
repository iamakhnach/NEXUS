import Foundation

/// Документы инструкций, профили поведения, профили параметров, шаблоны, сводки, вложения и журнал ошибок.
/// Все они хранятся в таблице `entities` той же базы, что и история: отдельных хранилищ нет.
extension AIChatStore {
    enum Kind { static let document = "document", profile = "profile", params = "paramprofile", template = "template", summary = "summary", attachment = "attachment", docKind = "dockind", meta = "meta" }

    func loadLibrary() {
        guard let db else { return }
        seedIfNeeded()
        documents = ((try? db.entities(kind: Kind.document, as: AIDocument.self)) ?? []).sorted { $0.createdAt < $1.createdAt }
        profiles = ((try? db.entities(kind: Kind.profile, as: AIBehaviorProfile.self)) ?? []).sorted { ($0.builtin ? 0 : 1, $0.name) < ($1.builtin ? 0 : 1, $1.name) }
        paramProfiles = ((try? db.entities(kind: Kind.params, as: AIParamProfile.self)) ?? []).sorted { ($0.builtin ? 0 : 1, $0.name) < ($1.builtin ? 0 : 1, $1.name) }
        templates = ((try? db.entities(kind: Kind.template, as: AITemplate.self)) ?? []).sorted { ($0.category, $0.title) < ($1.category, $1.title) }
        let custom = (try? db.entities(kind: Kind.docKind, as: AIDocumentKind.self)) ?? []
        documentKinds = AIDocumentKind.builtins + custom
        errorLog = (try? db.entities(kind: "error", as: AIChatErrorEntry.self)) ?? []
    }

    func loadConversationLibrary() {
        guard let db, let id = selectedID else { summaries = []; attachments = []; return }
        summaries = (try? db.entities(kind: Kind.summary, owner: id, as: AISummary.self)) ?? []
        attachments = ((try? db.entities(kind: Kind.attachment, owner: id, as: AIAttachment.self)) ?? []).sorted { $0.createdAt < $1.createdAt }
    }

    private func save<T: Encodable>(_ kind: String, _ id: String, owner: String? = nil, _ v: T) { do { try db?.saveEntity(kind: kind, id: id, owner: owner, v) } catch { storageError = (error as? LocalizedError)?.errorDescription } }

    // MARK: Документы

    public func saveDocument(_ d: AIDocument) {
        var n = d; n.updatedAt = Date()
        save(Kind.document, n.id, n)
        if let i = documents.firstIndex(where: { $0.id == n.id }) { documents[i] = n } else { documents.append(n) }
    }

    @discardableResult
    public func newDocument(kind: String = AIDocumentKind.system, title: String, content: String = "", format: AIDocument.Format = .markdown) -> AIDocument {
        let d = AIDocument(kind: kind, title: title, content: content, format: format)
        saveDocument(d)
        return d
    }

    public func duplicateDocument(_ id: String) -> AIDocument? {
        guard let d = documents.first(where: { $0.id == id }) else { return nil }
        return newDocument(kind: d.kind, title: d.title + " " + L10n.t("ai.chat.copySuffix"), content: d.content, format: d.format)
    }

    /// Удаляет документ и убирает его из профилей, глобального списка и чатов: ссылок «в никуда» не остаётся.
    public func deleteDocument(_ id: String) {
        try? db?.deleteEntity(kind: Kind.document, id: id)
        documents.removeAll { $0.id == id }
        for p in profiles where p.documentIDs.contains(id) { var n = p; n.documentIDs.removeAll { $0 == id }; saveProfile(n) }
        if global.documentIDs.contains(id) { settings.settings.chat.documentIDs.removeAll { $0 == id } }
        for var c in conversations where c.overrides.documents.contains(where: { $0.id == id }) { c.overrides.documents.removeAll { $0.id == id }; update(c) }
    }

    /// Импорт документа из .md/.txt. Возвращает nil и сообщение, если файл не читается как текст.
    @discardableResult
    public func importDocument(from url: URL, kind: String = AIDocumentKind.system) -> AIDocument? {
        guard let data = try? Data(contentsOf: url), data.count <= 2_000_000, let text = String(data: data, encoding: .utf8) else { notice = L10n.t("ai.chat.doc.importFailed"); return nil }
        let ext = url.pathExtension.lowercased()
        return newDocument(kind: kind, title: url.deletingPathExtension().lastPathComponent, content: text, format: ext == "md" || ext == "markdown" ? .markdown : .text)
    }

    public func addDocumentKind(_ title: String) -> AIDocumentKind? {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !documentKinds.contains(where: { $0.title.lowercased() == t.lowercased() }) else { return nil }
        let k = AIDocumentKind(id: "custom-" + UUID().uuidString, title: t)
        save(Kind.docKind, k.id, k)
        documentKinds.append(k)
        return k
    }

    // MARK: Документы чата и глобальные

    public func setChatDocuments(_ refs: [AIDocRef]) { guard var c = selected else { return }; c.overrides.documents = refs; update(c) }
    public func setGlobalDocuments(_ ids: [String]) { settings.settings.chat.documentIDs = ids }

    public static func moved<T>(_ a: [T], from: Int, to: Int) -> [T] {
        guard a.indices.contains(from), to >= 0, to < a.count else { return a }
        var r = a; r.insert(r.remove(at: from), at: to); return r
    }

    // MARK: Профили поведения

    public func saveProfile(_ p: AIBehaviorProfile) {
        save(Kind.profile, p.id, p)
        if let i = profiles.firstIndex(where: { $0.id == p.id }) { profiles[i] = p } else { profiles.append(p) }
    }

    @discardableResult
    public func duplicateProfile(_ id: String) -> AIBehaviorProfile? {
        guard var p = profiles.first(where: { $0.id == id }) else { return nil }
        p.id = UUID().uuidString; p.name += " " + L10n.t("ai.chat.copySuffix"); p.builtin = false
        saveProfile(p)
        return p
    }

    /// Встроенные профили удалить нельзя. Чаты, использовавшие удалённый профиль, сохраняют его инструкции как документы чата — молчаливой потери нет.
    public func deleteProfile(_ id: String) {
        guard let p = profiles.first(where: { $0.id == id }), !p.builtin else { return }
        try? db?.deleteEntity(kind: Kind.profile, id: id)
        profiles.removeAll { $0.id == id }
        for var c in conversations where c.profileID == id {
            for d in p.documentIDs where !c.overrides.documents.contains(where: { $0.id == d }) { c.overrides.documents.append(AIDocRef(id: d)) }
            c.profileID = nil
            update(c)
        }
        if global.defaultProfileID == id { settings.settings.chat.defaultProfileID = nil }
    }

    /// Смена профиля в чате. Документы прежнего профиля не пропадают молча: возвращается список документов, которые перестанут применяться,
    /// и вызывающий решает — оставить их как документы чата (`keepOldDocuments`) или нет.
    @discardableResult
    public func switchProfile(to id: String?, keepOldDocuments: Bool = false) -> [AIDocument] {
        guard var c = selected else { return [] }
        let old = profiles.first { $0.id == c.profileID }
        let newDocs = Set(profiles.first { $0.id == id }?.documentIDs ?? [])
        let lost = (old?.documentIDs ?? []).filter { !newDocs.contains($0) }.compactMap { d in documents.first { $0.id == d } }
        if keepOldDocuments { for d in lost where !c.overrides.documents.contains(where: { $0.id == d.id }) { c.overrides.documents.append(AIDocRef(id: d.id)) } }
        c.profileID = id
        update(c)
        return lost
    }

    /// Смена профиля с вопросом: если документы прежнего профиля перестанут применяться, показывается выбор (оставить в чате / не оставлять / отмена).
    public func requestProfileSwitch(to id: String?) {
        guard let c = selected, c.profileID != id else { return }
        let old = profiles.first { $0.id == c.profileID }
        let newDocs = Set(profiles.first { $0.id == id }?.documentIDs ?? [])
        let lost = (old?.documentIDs ?? []).filter { !newDocs.contains($0) }.compactMap { d in documents.first { $0.id == d } }
        if lost.isEmpty { switchProfile(to: id) } else { pendingProfileSwitch = AIProfileSwitchRequest(target: id, lost: lost) }
    }

    /// `keep`: true — оставить документы прежнего профиля как документы чата, false — не оставлять, nil — отменить смену.
    public func resolveProfileSwitch(keep: Bool?) {
        guard let r = pendingProfileSwitch else { return }
        pendingProfileSwitch = nil
        if let keep { switchProfile(to: r.target, keepOldDocuments: keep) }
    }

    // MARK: Профили параметров

    public func saveParamProfile(_ p: AIParamProfile) {
        save(Kind.params, p.id, p)
        if let i = paramProfiles.firstIndex(where: { $0.id == p.id }) { paramProfiles[i] = p } else { paramProfiles.append(p) }
    }

    @discardableResult
    public func duplicateParamProfile(_ id: String) -> AIParamProfile? {
        guard let p = paramProfiles.first(where: { $0.id == id }) else { return nil }
        let n = AIParamProfile(name: p.name + " " + L10n.t("ai.chat.copySuffix"), params: p.params)
        saveParamProfile(n)
        return n
    }

    public func deleteParamProfile(_ id: String) {
        guard let p = paramProfiles.first(where: { $0.id == id }), !p.builtin else { return }
        try? db?.deleteEntity(kind: Kind.params, id: id)
        paramProfiles.removeAll { $0.id == id }
        if global.paramProfileID == id { settings.settings.chat.paramProfileID = nil }
        for var pr in profiles where pr.paramProfileID == id { pr.paramProfileID = nil; saveProfile(pr) }
        for var c in conversations where c.overrides.paramProfileID == id { c.overrides.paramProfileID = nil; update(c) }
    }

    // MARK: Шаблоны

    public func saveTemplate(_ t: AITemplate) {
        save(Kind.template, t.id, t)
        if let i = templates.firstIndex(where: { $0.id == t.id }) { templates[i] = t } else { templates.append(t) }
        templates.sort { ($0.category, $0.title) < ($1.category, $1.title) }
    }
    /// Вставляет шаблон в поле ввода (подставив значения переменных). Не отправляет сообщение.
    public func insertTemplate(_ t: AITemplate, values: [String: String] = [:]) {
        let text = t.render(values)
        draft.text = draft.text.isEmpty ? text : draft.text + "\n" + text
    }

    public func deleteTemplate(_ id: String) { try? db?.deleteEntity(kind: Kind.template, id: id); templates.removeAll { $0.id == id } }

    // MARK: Сводки

    public func saveSummary(_ s: AISummary) {
        var n = s; n.updatedAt = Date()
        save(Kind.summary, n.id, owner: n.conversationID, n)
        if let i = summaries.firstIndex(where: { $0.id == n.id }) { summaries[i] = n } else { summaries.append(n) }
    }
    public func deleteSummary(_ id: String) { try? db?.deleteEntity(kind: Kind.summary, id: id); summaries.removeAll { $0.id == id } }

    // MARK: Вложения

    public func saveAttachment(_ a: AIAttachment) {
        save(Kind.attachment, a.id, owner: a.conversationID, a)
        if let i = attachments.firstIndex(where: { $0.id == a.id }) { attachments[i] = a } else if a.conversationID == selectedID { attachments.append(a) }
    }
    public func deleteAttachment(_ id: String) {
        try? db?.deleteEntity(kind: Kind.attachment, id: id)
        attachments.removeAll { $0.id == id }
        draft.attachmentIDs.removeAll { $0 == id }
    }

    // MARK: Журнал ошибок

    public func clearErrorLog() { try? db?.deleteEntities(kind: "error"); errorLog = [] }

    // MARK: Встроенные профили и документы

    private func seedIfNeeded() {
        guard let db else { return }
        let flag = (try? db.entities(kind: Kind.meta, as: SeedFlag.self)) ?? []
        guard flag.isEmpty else { return }
        let docs = AIChatSeed.documents
        for d in docs { save(Kind.document, d.id, d) }
        for p in AIChatSeed.profiles { save(Kind.profile, p.id, p) }
        for p in AIChatSeed.paramProfiles { save(Kind.params, p.id, p) }
        for t in AIChatSeed.templates { save(Kind.template, t.id, t) }
        save(Kind.meta, "seed.v1", SeedFlag(version: 1))
    }

    struct SeedFlag: Codable { var version: Int }
}
