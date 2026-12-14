import Foundation

/// Что запустить в локальном pty, чтобы получить удалённый терминал.
public struct TerminalLaunchSpec: Sendable, Equatable {
    public var executable: String
    public var arguments: [String]
    /// Окружение в виде «KEY=VALUE» (формат SwiftTerm).
    public var environment: [String]
    public var currentDirectory: String? = nil
}

public enum TerminalEnvironment {
    /// Окружение локального ssh-клиента: цвета и UTF-8. Переменные NEXUS_* и SSH_ASKPASS
    /// не передаются: сеанс не должен ничего спрашивать и не должен видеть служебные значения.
    public static func make(base: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        var env = base
        for k in env.keys where k.hasPrefix("NEXUS_") || k.hasPrefix("SSH_ASKPASS") { env[k] = nil }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        // Приложение, запущенное из Finder, часто без LANG: без UTF-8 кириллица на сервере ломается.
        if let lang = env["LANG"], lang.uppercased().contains("UTF-8") || lang.uppercased().contains("UTF8") {
            // оставляем как есть
        } else {
            env["LANG"] = "en_US.UTF-8"
        }
        return env.map { "\($0.key)=\($0.value)" }.sorted()
    }
}

extension SSHSession {
    /// Параметры запуска терминала. Бросает, если соединение не активно.
    public func terminalLaunch(remoteCommand: String? = nil) throws -> TerminalLaunchSpec {
        guard isConnected else { throw SSHError.notConnected }
        return TerminalLaunchSpec(
            executable: SSHArguments.sshPath,
            arguments: SSHArguments.terminal(endpointForTerminal, controlPath: controlPathForTerminal, remoteCommand: remoteCommand),
            environment: TerminalEnvironment.make())
    }
}
