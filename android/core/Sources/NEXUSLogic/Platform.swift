import Foundation

/// Локализация: на Android файл Localizable.strings копируется приложением из ресурсов десктопа,
/// ядро читает его при старте. Без файла возвращается ключ.
public enum L10n {
    nonisolated(unsafe) private static var table: [String: String] = [:]
    private static let lock = NSLock()

    public static func load(path: String) {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        let parsed = StringsFile.parse(text)
        lock.lock(); table = parsed; lock.unlock()
    }

    public static func t(_ key: String) -> String {
        lock.lock(); defer { lock.unlock() }
        return table[key] ?? key
    }

    public static func t(_ key: String, _ args: CVarArg...) -> String {
        String(format: t(key), arguments: args)
    }
}

/// Разбор формата `"ключ" = "значение";` (с комментариями и экранированием).
public enum StringsFile {
    public static func parse(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        let s = Array(text.unicodeScalars)
        var i = 0
        func skipSpace() {
            while i < s.count {
                if s[i] == "/" && i + 1 < s.count && s[i + 1] == "*" {
                    i += 2
                    while i + 1 < s.count && !(s[i] == "*" && s[i + 1] == "/") { i += 1 }
                    i += 2
                } else if s[i] == "/" && i + 1 < s.count && s[i + 1] == "/" {
                    while i < s.count && s[i] != "\n" { i += 1 }
                } else if s[i].properties.isWhitespace { i += 1 } else { break }
            }
        }
        func quoted() -> String? {
            guard i < s.count, s[i] == "\"" else { return nil }
            i += 1
            var r = String.UnicodeScalarView()
            while i < s.count, s[i] != "\"" {
                if s[i] == "\\", i + 1 < s.count {
                    i += 1
                    switch s[i] {
                    case "n": r.append("\n")
                    case "t": r.append("\t")
                    case "r": r.append("\r")
                    default: r.append(s[i])
                    }
                } else { r.append(s[i]) }
                i += 1
            }
            i += 1
            return String(r)
        }
        while i < s.count {
            skipSpace()
            guard let key = quoted() else { break }
            skipSpace()
            guard i < s.count, s[i] == "=" else { break }
            i += 1; skipSpace()
            guard let value = quoted() else { break }
            skipSpace()
            if i < s.count, s[i] == ";" { i += 1 }
            out[key] = value
        }
        return out
    }
}

/// Заглушка журнала: на Android вывод идёт в logcat через мост.
public enum Log {
    public struct Logger: Sendable {
        public func debug(_ s: @autoclosure () -> String) {}
        public func error(_ s: @autoclosure () -> String) {}
    }
    public static let app = Logger()
    public static let storage = Logger()
}

// Минимальные копии типов NEXUSKit, нужных общим файлам (на десктопе они лежат в других слоях).
public struct ExecResult: Sendable {
    public let stdout: Data
    public let stderr: String
    public let exitCode: Int32
    public init(stdout: Data, stderr: String, exitCode: Int32) { self.stdout = stdout; self.stderr = stderr; self.exitCode = exitCode }
    public var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    public var succeeded: Bool { exitCode == 0 }
}

public protocol AgentTransport: AnyObject, Sendable {
    var lines: AsyncStream<String> { get }
    func send(_ line: String) throws
    func close()
}

public enum SSHError: LocalizedError, Equatable {
    case failed(String)
    public var errorDescription: String? { if case .failed(let s) = self { return s }; return nil }
}

@MainActor
public protocol RemoteExecutor: AnyObject {
    var isReadyForCommands: Bool { get }
    func exec(_ command: String, timeout: TimeInterval) async throws -> ExecResult
    func exec(_ command: String, input: Data?, timeout: TimeInterval) async throws -> ExecResult
    func openStream(_ command: String) async throws -> AgentTransport
}
