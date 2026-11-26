import Foundation

/// Построчный обмен с долгоживущим удалённым процессом (stdin/stdout), например с агентом.
public protocol AgentTransport: AnyObject, Sendable {
    var lines: AsyncStream<String> { get }
    func send(_ line: String) throws
    func close()
}

/// Процесс `ssh … команда` с постоянными каналами. Идёт по главному соединению сервера.
public final class SSHStream: AgentTransport, @unchecked Sendable {
    public static let maxLineBytes = 16 * 1024 * 1024

    private let process = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let stderrPipe = Pipe()
    private let stderrCollector = OutputCollector(limit: 32_000)
    private let continuation: AsyncStream<String>.Continuation
    private let lock = NSLock()
    private var closed = false
    public let lines: AsyncStream<String>

    public init(executable: String, arguments: [String], environment: [String: String]?) throws {
        _ = SignalSetup.ignoreSIGPIPE
        var cont: AsyncStream<String>.Continuation!
        lines = AsyncStream(bufferingPolicy: .unbounded) { cont = $0 }
        continuation = cont

        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderrPipe
        do { try process.run() } catch {
            continuation.finish()
            throw SSHError.launchFailed(error.localizedDescription)
        }
        try? stdin.fileHandleForReading.close()
        try? stdout.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let readers = DispatchGroup()
        drain(stderrPipe.fileHandleForReading, into: stderrCollector, group: readers)
        let handle = stdout.fileHandleForReading
        let limit = Self.maxLineBytes
        let cont2 = continuation
        let proc = process
        DispatchQueue.global(qos: .userInitiated).async {
            var buffer = Data()
            read: while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<nl]
                    cont2.yield(String(decoding: line, as: UTF8.self))
                    buffer.removeSubrange(buffer.startIndex...nl)
                }
                if buffer.count > limit {      // враждебный/сломанный вывод: обрываем
                    if proc.isRunning { proc.terminate() }
                    break read
                }
            }
            cont2.finish()
        }
    }

    public var stderrText: String { stderrCollector.text }
    public var isRunning: Bool { process.isRunning }

    public func send(_ line: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard !closed, process.isRunning else { throw SSHError.notConnected }
        do { try stdin.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8)) }
        catch { throw SSHError.connectionLost(error.localizedDescription) }
    }

    /// Закрывает stdin (агент завершается сам), через секунду принудительно останавливает процесс.
    public func close() {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        lock.unlock()
        try? stdin.fileHandleForWriting.close()
        let p = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { if p.isRunning { p.terminate() } }
    }

    deinit { if process.isRunning { process.terminate() } }
}
