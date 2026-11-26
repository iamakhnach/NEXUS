import Foundation

/// Клиент SFTP v3 поверх процесса `ssh -s … sftp` (или любого процесса, говорящего по SFTP через stdin/stdout).
/// Запросы конвейеризуются: ответы сопоставляются по номеру запроса, поэтому
/// несколько чтений/записей одного файла летят одновременно.
public final class SFTPClient: @unchecked Sendable {
    public static let chunkSize = 32 * 1024
    public static let window = 48

    private let process = Process()
    private let stdinHandle: FileHandle
    private let stdoutHandle: FileHandle
    private let stderrHandle: FileHandle
    private let writeQueue = DispatchQueue(label: "nexus.sftp.write")
    private let lock = NSLock()
    private var buffer = Data()
    private var nextID: UInt32 = 1
    private var pending: [UInt32: CheckedContinuation<SFTPResponse, Error>] = [:]
    private var closed = false
    private var stderrText = ""
    private var extensions: Set<String> = []
    private var versionContinuation: CheckedContinuation<Void, Error>?
    private var gotVersion = false

    private init(executable: String, arguments: [String], environment: [String: String]) throws {
        _ = SignalSetup.ignoreSIGPIPE
        let i = Pipe(), o = Pipe(), e = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = i
        process.standardOutput = o
        process.standardError = e
        stdinHandle = i.fileHandleForWriting
        stdoutHandle = o.fileHandleForReading
        stderrHandle = e.fileHandleForReading
        try process.run()
        stdoutHandle.readabilityHandler = { [weak self] h in
            let d = h.availableData
            self?.received(d)
        }
        stderrHandle.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self else { return }
            if d.isEmpty { h.readabilityHandler = nil; return }
            self.lock.lock()
            if self.stderrText.count < 4000 { self.stderrText += String(decoding: d, as: UTF8.self) }
            self.lock.unlock()
        }
        process.terminationHandler = { [weak self] _ in self?.fail() }
    }

    /// Запускает процесс и выполняет рукопожатие протокола.
    public static func connect(executable: String, arguments: [String], environment: [String: String],
                               timeout: TimeInterval = 20) async throws -> SFTPClient {
        let c = try SFTPClient(executable: executable, arguments: arguments, environment: environment)
        do {
            try await c.handshake(timeout: timeout)
        } catch {
            c.close()
            throw error
        }
        return c
    }

    deinit { close() }

    // MARK: Транспорт

    private func handshake(timeout: TimeInterval) async throws {
        var w = SFTPWriter()
        w.u32(3)
        send(SFTPWriter.packet(.initialize, w.data))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [self] in
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    lock.lock()
                    if gotVersion { lock.unlock(); c.resume(); return }
                    if closed { lock.unlock(); c.resume(throwing: connectionError()); return }
                    versionContinuation = c
                    lock.unlock()
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw SFTPError.protocolViolation("нет ответа на рукопожатие")
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    private func connectionError() -> Error {
        let t = stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? SFTPError.connectionLost : SSHError.connectionLost(t)
    }

    private func send(_ data: Data) {
        writeQueue.async { [weak self] in
            guard let self else { return }
            do { try self.stdinHandle.write(contentsOf: data) } catch { self.fail() }
        }
    }

    private func received(_ d: Data) {
        if d.isEmpty { fail(); return }
        lock.lock()
        buffer.append(d)
        var packets: [(UInt8, Data)] = []
        var violation = false
        while buffer.count >= 5 {
            let len = buffer.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            if len < 1 || len > 8 * 1024 * 1024 { violation = true; break }
            guard buffer.count >= 4 + len else { break }
            let type = buffer[buffer.startIndex + 4]
            let body = buffer.subdata(in: (buffer.startIndex + 5)..<(buffer.startIndex + 4 + len))
            buffer = Data(buffer.dropFirst(4 + len))
            packets.append((type, body))
        }
        lock.unlock()
        if violation { fail(); return }
        for (type, body) in packets { dispatch(type: type, body: body) }
    }

    private func dispatch(type: UInt8, body: Data) {
        if type == SFTPType.version.rawValue {
            var r = SFTPReader(body)
            _ = try? r.u32()
            var exts: Set<String> = []
            while r.remaining >= 8, let n = try? r.string(), let _ = try? r.string() { exts.insert(n) }
            lock.lock()
            extensions = exts
            gotVersion = true
            let c = versionContinuation
            versionContinuation = nil
            lock.unlock()
            c?.resume()
            return
        }
        do {
            let (id, resp) = try SFTPResponse.parse(type: type, body: body)
            lock.lock()
            let c = pending.removeValue(forKey: id)
            lock.unlock()
            c?.resume(returning: resp)
        } catch {
            fail()
        }
    }

    private func fail() {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        let p = pending
        pending = [:]
        let v = versionContinuation
        versionContinuation = nil
        let err = connectionError()
        lock.unlock()
        stdoutHandle.readabilityHandler = nil
        for (_, c) in p { c.resume(throwing: err) }
        v?.resume(throwing: err)
    }

    public var isConnected: Bool {
        lock.lock(); defer { lock.unlock() }
        return !closed
    }

    public func close() {
        stdoutHandle.readabilityHandler = nil
        stderrHandle.readabilityHandler = nil
        try? stdinHandle.close()
        if process.isRunning { process.terminate() }
        fail()
    }

    private func supports(_ ext: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return extensions.contains(ext)
    }

    private func request(_ type: SFTPType, _ build: (inout SFTPWriter) -> Void) async throws -> SFTPResponse {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<SFTPResponse, Error>) in
            lock.lock()
            if closed { lock.unlock(); c.resume(throwing: connectionError()); return }
            let id = nextID
            nextID &+= 1
            pending[id] = c
            lock.unlock()
            var w = SFTPWriter()
            w.u32(id)
            build(&w)
            send(SFTPWriter.packet(type, w.data))
        }
    }

    private func expectOK(_ r: SFTPResponse, path: String?) throws {
        switch r {
        case .status(let code, let msg):
            if code != SFTPStatusCode.ok.rawValue { throw SFTPError.status(code: code, message: msg, path: path) }
        default: throw SFTPError.protocolViolation("ожидался статус")
        }
    }

    private func status(_ code: UInt32, _ msg: String, _ path: String?) -> SFTPError {
        .status(code: code, message: msg, path: path)
    }

    // MARK: Метаданные

    public func realpath(_ path: String) async throws -> String {
        let r = try await request(.realpath) { $0.string(path) }
        switch r {
        case .names(let l):
            guard let f = l.first else { throw SFTPError.protocolViolation("пустой ответ realpath") }
            return f.name
        case .status(let c, let m): throw status(c, m, path)
        default: throw SFTPError.protocolViolation("неожиданный ответ realpath")
        }
    }

    private func attrsRequest(_ type: SFTPType, _ path: String) async throws -> SFTPAttributes {
        let r = try await request(type) { $0.string(path) }
        switch r {
        case .attrs(let a): return a
        case .status(let c, let m): throw status(c, m, path)
        default: throw SFTPError.protocolViolation("неожиданный ответ")
        }
    }

    /// Атрибуты с переходом по ссылкам.
    public func stat(_ path: String) async throws -> SFTPAttributes { try await attrsRequest(.stat, path) }
    /// Атрибуты самой записи (ссылка остаётся ссылкой).
    public func lstat(_ path: String) async throws -> SFTPAttributes { try await attrsRequest(.lstat, path) }

    public func readlink(_ path: String) async throws -> String {
        let r = try await request(.readlink) { $0.string(path) }
        switch r {
        case .names(let l):
            guard let f = l.first else { throw SFTPError.protocolViolation("пустой ответ readlink") }
            return f.name
        case .status(let c, let m): throw status(c, m, path)
        default: throw SFTPError.protocolViolation("неожиданный ответ readlink")
        }
    }

    public func setAttributes(_ path: String, _ a: SFTPAttributes) async throws {
        let r = try await request(.setstat) { $0.string(path); $0.attrs(a) }
        try expectOK(r, path: path)
    }

    public func chmod(_ path: String, mode: UInt32) async throws {
        try await setAttributes(path, SFTPAttributes(permissions: mode & 0o7777))
    }

    // MARK: Каталоги

    /// Содержимое каталога (без «.» и «..»), ссылки разрешены до типа цели.
    public func listDirectory(_ path: String) async throws -> [SFTPEntry] {
        let hr = try await request(.opendir) { $0.string(path) }
        let handle: Data
        switch hr {
        case .handle(let h): handle = h
        case .status(let c, let m): throw status(c, m, path)
        default: throw SFTPError.protocolViolation("неожиданный ответ opendir")
        }
        defer { Task { _ = try? await self.request(.close) { $0.bytes(handle) } } }
        var out: [SFTPEntry] = []
        loop: while true {
            try Task.checkCancellation()
            let r = try await request(.readdir) { $0.bytes(handle) }
            switch r {
            case .names(let list):
                for item in list where item.name != "." && item.name != ".." {
                    out.append(SFTPEntry(name: item.name, path: SFTPPath.join(path, item.name), attributes: item.attrs))
                }
            case .status(let c, let m):
                if c == SFTPStatusCode.eof.rawValue { break loop }
                throw status(c, m, path)
            default: throw SFTPError.protocolViolation("неожиданный ответ readdir")
            }
        }
        // Ссылки: узнаём цель, чтобы каталог по ссылке открывался как каталог.
        try await withThrowingTaskGroup(of: (Int, String?, SFTPFileKind?).self) { group in
            for (i, e) in out.enumerated() where e.attributes.kind == .symlink {
                group.addTask { [self] in
                    let target = try? await readlink(e.path)
                    let kind = try? await stat(e.path).kind
                    return (i, target, kind)
                }
            }
            for try await (i, t, k) in group { out[i].linkTarget = t; out[i].targetKind = k }
        }
        return out
    }

    public func makeDirectory(_ path: String, mode: UInt32 = 0o755) async throws {
        let r = try await request(.mkdir) { $0.string(path); $0.attrs(SFTPAttributes(permissions: mode)) }
        try expectOK(r, path: path)
    }

    public func removeDirectory(_ path: String) async throws {
        try expectOK(try await request(.rmdir) { $0.string(path) }, path: path)
    }

    public func removeFile(_ path: String) async throws {
        try expectOK(try await request(.remove) { $0.string(path) }, path: path)
    }

    /// Переименование без перезаписи существующего (обычный SFTP rename так и работает).
    public func rename(_ from: String, to: String) async throws {
        let r = try await request(.rename) { $0.string(from); $0.string(to) }
        try expectOK(r, path: to)
    }

    public func symlink(target: String, at path: String) async throws {
        // У OpenSSH порядок аргументов исторически перевёрнут: сначала цель, потом путь ссылки.
        let r = try await request(.symlink) { $0.string(target); $0.string(path) }
        try expectOK(r, path: path)
    }

    public func exists(_ path: String) async throws -> Bool {
        do { _ = try await lstat(path); return true } catch let e as SFTPError where e.isNotFound { return false }
    }

    /// Рекурсивное удаление: ссылки удаляются как ссылки, по ним не переходим.
    public func removeRecursively(_ path: String, onItem: (@Sendable (String) -> Void)? = nil) async throws {
        let a = try await lstat(path)
        if a.kind == .directory {
            for e in try await listDirectory(path) {
                try Task.checkCancellation()
                try await removeRecursively(e.path, onItem: onItem)
            }
            try await removeDirectory(path)
        } else {
            try await removeFile(path)
        }
        onItem?(path)
    }

    // MARK: Файлы

    public struct FileHandleToken: Sendable { let raw: Data }

    public func openFile(_ path: String, flags: SFTPOpenFlags, mode: UInt32 = 0o644) async throws -> FileHandleToken {
        let r = try await request(.open) {
            $0.string(path); $0.u32(flags.rawValue)
            $0.attrs(flags.contains(.create) ? SFTPAttributes(permissions: mode) : SFTPAttributes())
        }
        switch r {
        case .handle(let h): return FileHandleToken(raw: h)
        case .status(let c, let m): throw status(c, m, path)
        default: throw SFTPError.protocolViolation("неожиданный ответ open")
        }
    }

    public func closeFile(_ h: FileHandleToken) async {
        _ = try? await request(.close) { $0.bytes(h.raw) }
    }

    /// Читает кусок; пустые данные — конец файла.
    public func read(_ h: FileHandleToken, offset: UInt64, length: Int, path: String? = nil) async throws -> Data {
        let r = try await request(.read) { $0.bytes(h.raw); $0.u64(offset); $0.u32(UInt32(length)) }
        switch r {
        case .data(let d): return d
        case .status(let c, let m):
            if c == SFTPStatusCode.eof.rawValue { return Data() }
            throw status(c, m, path)
        default: throw SFTPError.protocolViolation("неожиданный ответ read")
        }
    }

    public func write(_ h: FileHandleToken, offset: UInt64, data: Data, path: String? = nil) async throws {
        let r = try await request(.write) { $0.bytes(h.raw); $0.u64(offset); $0.bytes(data) }
        try expectOK(r, path: path)
    }

    // MARK: Потоковая передача

    /// Скачивает файл на Mac, не держа его целиком в памяти: окно из `window` запросов по `chunkSize`.
    /// Пишет во временный файл рядом с целью и переименовывает в конце, поэтому отмена или сбой
    /// не оставляют на месте цели битый файл.
    public func download(remote: String, to local: URL, resume: Bool = false,
                         progress: @Sendable @escaping (UInt64, UInt64) -> Void) async throws {
        let attrs = try await stat(remote)
        let total = attrs.size ?? 0
        let part = local.deletingLastPathComponent().appendingPathComponent(".nexus-\(local.lastPathComponent).part")
        let fm = FileManager.default
        var start: UInt64 = 0
        if resume, let size = (try? fm.attributesOfItem(atPath: part.path))?[.size] as? UInt64, size <= total {
            start = size
        } else {
            try? fm.removeItem(at: part)
            guard fm.createFile(atPath: part.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw SFTPError.protocolViolation("не удалось создать \(part.lastPathComponent)") }
        }
        let out = try FileHandle(forWritingTo: part)
        defer { try? out.close() }
        try out.seek(toOffset: start)
        let h = try await openFile(remote, flags: .read)
        var inflight: [(offset: UInt64, task: Task<Data, Error>)] = []
        var cancelled = false
        do {
            var next = start
            var done = start
            var eof = total == 0 && start == 0 ? false : next >= total
            if total == 0 { eof = false }
            while true {
                try Task.checkCancellation()
                while !eof, inflight.count < Self.window {
                    let off = next
                    inflight.append((off, Task { try await self.read(h, offset: off, length: Self.chunkSize, path: remote) }))
                    next += UInt64(Self.chunkSize)
                    if total > 0, next >= total { eof = true }
                }
                guard !inflight.isEmpty else { break }
                let item = inflight.removeFirst()
                let d = try await item.task.value
                if d.isEmpty { eof = true; inflight.forEach { $0.task.cancel() }; inflight.removeAll(); break }
                guard item.offset == done else { throw SFTPError.protocolViolation("нарушен порядок чтения") }
                if d.count < Self.chunkSize, item.offset + UInt64(d.count) < total {
                    // Сервер вернул меньше запрошенного: повторяем с нужного места.
                    inflight.forEach { $0.task.cancel() }
                    inflight.removeAll()
                    try out.write(contentsOf: d)
                    done += UInt64(d.count)
                    next = done
                    eof = false
                    progress(done, total)
                    continue
                }
                try out.write(contentsOf: d)
                done += UInt64(d.count)
                progress(done, max(total, done))
            }
        } catch {
            cancelled = true
            inflight.forEach { $0.task.cancel() }
            await closeFile(h)
            if error is CancellationError || (error as? SFTPError) == .cancelled {
                try? fm.removeItem(at: part)
                throw SFTPError.cancelled
            }
            // Сбой сети: частичный файл оставляем для докачки.
            throw error
        }
        _ = cancelled
        await closeFile(h)
        try out.synchronize()
        try out.close()
        if fm.fileExists(atPath: local.path) { try fm.removeItem(at: local) }
        try fm.moveItem(at: part, to: local)
        if let m = attrs.modifyTime { try? fm.setAttributes([.modificationDate: m], ofItemAtPath: local.path) }
        if let p = attrs.permissions { try? fm.setAttributes([.posixPermissions: Int(p & 0o777)], ofItemAtPath: local.path) }
    }

    /// Загружает файл с Mac. Данные пишутся во временный файл на сервере и переименовываются в конце.
    public func upload(local: URL, remote: String, overwrite: Bool,
                       progress: @Sendable @escaping (UInt64, UInt64) -> Void) async throws {
        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: local.path)
        let total = (attrs[.size] as? UInt64) ?? 0
        let mode = UInt32((attrs[.posixPermissions] as? Int) ?? 0o644)
        if !overwrite, try await exists(remote) {
            throw SFTPError.status(code: SFTPStatusCode.failure.rawValue, message: "файл уже существует", path: remote)
        }
        let tmp = SFTPPath.join(SFTPPath.parent(remote), ".nexus-upload-\(UUID().uuidString.prefix(8)).part")
        let input = try FileHandle(forReadingFrom: local)
        defer { try? input.close() }
        let h = try await openFile(tmp, flags: [.write, .create, .exclusive], mode: mode & 0o777 | 0o600)
        var inflight: [Task<Void, Error>] = []
        do {
            var offset: UInt64 = 0
            var acked: UInt64 = 0
            while true {
                try Task.checkCancellation()
                let chunk = try input.read(upToCount: Self.chunkSize) ?? Data()
                if chunk.isEmpty { break }
                let off = offset
                offset += UInt64(chunk.count)
                inflight.append(Task { try await self.write(h, offset: off, data: chunk, path: remote) })
                if inflight.count >= Self.window {
                    try await inflight.removeFirst().value
                    acked += UInt64(Self.chunkSize)
                    progress(min(acked, total), total)
                }
            }
            for t in inflight { try await t.value }
            inflight.removeAll()
            progress(total, total)
            try expectOK(try await request(.fsetstat) { $0.bytes(h.raw); $0.attrs(SFTPAttributes(permissions: mode & 0o7777)) }, path: remote)
            await closeFile(h)
        } catch {
            inflight.forEach { $0.cancel() }
            for t in inflight { _ = try? await t.value }
            await closeFile(h)
            try? await removeFile(tmp)
            if error is CancellationError { throw SFTPError.cancelled }
            throw error
        }
        do {
            if overwrite, try await exists(remote) {
                if supports("posix-rename@openssh.com") {
                    try expectOK(try await request(.extended) {
                        $0.string("posix-rename@openssh.com"); $0.string(tmp); $0.string(remote)
                    }, path: remote)
                } else {
                    try await removeFile(remote)
                    try await rename(tmp, to: remote)
                }
            } else {
                try await rename(tmp, to: remote)
            }
        } catch {
            try? await removeFile(tmp)
            throw error
        }
        if let m = attrs[.modificationDate] as? Date {
            try? await setAttributes(remote, SFTPAttributes(accessTime: m, modifyTime: m))
        }
    }

    /// Копия на сервере (через этот канал: данные идут через Mac, но не хранятся целиком).
    public func copyFile(from: String, to: String, overwrite: Bool,
                         progress: @Sendable @escaping (UInt64, UInt64) -> Void) async throws {
        let a = try await stat(from)
        let total = a.size ?? 0
        if !overwrite, try await exists(to) {
            throw SFTPError.status(code: SFTPStatusCode.failure.rawValue, message: "файл уже существует", path: to)
        }
        let src = try await openFile(from, flags: .read)
        let dst: FileHandleToken
        do {
            dst = try await openFile(to, flags: [.write, .create, .truncate], mode: (a.permissions ?? 0o644) & 0o777)
        } catch { await closeFile(src); throw error }
        do {
            var off: UInt64 = 0
            while true {
                try Task.checkCancellation()
                let d = try await read(src, offset: off, length: Self.chunkSize, path: from)
                if d.isEmpty { break }
                try await write(dst, offset: off, data: d, path: to)
                off += UInt64(d.count)
                progress(off, max(total, off))
            }
        } catch {
            await closeFile(src); await closeFile(dst)
            try? await removeFile(to)
            if error is CancellationError { throw SFTPError.cancelled }
            throw error
        }
        await closeFile(src); await closeFile(dst)
        if let p = a.permissions { try? await chmod(to, mode: p) }
    }
}

/// Пути на сервере: всегда «/», без зависимости от локальных правил.
public enum SFTPPath {
    public static func join(_ base: String, _ name: String) -> String {
        if base.hasSuffix("/") { return base + name }
        return base + "/" + name
    }

    public static func parent(_ path: String) -> String {
        guard path != "/" else { return "/" }
        var p = path
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        guard let i = p.lastIndex(of: "/") else { return "." }
        let head = String(p[p.startIndex..<i])
        return head.isEmpty ? "/" : head
    }

    public static func lastComponent(_ path: String) -> String {
        if path == "/" { return "/" }
        var p = path
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        guard let i = p.lastIndex(of: "/") else { return p }
        return String(p[p.index(after: i)...])
    }

    /// Нормализация без обращения к серверу: убирает «.», «..» и повторные «/».
    public static func normalize(_ path: String) -> String {
        var parts: [Substring] = []
        for c in path.split(separator: "/", omittingEmptySubsequences: true) {
            if c == "." { continue }
            if c == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
            parts.append(c)
        }
        return "/" + parts.joined(separator: "/")
    }

    /// Имя файла допустимо для создания/переименования: непустое, без «/» и нулевого байта, не «.»/«..».
    public static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    /// Свободное имя для копии: «имя копия», «имя копия 2»…
    public static func uniqueName(_ name: String, existing: Set<String>) -> String {
        if !existing.contains(name) { return name }
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        var i = 1
        while true {
            let suffix = i == 1 ? " копия" : " копия \(i)"
            let candidate = ext.isEmpty ? base + suffix : base + suffix + "." + ext
            if !existing.contains(candidate) { return candidate }
            i += 1
        }
    }
}
