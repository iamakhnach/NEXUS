import Foundation
import PDFKit

/// Чтение вложений. Модель получает только текст: изображения и бинарные форматы не отправляются, и приложение не делает вид, что модель их «видит».
public enum AIAttachmentReader {
    public static let maxFileBytes = 20 * 1024 * 1024
    public static let maxChars = 200_000

    static let textExtensions: Set<String> = ["txt", "md", "markdown", "json", "jsonl", "csv", "tsv", "yaml", "yml", "xml", "html", "htm", "log", "ini", "toml", "cfg", "conf", "env", "rst", "tex", "srt",
        "swift", "py", "js", "ts", "tsx", "jsx", "c", "h", "cpp", "hpp", "cc", "m", "mm", "java", "kt", "go", "rs", "rb", "php", "sh", "bash", "zsh", "sql", "css", "scss", "lua", "pl", "r", "cs", "dart", "gradle", "make", "mk", "dockerfile"]
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tiff", "tif", "bmp", "svg"]

    public static func read(url: URL, conversationID: String) -> AIAttachment {
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        func unsupported(_ why: String, mime: String = "application/octet-stream") -> AIAttachment {
            AIAttachment(conversationID: conversationID, name: name, mime: mime, sizeBytes: size, text: nil, included: false, unsupportedReason: why)
        }
        guard FileManager.default.isReadableFile(atPath: url.path) else { return unsupported(L10n.t("ai.chat.attach.unreadable")) }
        guard size <= maxFileBytes else { return unsupported(L10n.t("ai.chat.attach.tooLarge", maxFileBytes / 1_048_576)) }
        if imageExtensions.contains(ext) { return unsupported(L10n.t("ai.chat.attach.image"), mime: "image/" + ext) }
        var text: String?
        var mime = "text/plain"
        if ext == "pdf" {
            mime = "application/pdf"
            guard let doc = PDFDocument(url: url) else { return unsupported(L10n.t("ai.chat.attach.pdfBroken"), mime: mime) }
            if doc.isLocked { return unsupported(L10n.t("ai.chat.attach.pdfLocked"), mime: mime) }
            let t = doc.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !t.isEmpty else { return unsupported(L10n.t("ai.chat.attach.pdfNoText"), mime: mime) }
            text = t
        } else if let data = try? Data(contentsOf: url) {
            if data.prefix(8192).contains(0) { return unsupported(L10n.t("ai.chat.attach.binary")) }
            text = String(data: data, encoding: .utf8) ?? (data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) ? String(data: data, encoding: .utf16) : nil) ?? String(data: data, encoding: .windowsCP1251)
            if text == nil { return unsupported(L10n.t("ai.chat.attach.encoding")) }
            if !textExtensions.contains(ext), ext != "" {
                // Неизвестное расширение, но файл читается как текст: принимаем, пользователь видит это в списке.
                mime = "text/plain"
            }
            if ext == "md" || ext == "markdown" { mime = "text/markdown" } else if ext == "json" { mime = "application/json" } else if ext == "csv" { mime = "text/csv" }
        } else { return unsupported(L10n.t("ai.chat.attach.unreadable")) }
        guard var body = text else { return unsupported(L10n.t("ai.chat.attach.encoding")) }
        var truncated = false
        if body.count > maxChars { body = String(body.prefix(maxChars)); truncated = true }
        return AIAttachment(conversationID: conversationID, name: name, mime: mime, sizeBytes: size, text: body, included: true, truncated: truncated)
    }
}
