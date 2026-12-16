import Foundation
import CSSH2
#if canImport(Android)
import Android
#endif

/// Состояние передачи файла. Kotlin опрашивает его по идентификатору.
final class Transfer: @unchecked Sendable {
    private let lock = NSLock()
    private var _done: Int64 = 0
    private var _total: Int64 = 0
    private var _finished = false
    private var _error: String?
    private var _cancel = false
    var done: Int64 { lock.lock(); defer { lock.unlock() }; return _done }
    var total: Int64 { lock.lock(); defer { lock.unlock() }; return _total }
    var finished: Bool { lock.lock(); defer { lock.unlock() }; return _finished }
    var error: String? { lock.lock(); defer { lock.unlock() }; return _error }
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancel }
    func add(_ n: Int) { lock.lock(); _done += Int64(n); lock.unlock() }
    func setTotal(_ n: Int64) { lock.lock(); _total = n; lock.unlock() }
    func finish(_ e: String?) { lock.lock(); _finished = true; _error = e; lock.unlock() }
    func cancel() { lock.lock(); _cancel = true; lock.unlock() }
}

struct SFTPEntry: Encodable {
    var name: String
    var isDir: Bool
    var isLink: Bool
    var size: Int64
    var mtime: Int64
    var mode: Int
    var uid: Int
    var gid: Int
}

extension SSHConn {
    private func sftpFail(_ what: String) -> SSHFail {
        var code: UInt = 0
        if let s = sftp { code = libssh2_sftp_last_error(s) }
        let text: String
        switch code {
        case 2: text = "не найдено"
        case 3: text = "нет доступа"
        case 4: text = "ошибка на сервере"
        case 8: text = "операция не поддерживается"
        case 11: text = "уже существует"
        case 12: text = "защита от записи"
        case 14: text = "нет места"
        default: text = "код \(code)"
        }
        return SSHFail(code: "sftp", message: "\(what): \(text)", extra: ["sftpCode": String(code)])
    }

    func ensureSFTP() throws -> OpaquePointer {
        sftpLock.lock(); defer { sftpLock.unlock() }
        if let s = sftp { return s }
        guard alive, let sess = session else { throw SSHFail(code: "lost", message: "Нет соединения") }
        let deadline = Date().addingTimeInterval(20)
        while true {
            big.lock(); let h = libssh2_sftp_init(sess); let err = h == nil ? libssh2_session_last_errno(sess) : 0; big.unlock()
            if let h { sftp = h; return h }
            if err != EAGAIN_CODE { throw SSHFail(code: "sftp", message: "Не удалось открыть SFTP (\(err)): на сервере может быть отключён sftp-subsystem") }
            if Date() > deadline { throw SSHFail(code: "timeout", message: "Таймаут SFTP") }
            waitSocket(100)
        }
    }

    private func openHandle(_ path: String, dir: Bool, flags: UInt, mode: Int) throws -> OpaquePointer {
        let s = try ensureSFTP()
        let deadline = Date().addingTimeInterval(30)
        while true {
            big.lock()
            let h = dir ? nx_sftp_opendir(s, path) : nx_sftp_open(s, path, flags, mode)
            let err = h == nil ? libssh2_session_last_errno(session) : 0
            big.unlock()
            if let h { return h }
            if err != EAGAIN_CODE { throw sftpFail(dir ? "Не удалось открыть каталог" : "Не удалось открыть файл") }
            if Date() > deadline { throw SSHFail(code: "timeout", message: "Таймаут SFTP") }
            waitSocket(100)
        }
    }

    private func closeHandle(_ h: OpaquePointer) { _ = try? retry(deadline: Date().addingTimeInterval(5)) { _ in nx_sftp_close(h) } }

    private func entry(name: String, _ a: LIBSSH2_SFTP_ATTRIBUTES) -> SFTPEntry {
        let hasPerm = a.flags & UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS) != 0
        let mode = hasPerm ? Int(a.permissions) : 0
        let fmt = mode & 0o170000
        return SFTPEntry(name: name, isDir: fmt == 0o040000, isLink: fmt == 0o120000,
                         size: a.flags & UInt(LIBSSH2_SFTP_ATTR_SIZE) != 0 ? Int64(a.filesize) : 0,
                         mtime: a.flags & UInt(LIBSSH2_SFTP_ATTR_ACMODTIME) != 0 ? Int64(a.mtime) : 0,
                         mode: mode & 0o7777, uid: Int(a.uid), gid: Int(a.gid))
    }

    func sftpList(_ path: String) throws -> [SFTPEntry] {
        let h = try openHandle(path, dir: true, flags: 0, mode: 0)
        defer { closeHandle(h) }
        var out: [SFTPEntry] = []
        var buf = [CChar](repeating: 0, count: 2048)
        while true {
            var attrs = LIBSSH2_SFTP_ATTRIBUTES()
            let rc = try retry(deadline: Date().addingTimeInterval(30)) { _ in Int32(nx_sftp_readdir(h, &buf, buf.count, &attrs)) }
            if rc == 0 { break }
            if rc < 0 { throw sftpFail("Не удалось прочитать каталог") }
            let name = String(cString: buf)
            if name == "." || name == ".." { continue }
            out.append(entry(name: name, attrs))
        }
        return out
    }

    func sftpStat(_ path: String, link: Bool = false) throws -> SFTPEntry {
        let s = try ensureSFTP()
        var a = LIBSSH2_SFTP_ATTRIBUTES()
        let rc = try retry(deadline: Date().addingTimeInterval(20)) { _ in nx_sftp_stat(s, path, &a, link ? 1 : 0) }
        if rc != 0 { throw sftpFail("Не удалось получить сведения") }
        return entry(name: (path as NSString).lastPathComponent, a)
    }

    func sftpRealpath(_ path: String) throws -> String {
        let s = try ensureSFTP()
        var out = [CChar](repeating: 0, count: 4096)
        let rc = try retry(deadline: Date().addingTimeInterval(20)) { _ in nx_sftp_realpath(s, path, &out, UInt32(out.count)) }
        if rc < 0 { throw sftpFail("Не удалось определить путь") }
        return String(cString: out)
    }

    func sftpSimple(_ what: String, _ op: (OpaquePointer) -> Int32) throws {
        let s = try ensureSFTP()
        let rc = try retry(deadline: Date().addingTimeInterval(30)) { _ in op(s) }
        if rc != 0 { throw sftpFail(what) }
    }

    func sftpMkdir(_ p: String) throws { try sftpSimple("Не удалось создать каталог") { nx_sftp_mkdir($0, p, 0o755) } }
    func sftpRename(_ a: String, _ b: String) throws { try sftpSimple("Не удалось переименовать") { nx_sftp_rename($0, a, b) } }
    func sftpChmod(_ p: String, _ mode: Int) throws { try sftpSimple("Не удалось изменить права") { nx_sftp_chmod($0, p, UInt(mode)) } }

    func sftpDelete(_ p: String, recursive: Bool) throws {
        let st = try sftpStat(p, link: true)
        if st.isDir && !st.isLink {
            if recursive {
                for e in try sftpList(p) { try sftpDelete(p.hasSuffix("/") ? p + e.name : p + "/" + e.name, recursive: true) }
            }
            try sftpSimple("Не удалось удалить каталог") { nx_sftp_rmdir($0, p) }
        } else {
            try sftpSimple("Не удалось удалить файл") { nx_sftp_unlink($0, p) }
        }
    }

    /// Читает небольшой файл целиком (для просмотра).
    func sftpReadAll(_ path: String, limit: Int) throws -> (data: Data, truncated: Bool) {
        let h = try openHandle(path, dir: false, flags: UInt(LIBSSH2_FXF_READ), mode: 0)
        defer { closeHandle(h) }
        var out = Data(); var buf = [CChar](repeating: 0, count: 32768)
        while out.count < limit {
            let n = Int(try retry(deadline: Date().addingTimeInterval(60)) { _ in Int32(nx_sftp_read(h, &buf, min(buf.count, limit - out.count))) })
            if n <= 0 { return (out, false) }
            buf.withUnsafeBytes { out.append($0.bindMemory(to: UInt8.self).baseAddress!, count: n) }
        }
        return (out, true)
    }

    /// Скачивание в файловый дескриптор (его открыл Kotlin через SAF). Дескриптор закрывается здесь.
    func sftpDownload(_ remote: String, fd: Int32, transfer: Transfer) {
        defer { _ = nx_close_fd(fd) }
        do {
            if let st = try? sftpStat(remote) { transfer.setTotal(st.size) }
            let h = try openHandle(remote, dir: false, flags: UInt(LIBSSH2_FXF_READ), mode: 0)
            defer { closeHandle(h) }
            var buf = [CChar](repeating: 0, count: 128 * 1024)
            while !transfer.cancelled {
                let n = Int(try retry(deadline: Date().addingTimeInterval(120)) { _ in Int32(nx_sftp_read(h, &buf, buf.count)) })
                if n < 0 { throw sftpFail("Ошибка чтения") }
                if n == 0 { break }
                var off = 0
                while off < n {
                    let w = buf.withUnsafeBytes { nx_write_fd(fd, $0.baseAddress!.advanced(by: off), n - off) }
                    if w <= 0 { throw SSHFail(code: "local", message: "Не удалось записать локальный файл") }
                    off += w
                }
                transfer.add(n)
            }
            transfer.finish(transfer.cancelled ? "cancelled" : nil)
        } catch let e as SSHFail { transfer.finish(e.message) } catch { transfer.finish("\(error)") }
    }

    func sftpUpload(fd: Int32, size: Int64, remote: String, transfer: Transfer) {
        defer { _ = nx_close_fd(fd) }
        do {
            transfer.setTotal(size)
            let flags = UInt(LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT | LIBSSH2_FXF_TRUNC)
            let h = try openHandle(remote, dir: false, flags: flags, mode: 0o644)
            defer { closeHandle(h) }
            var buf = [CChar](repeating: 0, count: 128 * 1024)
            while !transfer.cancelled {
                let n = buf.withUnsafeMutableBytes { nx_read_fd(fd, $0.baseAddress!, $0.count) }
                if n < 0 { throw SSHFail(code: "local", message: "Не удалось прочитать локальный файл") }
                if n == 0 { break }
                var off = 0
                while off < n {
                    let w = Int(try retry(deadline: Date().addingTimeInterval(120)) { _ in buf.withUnsafeBufferPointer { p in Int32(nx_sftp_write(h, p.baseAddress!.advanced(by: off), n - off)) } })
                    if w < 0 { throw sftpFail("Ошибка записи") }
                    off += w
                }
                transfer.add(n)
            }
            transfer.finish(transfer.cancelled ? "cancelled" : nil)
        } catch let e as SSHFail { transfer.finish(e.message) } catch { transfer.finish("\(error)") }
    }
}
