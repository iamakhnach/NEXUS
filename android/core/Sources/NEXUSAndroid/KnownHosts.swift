import Foundation

/// Файл known_hosts приложения (формат OpenSSH: «хост тип ключ»). Системный ~/.ssh на Android не используется.
enum KnownHosts {
    enum Result: Equatable { case match, unknown, changed([String]), unreadable }

    /// nil — файла ещё нет. Нечитаемый файл не считается пустым: иначе знакомый сервер выглядел бы новым.
    private static func read(_ file: String) throws -> String? {
        if !FileManager.default.fileExists(atPath: file) { return nil }
        return try String(contentsOfFile: file, encoding: .utf8)
    }

    static func pattern(host: String, port: Int) -> String { port == 22 ? host : "[\(host)]:\(port)" }

    static func check(file: String, host: String, port: Int, keyBase64: String) -> Result {
        let content: String?
        do { content = try read(file) } catch { return .unreadable }
        guard let text = content else { return .unknown }
        let want = pattern(host: host, port: port)
        var old: [String] = []
        for line in text.split(separator: "\n") {
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count >= 3, !f[0].hasPrefix("#") else { continue }
            guard f[0].split(separator: ",").contains(where: { $0.lowercased() == want.lowercased() }) else { continue }
            if String(f[2]) == keyBase64 { return .match }
            old.append(String(f[2]))
        }
        return old.isEmpty ? .unknown : .changed(old)
    }

    static func add(file: String, host: String, port: Int, keyType: String, keyBase64: String) throws {
        let line = "\(pattern(host: host, port: port)) \(keyType) \(keyBase64)\n"
        let url = URL(fileURLWithPath: file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var text = try read(file) ?? ""
        // Замена прежней записи этого хоста (после подтверждённой смены ключа).
        let want = pattern(host: host, port: port).lowercased()
        text = text.split(separator: "\n", omittingEmptySubsequences: true).filter { l in
            let f = l.split(separator: " ", omittingEmptySubsequences: true)
            return !(f.count >= 3 && f[0].lowercased() == want)
        }.joined(separator: "\n")
        if !text.isEmpty { text += "\n" }
        try (text + line).write(toFile: file, atomically: true, encoding: .utf8)
    }

    static func remove(file: String, host: String, port: Int) {
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return }
        let want = pattern(host: host, port: port).lowercased()
        let kept = text.split(separator: "\n").filter { l in
            let f = l.split(separator: " ", omittingEmptySubsequences: true)
            return !(f.count >= 3 && f[0].lowercased() == want)
        }.joined(separator: "\n")
        try? (kept.isEmpty ? "" : kept + "\n").write(toFile: file, atomically: true, encoding: .utf8)
    }
}
