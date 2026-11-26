import Foundation

final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    var value: Process? {
        get { lock.lock(); defer { lock.unlock() }; return process }
        set { lock.lock(); process = newValue; lock.unlock() }
    }
    func terminate() {
        lock.lock(); defer { lock.unlock() }
        if let p = process, p.isRunning { p.terminate() }
    }
}

/// Одно SSH-соединение с сервером: фоновый `ssh` в режиме ControlMaster.
/// Команды, терминал и SFTP (следующие этапы) идут по этому же соединению.
public actor SSHSession {
    private let endpoint: SSHEndpoint
    private let paths: SSHPaths
    private let askpassPath: String?
    private let keychainService: String
    private let controlPath: String
    private let onTerminated: @Sendable (SSHError?) -> Void

    private let box = ProcessBox()
    private var process: Process? {
        get { box.value }
        set { box.value = newValue }
    }
    private let stderrCollector = OutputCollector(limit: 64_000)
    private let readers = DispatchGroup()
    private var connected = false
    private var userInitiated = false
    private var terminationReported = false

    public init(
        endpoint: SSHEndpoint,
        paths: SSHPaths,
        askpassPath: String? = Askpass.defaultExecutablePath,
        keychainService: String = KeychainSecretStore.defaultService,
        onTerminated: @escaping @Sendable (SSHError?) -> Void
    ) {
        self.endpoint = endpoint
        self.paths = paths
        self.askpassPath = askpassPath
        self.keychainService = keychainService
        self.controlPath = paths.controlPath(for: endpoint.serverID)
        self.onTerminated = onTerminated
    }

    var endpointForTerminal: SSHEndpoint { endpoint }
    var controlPathForTerminal: String { controlPath }

    public var isConnected: Bool { connected && !userInitiated && (process?.isRunning ?? false) }

    private func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = nil
        if let askpassPath {
            env["SSH_ASKPASS"] = askpassPath
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env[Askpass.serverEnv] = endpoint.serverID.uuidString
            env[Askpass.serviceEnv] = keychainService
        }
        return env
    }

    // MARK: Подключение

    public func connect(timeout: TimeInterval = 45) async throws {
        try endpoint.validate()
        guard process == nil else { return }
        try FileManager.default.createDirectory(
            at: paths.runDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try? FileManager.default.removeItem(atPath: controlPath)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: SSHArguments.sshPath)
        p.arguments = SSHArguments.master(endpoint, paths: paths, controlPath: controlPath)
        p.environment = environment()
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice

        readers.enter() // процесс
        p.terminationHandler = { [weak self] proc in
            self?.readers.leave()
            let status = proc.terminationStatus
            Task { await self?.processExited(status: status) }
        }
        do { try p.run() } catch {
            p.terminationHandler = nil
            readers.leave()
            throw SSHError.launchFailed(error.localizedDescription)
        }
        try? err.fileHandleForWriting.close()
        drain(err.fileHandleForReading, into: stderrCollector, group: readers)
        process = p

        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if Task.isCancelled {
                p.terminate()
                cleanupSocket()
                process = nil
                throw CancellationError()
            }
            if !p.isRunning {
                await waitForReaders()
                process = nil
                cleanupSocket()
                throw SSHClassifier.classify(stderr: stderrCollector.text, endpoint: endpoint)
            }
            if await masterIsReady() { break }
            if Date() > deadline {
                p.terminate()
                cleanupSocket()
                process = nil
                throw SSHError.timeout
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        connected = true
    }

    private func masterIsReady() async -> Bool {
        let r = try? await ProcessRunner.run(
            executable: SSHArguments.sshPath,
            arguments: SSHArguments.control("check", endpoint, controlPath: controlPath),
            environment: ProcessInfo.processInfo.environment, timeout: 5)
        return r?.exitCode == 0
    }

    private func waitForReaders() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            readers.notify(queue: .global()) { c.resume() }
        }
    }

    private func processExited(status: Int32) async {
        guard connected, !terminationReported else { return }
        terminationReported = true
        connected = false
        await waitForReaders()
        cleanupSocket()
        process = nil
        if userInitiated {
            onTerminated(nil)
        } else {
            let text = stderrCollector.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let classified = SSHClassifier.classify(stderr: text, endpoint: endpoint)
            if case .failed = classified {
                onTerminated(.connectionLost(text.isEmpty ? "код \(status)" : String(text.suffix(200))))
            } else {
                onTerminated(classified)
            }
        }
    }

    private func cleanupSocket() { try? FileManager.default.removeItem(atPath: controlPath) }

    // MARK: Команды

    /// Выполняет команду на сервере через удалённую оболочку.
    public func exec(_ command: String, input: Data? = nil, timeout: TimeInterval = 30, maxOutput: Int = 4_000_000) async throws -> ExecResult {
        guard isConnected else { throw SSHError.notConnected }
        let r = try await ProcessRunner.run(
            executable: SSHArguments.sshPath,
            arguments: SSHArguments.client(endpoint, controlPath: controlPath, command: command),
            environment: ProcessInfo.processInfo.environment, input: input,
            timeout: timeout, maxOutput: maxOutput)
        if r.timedOut { throw SSHError.commandTimeout }
        // 255 — ошибка самого ssh (например, мастер недоступен), а не команды.
        if r.exitCode == 255 {
            throw SSHError.connectionLost(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return ExecResult(stdout: r.stdout, stderr: r.stderr, exitCode: r.exitCode)
    }

    /// Долгоживущая команда с постоянными stdin/stdout (диалог с агентом) поверх этого же соединения.
    public func openStream(_ command: String) throws -> SSHStream {
        guard isConnected else { throw SSHError.notConnected }
        return try SSHStream(
            executable: SSHArguments.sshPath,
            arguments: SSHArguments.client(endpoint, controlPath: controlPath, command: command),
            environment: ProcessInfo.processInfo.environment)
    }

    /// Отдельный SFTP-канал (свой процесс ssh -s sftp) поверх этого же соединения.
    public func openSFTP() async throws -> SFTPClient {
        guard isConnected else { throw SSHError.notConnected }
        return try await SFTPClient.connect(
            executable: SSHArguments.sshPath,
            arguments: SSHArguments.sftp(endpoint, controlPath: controlPath),
            environment: ProcessInfo.processInfo.environment)
    }

    /// Закрывает соединение по просьбе пользователя.
    public func disconnect() async {
        guard let p = process else { return }
        userInitiated = true
        _ = try? await ProcessRunner.run(
            executable: SSHArguments.sshPath,
            arguments: SSHArguments.control("exit", endpoint, controlPath: controlPath),
            environment: ProcessInfo.processInfo.environment, timeout: 5)
        if p.isRunning { p.terminate() }
        if !connected {
            // Отключение во время подключения: уведомление не нужно.
            process = nil
            cleanupSocket()
        }
    }

    /// Синхронно обрывает соединение (при выходе из приложения, чтобы не оставлять фоновый ssh).
    public nonisolated func terminateNow() { box.terminate() }

    /// Аварийно обрывает соединение (например, после серии неудачных проверок).
    public func kill() {
        if let p = process, p.isRunning { p.terminate() }
    }
}
