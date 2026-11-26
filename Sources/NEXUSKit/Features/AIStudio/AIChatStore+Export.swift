import Foundation

extension AIChatStore {
    public func exportMarkdown(options: AIChatExport.Options = AIChatExport.Options()) -> String? {
        guard let c = selected else { return nil }
        return AIChatExport.markdown(conversation: c, messages: messages, options: options)
    }

    public func exportJSON(options: AIChatExport.Options = AIChatExport.Options()) -> Data? {
        guard let c = selected else { return nil }
        do { return try AIChatExport.json(conversation: c, messages: messages, summaries: summaries, attachments: attachments.filter { $0.conversationID == c.id }, options: options) }
        catch { notice = error.localizedDescription; return nil }
    }

    public func exportStatsCSV() -> String? { selected.map { AIChatExport.statsCSV(conversation: $0, messages: messages) } }
    public func exportStatsJSON() -> Data? { selected.flatMap { try? AIChatExport.statsJSON(conversation: $0, messages: messages) } }

    /// Сохраняет импортированный диалог как новый и выбирает его. Существующие диалоги не затрагиваются.
    @discardableResult
    public func importBundle(_ b: AIChatExport.Bundle) -> Bool {
        guard let db else { notice = L10n.t("ai.chat.import.noStorage"); return false }
        do {
            try db.save(b.conversation)
            for m in b.messages { try db.save(m) }
            for s in b.summaries { try db.saveEntity(kind: Kind.summary, id: s.id, owner: s.conversationID, s) }
        } catch { notice = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription; return false }
        searchText = ""
        reload()
        selectedID = b.conversation.id
        return true
    }

    /// Импорт файла: JSON этого приложения или Markdown с разделами «Пользователь/Ассистент». Ошибка возвращается текстом.
    public func importFile(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return L10n.t("ai.chat.import.unreadable") }
        do {
            let ext = url.pathExtension.lowercased()
            let bundle: AIChatExport.Bundle
            if ext == "json" { bundle = try AIChatExport.importJSON(data) }
            else if ["md", "markdown", "txt"].contains(ext), let text = String(data: data, encoding: .utf8) { bundle = try AIChatExport.importMarkdown(text) }
            else { return L10n.t("ai.chat.import.format") }
            return importBundle(bundle) ? nil : (notice ?? L10n.t("ai.chat.import.corrupt"))
        } catch { return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
    }
}
