import Foundation

/// Пути, которые использует SSH-слой.
public struct SSHPaths: Sendable {
    /// Файл known_hosts приложения (сюда добавляются доверенные ключи).
    public var appKnownHosts: URL
    /// Системный ~/.ssh/known_hosts (только чтение, если существует).
    public var systemKnownHosts: URL?
    /// Каталог для управляющих сокетов.
    public var runDirectory: URL

    public init(appKnownHosts: URL, systemKnownHosts: URL?, runDirectory: URL) {
        self.appKnownHosts = appKnownHosts
        self.systemKnownHosts = systemKnownHosts
        self.runDirectory = runDirectory
    }

    public static func standard() -> SSHPaths {
        let system = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh/known_hosts")
        return SSHPaths(
            appKnownHosts: AppPaths.supportDirectory().appendingPathComponent("known_hosts"),
            systemKnownHosts: FileManager.default.fileExists(atPath: system.path) ? system : nil,
            // Путь сокета ограничен ~100 символами, поэтому каталог короткий.
            runDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("nexus-run", isDirectory: true))
    }

    public func controlPath(for serverID: UUID) -> String {
        runDirectory.appendingPathComponent(String(serverID.uuidString.prefix(8)).lowercased() + ".sock").path
    }
}

/// Сборка аргументов `ssh`. Ничего не выполняет.
public enum SSHArguments {
    public static let sshPath = "/usr/bin/ssh"

    /// Параметры, которые профиль менять не может (безопасность).
    /// Разрешён только безопасный список.
    static let allowedExtraOptions: Set<String> = [
        "proxyjump", "compression", "addressfamily", "bindaddress", "ciphers", "macs",
        "kexalgorithms", "hostkeyalgorithms", "pubkeyacceptedalgorithms", "serveraliveinterval",
        "serveralivecountmax", "connecttimeout", "ipqos", "tcpkeepalive", "connectionattempts"
    ]

    /// Строки вида «Ключ=Значение» или «Ключ Значение».
    public static func parseExtraOption(_ line: String) -> (key: String, value: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
        let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0 == "=" || $0 == " " })
        guard parts.count == 2 else { return (String(parts.first ?? ""), "") }
        return (String(parts[0]), parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "= ")))
    }

    public static func validateExtraOptions(_ lines: [String]) throws {
        for line in lines {
            guard let (key, value) = parseExtraOption(line) else { continue }
            guard allowedExtraOptions.contains(key.lowercased()) else {
                throw SSHError.invalidProfile(L10n.t("validation.extra.notAllowed", key))
            }
            guard !value.isEmpty, !value.hasPrefix("-"),
                  value.rangeOfCharacter(from: .controlCharacters) == nil,
                  !value.contains("\"") else {
                throw SSHError.invalidProfile(L10n.t("validation.extra.badValue", key))
            }
        }
    }

    private static func extraArgs(_ endpoint: SSHEndpoint) -> [String] {
        // Идут первыми: ssh использует первое встреченное значение.
        endpoint.extraOptions.compactMap(parseExtraOption).flatMap { ["-o", "\($0.key)=\($0.value)"] }
    }

    private static func knownHostsOption(_ paths: SSHPaths) -> String {
        var files = ["\"\(paths.appKnownHosts.path)\""]
        if let system = paths.systemKnownHosts { files.append("\"\(system.path)\"") }
        return "UserKnownHostsFile=" + files.joined(separator: " ")
    }

    private static func target(_ e: SSHEndpoint) -> [String] {
        ["-p", String(e.port), "-l", e.username, e.host]
    }

    /// Постоянное «главное» соединение.
    public static func master(_ e: SSHEndpoint, paths: SSHPaths, controlPath: String) -> [String] {
        var a = ["-F", "/dev/null", "-N", "-T"]
        a += extraArgs(e)
        a += [
            "-o", "ControlMaster=yes", "-o", "ControlPath=\(controlPath)", "-o", "ControlPersist=no",
            "-o", "StrictHostKeyChecking=yes",
            "-o", knownHostsOption(paths),
            "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "UpdateHostKeys=no", "-o", "VerifyHostKeyDNS=no", "-o", "CheckHostIP=no",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
            "-o", "NumberOfPasswordPrompts=1",
            "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "ClearAllForwardings=yes",
            "-o", "LogLevel=ERROR"
        ]
        switch e.authMethod {
        case .key:
            a += ["-o", "PreferredAuthentications=publickey", "-o", "PasswordAuthentication=no",
                  "-o", "KbdInteractiveAuthentication=no",
                  "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none", "-o", "AddKeysToAgent=no"]
            if let k = e.resolvedKeyPath { a += ["-i", k] }
        case .agent:
            a += ["-o", "PreferredAuthentications=publickey", "-o", "PasswordAuthentication=no",
                  "-o", "KbdInteractiveAuthentication=no"]
        case .password:
            a += ["-o", "PreferredAuthentications=password,keyboard-interactive",
                  "-o", "PubkeyAuthentication=no"]
        }
        return a + target(e)
    }

    /// Клиент поверх главного соединения. ProxyCommand=false гарантирует,
    /// что при потере сокета ssh НЕ откроет новое прямое соединение.
    public static func client(_ e: SSHEndpoint, controlPath: String, command: String?) -> [String] {
        var a = ["-F", "/dev/null", "-T",
                 "-o", "ControlMaster=no", "-o", "ControlPath=\(controlPath)",
                 "-o", "ProxyCommand=false", "-o", "BatchMode=yes", "-o", "LogLevel=ERROR"]
        a += target(e)
        if let command { a.append(command) }
        return a
    }

    /// Подсистема SFTP поверх главного соединения: stdin/stdout — бинарный протокол, без pty.
    public static func sftp(_ e: SSHEndpoint, controlPath: String) -> [String] {
        var a = ["-F", "/dev/null", "-s",
                 "-o", "ControlMaster=no", "-o", "ControlPath=\(controlPath)",
                 "-o", "ProxyCommand=false", "-o", "BatchMode=yes", "-o", "LogLevel=ERROR"]
        a += target(e)
        a.append("sftp")
        return a
    }

    /// Интерактивный сеанс с псевдотерминалом поверх главного соединения (запускается внутри локального pty).
    /// `-tt` создаёт pty на сервере, размер окна передаётся по SIGWINCH. BatchMode исключает запросы пароля.
    public static func terminal(_ e: SSHEndpoint, controlPath: String, remoteCommand: String?) -> [String] {
        var a = ["-F", "/dev/null", "-tt",
                 "-o", "ControlMaster=no", "-o", "ControlPath=\(controlPath)",
                 "-o", "ProxyCommand=false", "-o", "BatchMode=yes", "-o", "LogLevel=ERROR",
                 "-o", "SendEnv=LANG LC_*"]
        a += target(e)
        if let remoteCommand { a.append(remoteCommand) }
        return a
    }

    /// Управление главным соединением: check / exit.
    public static func control(_ op: String, _ e: SSHEndpoint, controlPath: String) -> [String] {
        ["-F", "/dev/null", "-O", op, "-o", "ControlPath=\(controlPath)",
         "-o", "ProxyCommand=false", "-o", "LogLevel=ERROR"] + target(e)
    }
}

/// Превращает вывод ssh в понятную ошибку.
enum SSHClassifier {
    static func classify(stderr: String, endpoint: SSHEndpoint) -> SSHError {
        let s = stderr.lowercased()
        if s.contains("remote host identification has changed") { return .hostKeyChanged }
        if s.contains("host key verification failed") { return .hostKeyRejected }
        if s.contains("unprotected private key file") { return .keyFileInsecure(endpoint.keyPath ?? "") }
        if s.contains("incorrect passphrase") || s.contains("bad passphrase") { return .passphraseWrong }
        if s.contains("permission denied") { return .authFailed }
        if s.contains("connection refused") { return .connectionRefused }
        if s.contains("could not resolve hostname") { return .dnsFailure }
        if s.contains("no route to host") || s.contains("network is unreachable") { return .hostUnreachable }
        if s.contains("timed out") || s.contains("timeout") { return .timeout }
        let last = stderr.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        return .failed(String(last.prefix(300)))
    }
}
