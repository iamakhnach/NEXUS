import Foundation
import CryptoKit

public enum ConfigFormat: String, CaseIterable, Identifiable, Sendable {
    case json, yaml, toml, ini, shell, python, nginx, systemd, plain
    public var id: String { rawValue }
    public var title: String { L10n.t("config.format.\(rawValue)") }

    /// Формат по имени файла, пути и первой строке.
    public static func detect(path: String, firstLine: String = "") -> ConfigFormat {
        let name = (path as NSString).lastPathComponent.lowercased()
        let ext = (name as NSString).pathExtension
        let lowerPath = path.lowercased()
        if firstLine.hasPrefix("#!") {
            if firstLine.contains("python") { return .python }
            if firstLine.contains("sh") { return .shell }
        }
        switch ext {
        case "json": return .json
        case "yml", "yaml": return .yaml
        case "toml": return .toml
        case "ini", "cfg": return .ini
        case "sh", "bash", "zsh": return .shell
        case "py": return .python
        case "service", "timer", "socket", "mount", "path", "target", "slice", "automount", "swap": return .systemd
        default: break
        }
        if lowerPath.contains("/nginx/") && (ext == "conf" || ext.isEmpty || lowerPath.contains("sites-")) { return .nginx }
        if lowerPath.contains("/systemd/") && ext == "conf" { return .systemd }
        if [".bashrc", ".zshrc", ".profile", ".bash_profile", ".bash_aliases", ".zprofile", "profile", "bashrc"].contains(name) { return .shell }
        if name == "pyproject.toml" || name == "cargo.toml" { return .toml }
        if name == "nginx.conf" { return .nginx }
        return .plain
    }
}

public enum TokenKind: Sendable { case comment, string, number, keyword, key, section, variable }

public struct SyntaxToken: Equatable, Sendable {
    public var range: NSRange
    public var kind: TokenKind
}

/// Лёгкая подсветка регулярными выражениями: достаточно для конфигураций, без разбора грамматик.
public enum SyntaxHighlighter {
    struct Rule { let regex: NSRegularExpression; let kind: TokenKind; let group: Int }

    private static func r(_ p: String, _ kind: TokenKind, options: NSRegularExpression.Options = [.anchorsMatchLines], group: Int = 0) -> Rule {
        Rule(regex: try! NSRegularExpression(pattern: p, options: options), kind: kind, group: group)
    }

    private static let strings = #""(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'"#
    private static let numbers = #"(?<![\w.])-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?(?:[kKmMgGbB]|ms|s|m|h|d)?(?![\w.])"#

    /// Правила применяются по порядку; более поздние не перекрывают более ранние (комментарии и строки важнее).
    private static let rules: [ConfigFormat: [Rule]] = {
        func kw(_ words: [String]) -> String { #"\b(?:"# + words.joined(separator: "|") + #")\b"# }
        return [
            .json: [r("(?:" + strings + ")" + #"(?=\s*:)"#, .key), r(strings, .string), r(#"\b(?:true|false|null)\b"#, .keyword), r(numbers, .number)],
            .yaml: [r(#"(?:^|\s)#.*$"#, .comment), r(#"^\s*-?\s*([\w.\-/"']+)(?=\s*:(?:\s|$))"#, .key, group: 1), r(strings, .string),
                    r(#"[&*]\w+"#, .variable), r(#"\b(?:true|false|null|yes|no|on|off)\b"#, .keyword), r(numbers, .number)],
            .toml: [r(#"#.*$"#, .comment), r(#"^\s*\[\[?[^\]\n]+\]\]?"#, .section), r(#"^\s*([\w.\-"]+)(?=\s*=)"#, .key, group: 1), r(strings, .string),
                    r(#"\b(?:true|false)\b"#, .keyword), r(numbers, .number)],
            .ini: [r(#"^\s*[;#].*$"#, .comment), r(#"^\s*\[[^\]\n]+\]"#, .section), r(#"^\s*([^=\s;#\[][^=\n]*?)(?=\s*=)"#, .key, group: 1), r(strings, .string), r(numbers, .number)],
            .shell: [r(#"(?:^|\s)#.*$"#, .comment), r(strings, .string), r(#"\$(?:\{[^}\n]*\}|\(|\w+|[?#@*!$0-9])"#, .variable),
                     r(kw(["if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac", "function", "in", "return", "export", "local", "set", "unset", "exit", "source", "alias", "echo", "cd"]), .keyword), r(numbers, .number)],
            .python: [r(#"#.*$"#, .comment), r(#"(?s)(?:\"\"\".*?\"\"\"|'''.*?''')"#, .string, ), r(strings, .string), r(#"^\s*@\w[\w.]*"#, .keyword),
                      r(kw(["def", "class", "import", "from", "as", "return", "if", "elif", "else", "for", "while", "in", "not", "and", "or", "is", "None", "True", "False", "try", "except", "finally", "with", "lambda", "yield", "pass", "break", "continue", "raise", "global", "async", "await"]), .keyword), r(numbers, .number)],
            .nginx: [r(#"#.*$"#, .comment), r(strings, .string), r(#"\$\w+"#, .variable), r(#"^\s*([a-z_][a-z0-9_]*)(?=[\s;{])"#, .keyword, group: 1), r(numbers, .number)],
            .systemd: [r(#"^\s*[#;].*$"#, .comment), r(#"^\s*\[[^\]\n]+\]"#, .section), r(#"^\s*([A-Za-z][A-Za-z0-9]*)(?=\s*=)"#, .key, group: 1), r(#"%[a-zA-Z%]"#, .variable), r(strings, .string), r(numbers, .number)],
            .plain: [],
        ]
    }()

    /// Не подсвечиваем огромные файлы: интерфейс важнее.
    public static let maxLength = 600_000

    public static func tokens(in text: String, format: ConfigFormat) -> [SyntaxToken] {
        guard let list = rules[format], !list.isEmpty, text.utf16.count <= maxLength else { return [] }
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var covered = IndexSet()
        var out: [SyntaxToken] = []
        for rule in list {
            rule.regex.enumerateMatches(in: text, options: [], range: full) { m, _, _ in
                guard let m else { return }
                let rg = rule.group < m.numberOfRanges ? m.range(at: rule.group) : m.range
                guard rg.location != NSNotFound, rg.length > 0 else { return }
                let span = rg.location..<(rg.location + rg.length)
                if covered.intersects(integersIn: span) { return }
                covered.insert(integersIn: span)
                out.append(SyntaxToken(range: rg, kind: rule.kind))
            }
        }
        return out.sorted { $0.range.location < $1.range.location }
    }

    /// Проверка синтаксиса там, где она дёшева и надёжна (JSON): позиция и сообщение первой ошибки.
    public static func validate(_ text: String, format: ConfigFormat) -> String? {
        guard format == .json, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        do {
            _ = try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
            return nil
        } catch {
            let ns = error as NSError
            return (ns.userInfo[NSDebugDescriptionErrorKey] as? String) ?? error.localizedDescription
        }
    }
}

// MARK: - Загрузка и безопасное сохранение

public enum ConfigError: LocalizedError, Equatable {
    case binary
    case tooLarge(UInt64)
    /// Файл недоступен обычному пользователю: нужен контролируемый режим с повышением прав.
    case needsElevation(String)
    /// Файл на сервере изменили после загрузки в редактор.
    case conflict
    case notRegular
    case verifyFailed
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .binary: return L10n.t("config.error.binary")
        case .tooLarge(let n): return L10n.t("config.error.tooLarge", Fmt.bytes(n))
        case .needsElevation: return L10n.t("config.error.needsElevation")
        case .conflict: return L10n.t("config.error.conflict")
        case .notRegular: return L10n.t("config.error.notRegular")
        case .verifyFailed: return L10n.t("config.error.verify")
        case .failed(let m): return m
        }
    }
}

public struct ConfigSnapshot: Equatable, Sendable {
    public var path: String
    public var text: String
    public var sha256: String
    public var size: UInt64
    public var modified: Date?
    public var mode: UInt32?
    public var elevated: Bool
    public init(path: String, text: String, sha256: String, size: UInt64, modified: Date?, mode: UInt32?, elevated: Bool) {
        self.path = path; self.text = text; self.sha256 = sha256; self.size = size; self.modified = modified; self.mode = mode; self.elevated = elevated
    }

    public var endsWithNewline: Bool { text.hasSuffix("\n") }
}

public struct ConfigSaveResult: Equatable, Sendable {
    public var snapshot: ConfigSnapshot
    public var backupPath: String?
}

public enum ConfigHash {
    public static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    public static func sha256(_ s: String) -> String { sha256(Data(s.utf8)) }
}

/// Загрузка и сохранение удалённых конфигураций. Порядок сохранения, как требует ТЗ:
/// 1) прочитать текущую версию, 2) сверить с загруженной, 3) сообщить о конфликте, 4) сделать резервную копию,
/// 5) записать, 6) проверить результат. Запись идёт «на месте», поэтому владелец и права файла не меняются.
public final class ConfigFileService: @unchecked Sendable {
    public static let maxSize: UInt64 = 2 * 1024 * 1024
    public static let maxElevatedSize: UInt64 = 400 * 1024

    private let client: () async throws -> SFTPClient
    private let now: () -> Date

    public init(client: @escaping () async throws -> SFTPClient, now: @escaping () -> Date = Date.init) {
        self.client = client; self.now = now
    }

    static func decode(_ data: Data) throws -> String {
        if data.contains(0) { throw ConfigError.binary }
        guard let s = String(data: data, encoding: .utf8) else { throw ConfigError.binary }
        return s
    }

    private func readAll(_ c: SFTPClient, _ path: String) async throws -> Data {
        let h = try await c.openFile(path, flags: .read)
        defer { Task { await c.closeFile(h) } }
        var out = Data()
        var off: UInt64 = 0
        while true {
            let d = try await c.read(h, offset: off, length: SFTPClient.chunkSize, path: path)
            if d.isEmpty { break }
            out.append(d); off += UInt64(d.count)
            if off > Self.maxSize { throw ConfigError.tooLarge(off) }
        }
        return out
    }

    public func load(path: String) async throws -> ConfigSnapshot {
        let c = try await client()
        do {
            let a = try await c.stat(path)
            guard a.kind == .file else { throw ConfigError.notRegular }
            if let s = a.size, s > Self.maxSize { throw ConfigError.tooLarge(s) }
            let data = try await readAll(c, path)
            return ConfigSnapshot(path: path, text: try Self.decode(data), sha256: ConfigHash.sha256(data), size: UInt64(data.count),
                                  modified: a.modifyTime, mode: a.permissions.map { $0 & 0o7777 }, elevated: false)
        } catch let e as SFTPError where e.isPermissionDenied {
            throw ConfigError.needsElevation(path)
        }
    }

    /// Резервные копии лежат в ~/.local/share/nexus-config-backups: рядом с файлами в /etc их не засоряем.
    func backupDirectory(_ c: SFTPClient) async throws -> String {
        let home = try await c.realpath(".")
        let dir = "\(home)/.local/share/nexus-config-backups"
        var cur = ""
        for part in dir.split(separator: "/") {
            cur += "/" + part
            if !(try await c.exists(cur)) { try await c.makeDirectory(cur, mode: 0o700) }
        }
        return dir
    }

    static func backupName(path: String, date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let name = (path as NSString).lastPathComponent.replacingOccurrences(of: "/", with: "_")
        return "\(f.string(from: date))-\(name).bak"
    }

    public func save(_ base: ConfigSnapshot, newText: String, force: Bool = false) async throws -> ConfigSaveResult {
        guard !base.elevated else { throw ConfigError.failed("elevated") }
        let c = try await client()
        let bytes = Data(newText.utf8)
        if UInt64(bytes.count) > Self.maxSize { throw ConfigError.tooLarge(UInt64(bytes.count)) }

        // 1–3. Текущая версия на сервере и проверка конфликта.
        let currentData: Data
        do { currentData = try await readAll(c, base.path) } catch let e as SFTPError where e.isPermissionDenied { throw ConfigError.needsElevation(base.path) }
        if !force, ConfigHash.sha256(currentData) != base.sha256 { throw ConfigError.conflict }

        // 4. Резервная копия именно той версии, которую сейчас заменим.
        let dir = try await backupDirectory(c)
        let backup = "\(dir)/\(Self.backupName(path: base.path, date: now()))"
        let bh = try await c.openFile(backup, flags: [.write, .create, .truncate], mode: 0o600)
        try await c.write(bh, offset: 0, data: currentData, path: backup)
        await c.closeFile(bh)

        // 5. Запись на месте (владелец, права и ссылки сохраняются).
        let h: SFTPClient.FileHandleToken
        do { h = try await c.openFile(base.path, flags: [.write, .truncate]) } catch let e as SFTPError where e.isPermissionDenied { throw ConfigError.needsElevation(base.path) }
        do {
            var off: UInt64 = 0
            while off < UInt64(bytes.count) {
                let end = min(Int(off) + SFTPClient.chunkSize, bytes.count)
                try await c.write(h, offset: off, data: bytes.subdata(in: Int(off)..<end), path: base.path)
                off = UInt64(end)
            }
            await c.closeFile(h)
        } catch {
            await c.closeFile(h)
            throw ConfigError.failed("\(L10n.t("config.error.writeFailed", backup)) \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
        }

        // 6. Проверка результата: читаем обратно.
        let verify = try await readAll(c, base.path)
        guard ConfigHash.sha256(verify) == ConfigHash.sha256(bytes) else { throw ConfigError.verifyFailed }
        let a = try? await c.stat(base.path)
        let snap = ConfigSnapshot(path: base.path, text: newText, sha256: ConfigHash.sha256(bytes), size: UInt64(bytes.count),
                                  modified: a?.modifyTime, mode: a?.permissions.map { $0 & 0o7777 }, elevated: false)
        return ConfigSaveResult(snapshot: snap, backupPath: backup)
    }

    // MARK: Режим с повышением прав (sudo)

    public static func elevatedReadScript(path: String) -> String? {
        guard ShellQuote.isSafePath(path) || (path.hasPrefix("/") && !path.contains("\0") && !path.contains("\n")) else { return nil }
        let q = ShellQuote.quote(path)
        return "if [ -f \(q) ]; then wc -c < \(q); cat \(q); else echo 'NEXUS_NOT_FILE' >&2; exit 2; fi"
    }

    /// Чтение файла через sudo. Первая строка вывода — размер, дальше содержимое.
    public static func parseElevatedRead(stdout: String, path: String) throws -> ConfigSnapshot {
        guard let nl = stdout.firstIndex(of: "\n"), let size = UInt64(stdout[..<nl].trimmingCharacters(in: .whitespaces)) else { throw ConfigError.failed(L10n.t("config.error.read")) }
        if size > maxElevatedSize { throw ConfigError.tooLarge(size) }
        let body = String(stdout[stdout.index(after: nl)...])
        if body.contains("\0") { throw ConfigError.binary }
        return ConfigSnapshot(path: path, text: body, sha256: ConfigHash.sha256(body), size: size, modified: nil, mode: nil, elevated: true)
    }

    /// Скрипт сохранения от имени администратора: проверка версии, резервная копия рядом с файлом, запись на месте.
    public static func elevatedSaveScript(base: ConfigSnapshot, newText: String, force: Bool, stamp: String) -> String? {
        let q = ShellQuote.quote(base.path)
        guard base.path.hasPrefix("/"), !base.path.contains("\0"), !base.path.contains("\n"), newText.utf8.count <= Int(maxElevatedSize) else { return nil }
        let b64 = Data(newText.utf8).base64EncodedString()
        let backup = ShellQuote.quote("\(base.path).nexus-bak-\(stamp)")
        let check = force ? "" : """
        CUR=$(cat \(q) | { sha256sum 2>/dev/null || shasum -a 256; } | cut -d' ' -f1)
        if [ "$CUR" != '\(base.sha256)' ]; then echo NEXUS_CONFLICT >&2; exit 3; fi

        """
        return """
        set -e
        [ -f \(q) ] || { echo NEXUS_NOT_FILE >&2; exit 2; }
        \(check)cp -p \(q) \(backup)
        printf %s '\(b64)' | base64 -d > \(q)
        echo BACKUP=\(ShellQuote.quote("\(base.path).nexus-bak-\(stamp)"))
        """
    }
}
