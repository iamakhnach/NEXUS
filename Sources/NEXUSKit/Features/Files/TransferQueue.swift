import Foundation
import Combine

public enum TransferDirection: String, Sendable {
    case upload, download, copy
}

public enum TransferState: Equatable, Sendable {
    case queued, running, done
    case failed(String)
    case cancelled

    public var isFinished: Bool {
        switch self { case .done, .failed, .cancelled: return true; default: return false }
    }
}

/// Как поступать, если файл на месте назначения уже есть.
public enum ConflictPolicy: Sendable {
    case overwrite, keepBoth, skip
}

public enum TransferJob: Sendable {
    /// Загрузить файл или папку с Mac в удалённую папку.
    case upload(local: URL, remoteDir: String, policy: ConflictPolicy)
    /// Скачать файл или папку в локальную папку.
    case download(remote: String, isDirectory: Bool, localDir: URL, policy: ConflictPolicy)
    /// Копия внутри сервера в другую папку.
    case copy(remote: String, isDirectory: Bool, remoteDir: String, policy: ConflictPolicy)

    var direction: TransferDirection {
        switch self { case .upload: return .upload; case .download: return .download; case .copy: return .copy }
    }
}

/// Одна запись очереди. Прогресс обновляется в самой записи, список целиком не перерисовывается.
@MainActor
public final class TransferItem: ObservableObject, Identifiable {
    public nonisolated let id = UUID()
    public let job: TransferJob
    public let name: String
    public var direction: TransferDirection { job.direction }
    @Published public internal(set) var state: TransferState = .queued
    @Published public internal(set) var done: UInt64 = 0
    @Published public internal(set) var total: UInt64 = 0
    @Published public internal(set) var speed: Double = 0
    @Published public internal(set) var attempt = 0
    @Published public internal(set) var currentFile = ""

    var task: Task<Void, Never>?
    private var samples: [(Date, UInt64)] = []

    init(job: TransferJob, name: String) {
        self.job = job
        self.name = name
    }

    public var fraction: Double { total == 0 ? (state == .done ? 1 : 0) : min(1, Double(done) / Double(total)) }

    /// Оставшееся время по скорости за последние секунды.
    public var eta: TimeInterval? {
        guard state == .running, speed > 1, total > done else { return nil }
        return Double(total - done) / speed
    }

    func record(_ bytes: UInt64) {
        done = bytes
        let now = Date()
        samples.append((now, bytes))
        samples.removeAll { now.timeIntervalSince($0.0) > 4 }
        if let first = samples.first, let last = samples.last, last.0.timeIntervalSince(first.0) > 0.2, last.1 >= first.1 {
            speed = Double(last.1 - first.1) / last.0.timeIntervalSince(first.0)
        }
    }

    func resetMeasure() { samples = []; speed = 0 }
}

/// Очередь передач: ограниченное число одновременных, отмена, повтор, автоповтор при потере связи.
@MainActor
public final class TransferQueue: ObservableObject {
    @Published public private(set) var items: [TransferItem] = []
    public var maxConcurrent = 2
    public var maxAutoRetries = 3
    public var retryDelays: [Double] = [2, 5, 10]
    /// Вызывается, когда запись завершилась (успешно или нет): интерфейс обновляет список файлов.
    public var onFinished: ((TransferItem) -> Void)?
    /// Для индикатора «Операции» в верхней панели.
    public var onActiveCountChange: ((Int) -> Void)?

    private let clientProvider: @Sendable () async throws -> SFTPClient

    public init(clientProvider: @escaping @Sendable () async throws -> SFTPClient) {
        self.clientProvider = clientProvider
    }

    public var activeCount: Int { items.filter { !$0.state.isFinished }.count }

    @discardableResult
    public func enqueue(_ job: TransferJob) -> TransferItem {
        let name: String
        switch job {
        case .upload(let l, _, _): name = l.lastPathComponent
        case .download(let r, _, _, _), .copy(let r, _, _, _): name = SFTPPath.lastComponent(r)
        }
        let item = TransferItem(job: job, name: name)
        items.append(item)
        pump()
        notify()
        return item
    }

    public func cancel(_ item: TransferItem) {
        if item.state == .queued {
            item.state = .cancelled
            notify()
            onFinished?(item)
        } else if item.state == .running {
            item.task?.cancel()
        }
    }

    public func cancelAll() { items.forEach { cancel($0) } }

    public func retry(_ item: TransferItem) {
        guard case .failed = item.state else {
            if item.state == .cancelled { item.state = .queued; item.done = 0; pump(); notify() }
            return
        }
        item.state = .queued
        item.done = 0
        item.attempt = 0
        pump()
        notify()
    }

    public func clearFinished() {
        items.removeAll { $0.state.isFinished }
        notify()
    }

    private func notify() { onActiveCountChange?(activeCount) }

    private func pump() {
        let running = items.filter { $0.state == .running }.count
        var free = maxConcurrent - running
        for item in items where item.state == .queued && free > 0 {
            free -= 1
            start(item)
        }
    }

    private func start(_ item: TransferItem) {
        item.state = .running
        item.resetMeasure()
        item.task = Task { [weak self] in
            guard let self else { return }
            await self.run(item)
        }
    }

    private func run(_ item: TransferItem) async {
        var attempt = 0
        while true {
            do {
                let client = try await clientProvider()
                try await TransferRunner.perform(item.job, client: client, resume: attempt > 0,
                                                 report: { [weak item] done, total, file in
                    Task { @MainActor in
                        guard let item else { return }
                        item.total = max(item.total, total)
                        item.record(done)
                        if let file { item.currentFile = file }
                    }
                })
                item.state = .done
                item.done = max(item.done, item.total)
                break
            } catch {
                if error is CancellationError || (error as? SFTPError) == .cancelled || Task.isCancelled {
                    item.state = .cancelled
                    break
                }
                if TransferRunner.isRetryable(error), attempt < maxAutoRetries {
                    let delay = retryDelays[min(attempt, retryDelays.count - 1)]
                    attempt += 1
                    item.attempt = attempt
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    if Task.isCancelled { item.state = .cancelled; break }
                    continue
                }
                item.state = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                break
            }
        }
        item.speed = 0
        item.task = nil
        notify()
        onFinished?(item)
        pump()
    }
}

/// Выполнение одной задачи: файлы и папки целиком, с учётом политики конфликтов.
enum TransferRunner {
    typealias Report = @Sendable (_ done: UInt64, _ total: UInt64, _ file: String?) -> Void

    /// Потеря соединения и обрывы канала повторяем; ошибки прав, «нет файла» и т. п. — нет.
    static func isRetryable(_ error: Error) -> Bool {
        if let e = error as? SFTPError {
            switch e {
            case .connectionLost: return true
            case .status(let code, _, _): return code == SFTPStatusCode.connectionLost.rawValue || code == SFTPStatusCode.noConnection.rawValue
            default: return false
            }
        }
        return error is SSHError
    }

    static func perform(_ job: TransferJob, client: SFTPClient, resume: Bool, report: @escaping Report) async throws {
        switch job {
        case .upload(let local, let remoteDir, let policy):
            try await upload(local: local, remoteDir: remoteDir, policy: policy, client: client, report: report)
        case .download(let remote, let isDir, let localDir, let policy):
            try await download(remote: remote, isDirectory: isDir, localDir: localDir, policy: policy, client: client, resume: resume, report: report)
        case .copy(let remote, let isDir, let remoteDir, let policy):
            try await copy(remote: remote, isDirectory: isDir, remoteDir: remoteDir, policy: policy, client: client, report: report)
        }
    }

    // MARK: Загрузка

    private static func localSize(_ url: URL) -> (files: [(URL, String, UInt64)], dirs: [String], total: UInt64) {
        let fm = FileManager.default
        var files: [(URL, String, UInt64)] = []
        var dirs: [String] = []
        var total: UInt64 = 0
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return ([], [], 0) }
        if !isDir.boolValue {
            let s = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? UInt64) ?? 0
            return ([(url, "", s)], [], s)
        }
        dirs.append("")
        let skipPrefixes: [String] = []
        for rel in ((try? fm.subpathsOfDirectory(atPath: url.path)) ?? []).sorted() {
            if skipPrefixes.contains(where: { rel.hasPrefix($0) }) { continue }
            let u = url.appendingPathComponent(rel)
            guard let at = try? fm.attributesOfItem(atPath: u.path) else { continue }
            let type = at[.type] as? FileAttributeType
            if type == .typeSymbolicLink { continue }   // ссылки не загружаем: данные не дублируем
            if type == .typeDirectory { dirs.append(rel) }
            else if type == .typeRegular {
                let s = (at[.size] as? UInt64) ?? 0
                files.append((u, rel, s)); total += s
            }
        }
        _ = skipPrefixes.count
        return (files, dirs, total)
    }

    private static func resolveTarget(_ name: String, in dir: String, policy: ConflictPolicy, client: SFTPClient) async throws -> String? {
        let target = SFTPPath.join(dir, name)
        guard try await client.exists(target) else { return target }
        switch policy {
        case .overwrite: return target
        case .skip: return nil
        case .keepBoth:
            let names = Set(try await client.listDirectory(dir).map(\.name))
            return SFTPPath.join(dir, SFTPPath.uniqueName(name, existing: names))
        }
    }

    static func upload(local: URL, remoteDir: String, policy: ConflictPolicy, client: SFTPClient, report: @escaping Report) async throws {
        let scan = localSize(local)
        guard let root = try await resolveTarget(local.lastPathComponent, in: remoteDir, policy: policy, client: client) else {
            report(scan.total, scan.total, nil); return
        }
        let isDir = !scan.dirs.isEmpty
        var base: UInt64 = 0
        let total = scan.total
        report(0, total, nil)
        if isDir {
            for d in scan.dirs.sorted(by: { $0.count < $1.count }) {
                let p = d.isEmpty ? root : SFTPPath.join(root, d)
                if !(try await client.exists(p)) { try await client.makeDirectory(p, mode: 0o755) }
            }
        }
        for (url, rel, size) in scan.files {
            try Task.checkCancellation()
            let dest = rel.isEmpty ? root : SFTPPath.join(root, rel)
            let b = base
            report(b, total, url.lastPathComponent)
            try await client.upload(local: url, remote: dest, overwrite: true) { done, _ in
                report(b + done, total, nil)
            }
            base += size
        }
        report(total, total, nil)
    }

    // MARK: Скачивание

    private static func remoteTree(_ path: String, client: SFTPClient) async throws -> (files: [(String, String, UInt64)], dirs: [String], total: UInt64) {
        var files: [(String, String, UInt64)] = []
        var dirs: [String] = [""]
        var total: UInt64 = 0
        func walk(_ dir: String, _ rel: String) async throws {
            for e in try await client.listDirectory(dir) {
                try Task.checkCancellation()
                let r = rel.isEmpty ? e.name : rel + "/" + e.name
                if e.attributes.kind == .directory {
                    dirs.append(r)
                    try await walk(e.path, r)
                } else if e.attributes.kind == .file || (e.attributes.kind == .symlink && e.targetKind == .file) {
                    let s = (try? await client.stat(e.path).size) ?? e.attributes.size ?? 0
                    files.append((e.path, r, s)); total += s
                }
            }
        }
        try await walk(path, "")
        return (files, dirs, total)
    }

    private static func localTarget(_ name: String, in dir: URL, policy: ConflictPolicy) -> URL? {
        let fm = FileManager.default
        let target = dir.appendingPathComponent(name)
        guard fm.fileExists(atPath: target.path) else { return target }
        switch policy {
        case .overwrite: return target
        case .skip: return nil
        case .keepBoth:
            let names = Set((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
            return dir.appendingPathComponent(SFTPPath.uniqueName(name, existing: names))
        }
    }

    static func download(remote: String, isDirectory: Bool, localDir: URL, policy: ConflictPolicy,
                         client: SFTPClient, resume: Bool, report: @escaping Report) async throws {
        let name = SFTPPath.lastComponent(remote)
        guard let target = localTarget(name, in: localDir, policy: policy) else {
            report(0, 0, nil); return
        }
        if !isDirectory {
            let total = (try await client.stat(remote).size) ?? 0
            report(0, total, name)
            try await client.download(remote: remote, to: target, resume: resume) { done, t in report(done, max(t, total), nil) }
            return
        }
        let tree = try await remoteTree(remote, client: client)
        let fm = FileManager.default
        report(0, tree.total, nil)
        for d in tree.dirs.sorted(by: { $0.count < $1.count }) {
            let u = d.isEmpty ? target : target.appendingPathComponent(d)
            try fm.createDirectory(at: u, withIntermediateDirectories: true)
        }
        var base: UInt64 = 0
        for (path, rel, size) in tree.files {
            try Task.checkCancellation()
            let b = base
            report(b, tree.total, rel)
            try await client.download(remote: path, to: target.appendingPathComponent(rel), resume: false) { done, _ in
                report(b + done, tree.total, nil)
            }
            base += size
        }
        report(tree.total, tree.total, nil)
    }

    // MARK: Копирование на сервере

    static func copy(remote: String, isDirectory: Bool, remoteDir: String, policy: ConflictPolicy,
                     client: SFTPClient, report: @escaping Report) async throws {
        let name = SFTPPath.lastComponent(remote)
        guard SFTPPath.normalize(remoteDir) != SFTPPath.normalize(remote),
              !SFTPPath.normalize(remoteDir).hasPrefix(SFTPPath.normalize(remote) + "/") else {
            throw SFTPError.status(code: SFTPStatusCode.failure.rawValue, message: "нельзя скопировать папку в саму себя", path: remote)
        }
        guard let target = try await resolveTarget(name, in: remoteDir, policy: policy, client: client) else {
            report(0, 0, nil); return
        }
        if !isDirectory {
            let total = (try await client.stat(remote).size) ?? 0
            report(0, total, name)
            try await client.copyFile(from: remote, to: target, overwrite: policy == .overwrite) { done, t in report(done, max(t, total), nil) }
            return
        }
        let tree = try await remoteTree(remote, client: client)
        report(0, tree.total, nil)
        for d in tree.dirs.sorted(by: { $0.count < $1.count }) {
            let p = d.isEmpty ? target : SFTPPath.join(target, d)
            if !(try await client.exists(p)) { try await client.makeDirectory(p, mode: 0o755) }
        }
        var base: UInt64 = 0
        for (path, rel, size) in tree.files {
            try Task.checkCancellation()
            let b = base
            report(b, tree.total, rel)
            try await client.copyFile(from: path, to: SFTPPath.join(target, rel), overwrite: true) { done, _ in report(b + done, tree.total, nil) }
            base += size
        }
        report(tree.total, tree.total, nil)
    }
}
