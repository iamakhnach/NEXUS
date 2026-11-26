import Foundation

/// Потокобезопасный сборщик вывода процесса с ограничением объёма.
final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let limit: Int
    private var wasTruncated = false

    init(limit: Int) { self.limit = limit }

    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        let room = max(0, limit - data.count)
        if chunk.count > room { wasTruncated = true }
        data.append(chunk.prefix(room))
    }

    var snapshot: Data { lock.lock(); defer { lock.unlock() }; return data }
    var truncated: Bool { lock.lock(); defer { lock.unlock() }; return wasTruncated }
    var text: String { String(decoding: snapshot, as: UTF8.self) }
}

final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// Читает дескриптор до EOF в отдельном потоке.
func drain(_ handle: FileHandle, into collector: OutputCollector, group: DispatchGroup) {
    group.enter()
    DispatchQueue.global(qos: .utility).async {
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            collector.append(chunk)
        }
        group.leave()
    }
}

public struct ProcessResult: Sendable {
    public let stdout: Data
    public let stderr: String
    public let exitCode: Int32
    public let timedOut: Bool
    public let truncated: Bool
}

/// Запись в закрытый канал не должна убивать приложение сигналом SIGPIPE.
enum SignalSetup {
    static let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()
}

/// Запуск внешней программы с таймаутом, лимитом вывода и отменой.
public enum ProcessRunner {
    public static func run(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        input: Data? = nil,
        timeout: TimeInterval = 30,
        maxOutput: Int = 4_000_000
    ) async throws -> ProcessResult {
        _ = SignalSetup.ignoreSIGPIPE
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let inPipe = input == nil ? nil : Pipe()
        process.standardInput = inPipe ?? FileHandle.nullDevice as Any

        let outC = OutputCollector(limit: maxOutput)
        let errC = OutputCollector(limit: 64_000)
        let readers = DispatchGroup()
        let timedOut = AtomicFlag()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ProcessResult, Error>) in
                readers.enter() // ждём завершения процесса
                process.terminationHandler = { _ in readers.leave() }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    cont.resume(throwing: SSHError.launchFailed(error.localizedDescription))
                    return
                }
                // Закрываем свои копии записывающих концов, иначе EOF не придёт.
                try? out.fileHandleForWriting.close()
                try? err.fileHandleForWriting.close()
                if let inPipe, let input {
                    try? inPipe.fileHandleForReading.close()
                    // Запись в отдельном потоке: большой файл не должен блокировать чтение вывода.
                    DispatchQueue.global(qos: .userInitiated).async {
                        do { try inPipe.fileHandleForWriting.write(contentsOf: input) } catch {}
                        try? inPipe.fileHandleForWriting.close()
                    }
                }
                drain(out.fileHandleForReading, into: outC, group: readers)
                drain(err.fileHandleForReading, into: errC, group: readers)

                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    guard process.isRunning else { return }
                    timedOut.set()
                    process.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    }
                }
                readers.notify(queue: .global()) {
                    cont.resume(returning: ProcessResult(
                        stdout: outC.snapshot, stderr: errC.text,
                        exitCode: process.terminationStatus,
                        timedOut: timedOut.isSet, truncated: outC.truncated))
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
