import Foundation

public enum HostKeyVerdict: Equatable, Sendable {
    case trusted
    case unknown([HostKeyInfo])
    case changed(known: [HostKeyInfo], scanned: [HostKeyInfo])
}

/// Проверка ключей хоста до подключения. Неизвестный ключ никогда не принимается
/// автоматически: решение принимает пользователь. Само подключение затем
/// выполняется с StrictHostKeyChecking=yes, поэтому подмена между проверкой
/// и подключением тоже будет отклонена.
public struct HostKeyVerifier: Sendable {
    public let paths: SSHPaths
    private let keyscan = "/usr/bin/ssh-keyscan"
    private let keygen = "/usr/bin/ssh-keygen"

    public init(paths: SSHPaths) { self.paths = paths }

    /// Шаблон хоста в known_hosts: `host` для порта 22, иначе `[host]:port`.
    public static func hostPattern(host: String, port: Int) -> String {
        port == 22 ? host : "[\(host)]:\(port)"
    }

    /// Ключи, которые предъявляет сервер.
    public func scan(host: String, port: Int) async throws -> [HostKeyInfo] {
        let r = try await ProcessRunner.run(
            executable: keyscan,
            arguments: ["-T", "10", "-t", "ed25519,ecdsa,rsa", "-p", String(port), host],
            timeout: 20)
        let keys = Self.parseKeyLines(String(decoding: r.stdout, as: UTF8.self))
        guard !keys.isEmpty else { throw SSHError.hostKeyUnavailable }
        return keys
    }

    /// Ключи, которым уже доверяем (файл приложения и системный known_hosts).
    public func knownKeys(host: String, port: Int) async -> [HostKeyInfo] {
        var files = [paths.appKnownHosts]
        if let s = paths.systemKnownHosts { files.append(s) }
        var result: [HostKeyInfo] = []
        for file in files where FileManager.default.fileExists(atPath: file.path) {
            let r = try? await ProcessRunner.run(
                executable: keygen,
                arguments: ["-F", Self.hostPattern(host: host, port: port), "-f", file.path],
                timeout: 10)
            if let r { result += Self.parseKeyLines(String(decoding: r.stdout, as: UTF8.self)) }
        }
        return Array(Set(result)).sorted { $0.type < $1.type }
    }

    public func check(host: String, port: Int) async throws -> HostKeyVerdict {
        let scanned = try await scan(host: host, port: port)
        let known = await knownKeys(host: host, port: port)
        return Self.decide(scanned: scanned, known: known)
    }

    public static func decide(scanned: [HostKeyInfo], known: [HostKeyInfo]) -> HostKeyVerdict {
        guard !known.isEmpty else { return .unknown(scanned) }
        var knownByType: [String: Set<String>] = [:]
        for k in known { knownByType[k.type, default: []].insert(k.base64) }
        let conflict = scanned.contains { s in
            if let set = knownByType[s.type] { return !set.contains(s.base64) }
            return false
        }
        if conflict { return .changed(known: known, scanned: scanned) }
        let match = scanned.contains { knownByType[$0.type]?.contains($0.base64) == true }
        return match ? .trusted : .unknown(scanned)
    }

    /// Добавляет ключи в known_hosts приложения.
    public func trust(_ keys: [HostKeyInfo], host: String, port: Int) throws {
        let pattern = Self.hostPattern(host: host, port: port)
        let lines = keys.map { "\(pattern) \($0.type) \($0.base64)\n" }.joined()
        try FileManager.default.createDirectory(
            at: paths.appKnownHosts.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: paths.appKnownHosts.path) {
            let handle = try FileHandle(forWritingTo: paths.appKnownHosts)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(lines.utf8))
        } else {
            try Data(lines.utf8).write(to: paths.appKnownHosts, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.appKnownHosts.path)
        }
    }

    /// Явная замена ключа (после подтверждения пользователя).
    /// Старые записи удаляются только из файла приложения.
    public func replace(with keys: [HostKeyInfo], host: String, port: Int) async throws {
        if FileManager.default.fileExists(atPath: paths.appKnownHosts.path) {
            _ = try await ProcessRunner.run(
                executable: keygen,
                arguments: ["-R", Self.hostPattern(host: host, port: port), "-f", paths.appKnownHosts.path],
                timeout: 10)
            try? FileManager.default.removeItem(at: paths.appKnownHosts.appendingPathExtension("old"))
        }
        try trust(keys, host: host, port: port)
        // Если конфликтующий ключ записан ещё и в ~/.ssh/known_hosts, ssh всё равно откажет.
        let verdict = Self.decide(scanned: keys, known: await knownKeys(host: host, port: port))
        if case .changed = verdict { throw SSHError.hostKeyChanged }
    }

    /// Разбор строк «[pattern] type base64» (вывод ssh-keyscan и ssh-keygen -F).
    public static func parseKeyLines(_ text: String) -> [HostKeyInfo] {
        var result: [HostKeyInfo] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.isEmpty || l.hasPrefix("#") || l.hasPrefix("@") { continue }
            let t = l.split(separator: " ", omittingEmptySubsequences: true)
            guard t.count >= 3 else { continue }
            let type = String(t[1])
            guard type.hasPrefix("ssh-") || type.hasPrefix("ecdsa-") || type.hasPrefix("sk-") else { continue }
            result.append(HostKeyInfo(type: type, base64: String(t[2])))
        }
        return result
    }
}
