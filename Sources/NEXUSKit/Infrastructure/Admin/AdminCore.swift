import Foundation

/// Безопасная подстановка значений в shell-скрипты, выполняемые на сервере.
public enum ShellQuote {
    /// Одинарные кавычки: внутри них shell ничего не интерпретирует; кавычка экранируется как '\''.
    public static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Имя службы systemd: буквы, цифры и «: - _ . @ \».
    public static func isUnitName(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 256, !s.hasPrefix("-") else { return false }
        return s.unicodeScalars.allSatisfy { ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains(Character($0)))) || ":-_.@\\".unicodeScalars.contains($0) }
    }

    /// Имя пользователя или группы по правилам useradd (NAME_REGEX Debian/RHEL), без ведущего «-».
    public static func isAccountName(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 32, let f = s.unicodeScalars.first else { return false }
        guard f.isASCII, f.properties.isLowercase || f == "_" else { return false }
        return s.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isLowercase || ("0"..."9").contains(Character($0)) || "_-".unicodeScalars.contains($0)) }
    }

    /// Абсолютный путь без управляющих символов и «:» (в passwd «:» — разделитель).
    public static func isSafePath(_ s: String) -> Bool {
        s.hasPrefix("/") && !s.contains(":") && !s.contains("\n") && !s.contains("\0") && s.count < 4096
    }
}

/// Разбор вывода скриптов с метками `@@имя`.
public enum Sections {
    public static func parse(_ output: String) -> [String: String] {
        var out: [String: String] = [:]
        var name: String?
        var body: [Substring] = []
        func flush() { if let n = name { out[n] = body.joined(separator: "\n") } }
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("@@") {
                flush()
                name = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                body = []
            } else { body.append(line) }
        }
        flush()
        return out
    }
}

public enum AdminError: LocalizedError, Equatable {
    case needsPassword
    case wrongPassword
    case notAllowed
    case noSudo
    case failed(String)
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .needsPassword: return L10n.t("admin.error.needsPassword")
        case .wrongPassword: return L10n.t("admin.error.wrongPassword")
        case .notAllowed: return L10n.t("admin.error.notAllowed")
        case .noSudo: return L10n.t("admin.error.noSudo")
        case .failed(let m): return m
        case .unsupported(let m): return m
        }
    }
}

public struct AdminOutput: Sendable, Equatable {
    public var stdout: String
    public var stderr: String
    public var exitCode: Int32
    public var ok: Bool { exitCode == 0 }
    /// Текст ошибки для пользователя: stderr без служебного шума.
    public var message: String {
        let t = Sanitize.text(stderr.split(separator: "\n").last.map(String.init) ?? stderr, maxLength: 300)
        return t.isEmpty ? L10n.t("admin.error.exit", Int(exitCode)) : t
    }
}

/// Выполнение скриптов на сервере: обычное и с повышением прав через sudo.
/// Пароль sudo нигде не сохраняется: он передаётся в stdin одной команды и забывается.
public final class AdminRunner: @unchecked Sendable {
    private let executor: RemoteExecutor
    private let uidBox = UIDBox()

    /// Только для проверок на локальных фикстурах: считать, что команды и так выполняются с нужными правами.
    private let assumeRoot: Bool

    public init(executor: RemoteExecutor, assumeRoot: Bool = false) { self.executor = executor; self.assumeRoot = assumeRoot }

    public static func plainCommand(_ script: String) -> String { MetricsScript.remoteCommand(for: script) }

    /// Команда повышенных прав. Скрипт кодируется в base64; пароль (если нужен) читается из stdin первой строкой.
    public static func sudoCommand(_ script: String, usePassword: Bool) -> String {
        let b64 = Data(("LC_ALL=C; export LC_ALL\n" + script).utf8).base64EncodedString()
        let run = "sudo -S -p \"\" sh -c \"$(printf %s \(b64) | base64 -d)\""
        let runNoPw = "sudo -n sh -c \"$(printf %s \(b64) | base64 -d)\""
        if usePassword {
            return "sh -c 'IFS= read -r NXPW; printf \"%s\\n\" \"$NXPW\" | LC_ALL=C \(run)'"
        }
        return "sh -c 'LC_ALL=C \(runNoPw)'"
    }

    /// Разбор отказа sudo.
    public static func classifySudo(stderr: String, exitCode: Int32) -> AdminError? {
        let s = stderr.lowercased()
        if s.contains("a password is required") || s.contains("no tty present") || s.contains("a terminal is required") { return .needsPassword }
        if s.contains("incorrect password") || s.contains("sorry, try again") || s.contains("authentication failure") { return .wrongPassword }
        if s.contains("not in the sudoers") || s.contains("is not allowed to") || s.contains("may not run sudo") { return .notAllowed }
        if s.contains("sudo: not found") || s.contains("sudo: command not found") || s.contains("no such file") && s.contains("sudo") { return .noSudo }
        return nil
    }

    public func currentUID() async -> Int? {
        if let c = uidBox.get() { return c }
        guard let r = try? await executor.exec(Self.plainCommand("id -u"), timeout: 10), r.exitCode == 0,
              let v = Int(r.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        uidBox.set(v)
        return v
    }

    /// Обычный запуск без повышения прав.
    public func run(_ script: String, timeout: TimeInterval = 30) async throws -> AdminOutput {
        let r = try await executor.exec(Self.plainCommand(script), timeout: timeout)
        return AdminOutput(stdout: r.stdoutString, stderr: r.stderr, exitCode: r.exitCode)
    }

    /// Запуск от имени администратора. Для root — напрямую. Иначе sudo без пароля, а если он нужен —
    /// `AdminError.needsPassword`: интерфейс запрашивает пароль и повторяет вызов с `password`.
    public func runPrivileged(_ script: String, password: String? = nil, timeout: TimeInterval = 60) async throws -> AdminOutput {
        if assumeRoot { return try await run(script, timeout: timeout) }
        if await currentUID() == 0 { return try await run(script, timeout: timeout) }
        let cmd = Self.sudoCommand(script, usePassword: password != nil)
        let input = password.map { Data(($0 + "\n").utf8) }
        let r = try await executor.exec(cmd, input: input, timeout: timeout)
        if r.exitCode != 0, let e = Self.classifySudo(stderr: r.stderr, exitCode: r.exitCode) { throw e }
        return AdminOutput(stdout: r.stdoutString, stderr: r.stderr, exitCode: r.exitCode)
    }
}

private final class UIDBox: @unchecked Sendable {
    private let l = NSLock()
    private var v: Int?
    func get() -> Int? { l.lock(); defer { l.unlock() }; return v }
    func set(_ x: Int) { l.lock(); v = x; l.unlock() }
}
