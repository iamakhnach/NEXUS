import Foundation

extension AIChatStore {
    /// Читает файлы (в фоне) и добавляет их во вложения черновика. Неподдерживаемые форматы остаются в списке с причиной и в запрос не попадают.
    public func attachFiles(_ urls: [URL]) async {
        guard let id = selectedID else { return }
        let max = 10
        let batch = Array(urls.prefix(max))
        if urls.count > max { notice = L10n.t("ai.chat.attach.limit", max) }
        let read = await Task.detached { batch.map { AIAttachmentReader.read(url: $0, conversationID: id) } }.value
        for a in read {
            saveAttachment(a)
            if selectedID == id { draft.attachmentIDs.append(a.id) }
        }
    }

    public func setAttachmentIncluded(_ id: String, _ on: Bool) {
        guard var a = attachments.first(where: { $0.id == id }), a.text != nil else { return }
        a.included = on
        saveAttachment(a)
    }

    /// Вложения черновика с учётом удалённых.
    public var draftAttachments: [AIAttachment] { draft.attachmentIDs.compactMap { id in attachments.first { $0.id == id } } }
}
