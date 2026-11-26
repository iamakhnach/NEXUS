import Foundation

public enum AppPaths {
    /// Папка данных приложения. Можно переопределить переменной NEXUS_DATA_DIR.
    public static func supportDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["NEXUS_DATA_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("NEXUS", isDirectory: true)
    }
}

/// Атомарное хранение Codable-значения в JSON-файле.
/// Используется только для несекретных данных.
public struct JSONFileStore<Value: Codable> {
    public let url: URL

    public init(url: URL) { self.url = url }

    public init(fileName: String) {
        self.url = AppPaths.supportDirectory().appendingPathComponent(fileName)
    }

    public func load() throws -> Value? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Value.self, from: data)
    }

    /// Читает файл; при повреждении переносит его в «.corrupt» и возвращает nil,
    /// чтобы приложение запустилось с настройками по умолчанию.
    public func loadOrNil() -> Value? {
        do {
            return try load()
        } catch {
            Log.storage.error("Не удалось прочитать \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            let backup = url.appendingPathExtension("corrupt")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.moveItem(at: url, to: backup)
            return nil
        }
    }

    public func save(_ value: Value) throws {
        do {
            // Данные приложения (профили серверов, вывод команд, журналы) доступны только владельцу.
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(value).write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw NexusError.storageSave(error.localizedDescription)
        }
    }
}
