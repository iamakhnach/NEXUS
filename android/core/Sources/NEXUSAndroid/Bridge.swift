import Foundation
import CJNI
import CSSH2
import NEXUSLogic

/// Реестр соединений, оболочек и передач. Все вызовы из Kotlin приходят сюда через JNI.
final class Registry: @unchecked Sendable {
    static let shared = Registry()
    private let lock = NSLock()
    private var nextID = 1
    var conns: [Int: SSHConn] = [:]
    var shells: [Int: ShellSession] = [:]
    var transfers: [Int: Transfer] = [:]

    func newID() -> Int { lock.lock(); defer { lock.unlock() }; nextID += 1; return nextID }
    func conn(_ id: Int) -> SSHConn? { lock.lock(); defer { lock.unlock() }; return conns[id] }
    func shell(_ id: Int) -> ShellSession? { lock.lock(); defer { lock.unlock() }; return shells[id] }
    func transfer(_ id: Int) -> Transfer? { lock.lock(); defer { lock.unlock() }; return transfers[id] }
    func set(conn: SSHConn) { lock.lock(); conns[conn.id] = conn; lock.unlock() }
    func set(shell: ShellSession) { lock.lock(); shells[shell.id] = shell; lock.unlock() }
    func set(transfer: Transfer, id: Int) { lock.lock(); transfers[id] = transfer; lock.unlock() }
    func removeConn(_ id: Int) -> SSHConn? { lock.lock(); defer { lock.unlock() }; return conns.removeValue(forKey: id) }
    func removeShell(_ id: Int) -> ShellSession? { lock.lock(); defer { lock.unlock() }; return shells.removeValue(forKey: id) }
    func removeTransfer(_ id: Int) { lock.lock(); transfers[id] = nil; lock.unlock() }
    func shells(of conn: SSHConn) -> [ShellSession] { lock.lock(); defer { lock.unlock() }; return shells.values.filter { $0.conn === conn } }
}

enum Bridge {
    static func jsonData(_ obj: Any) -> [UInt8] {
        let d = (try? JSONSerialization.data(withJSONObject: obj, options: [.fragmentsAllowed])) ?? Data("{}".utf8)
        return [UInt8](d)
    }

    static func fail(_ e: Error) -> [UInt8] {
        if let f = e as? SSHFail {
            var o: [String: Any] = ["error": f.message, "code": f.code]
            for (k, v) in f.extra { o[k] = v }
            return jsonData(o)
        }
        return jsonData(["error": "\(e)", "code": "internal"])
    }

    static func encodable<T: Encodable>(_ v: T) -> [UInt8] {
        let enc = JSONEncoder()
        return [UInt8]((try? enc.encode(v)) ?? Data("{}".utf8))
    }

    static func handle(_ method: String, _ payload: [UInt8]) -> [UInt8] {
        let args = (try? JSONSerialization.jsonObject(with: Data(payload))) as? [String: Any] ?? [:]
        func str(_ k: String) -> String { args[k] as? String ?? "" }
        func opt(_ k: String) -> String? { args[k] as? String }
        func int(_ k: String) -> Int { (args[k] as? NSNumber)?.intValue ?? 0 }
        func dbl(_ k: String) -> Double { (args[k] as? NSNumber)?.doubleValue ?? 0 }
        func bool(_ k: String) -> Bool { (args[k] as? NSNumber)?.boolValue ?? false }
        let reg = Registry.shared

        do {
            switch method {
            case "core.init":
                if !str("strings").isEmpty { L10n.load(path: str("strings")) }
                nx_ignore_sigpipe()
                return jsonData(["ok": true, "version": "android-core-1"])

            case "knownhosts.add":
                try KnownHosts.add(file: str("file"), host: str("host"), port: int("port"), keyType: str("keyType"), keyBase64: str("key"))
                return jsonData(["ok": true])
            case "knownhosts.remove":
                KnownHosts.remove(file: str("file"), host: str("host"), port: int("port"))
                return jsonData(["ok": true])

            // MARK: SSH
            case "ssh.connect":
                let c = SSHConn(id: reg.newID())
                let p = SSHConn.Params(
                    host: str("host"), port: int("port") == 0 ? 22 : int("port"), user: str("user"),
                    password: opt("password"), privateKey: opt("privateKey"), passphrase: opt("passphrase"),
                    knownHostsPath: str("knownHosts"), connectTimeout: dbl("timeout") > 0 ? dbl("timeout") : 20,
                    extra: (args["extra"] as? [String]) ?? [])
                try c.connect(p)
                reg.set(conn: c)
                return jsonData(["id": c.id])

            case "ssh.state":
                guard let c = reg.conn(int("id")) else { return jsonData(["alive": false, "error": "нет соединения"]) }
                return jsonData(["alive": c.alive, "error": (c.lastError.map { $0 as Any } ?? NSNull())])

            case "ssh.exec":
                guard let c = reg.conn(int("id")) else { throw SSHFail(code: "lost", message: "Нет соединения") }
                let input = opt("input").flatMap { Data(base64Encoded: $0) }
                let r = try c.exec(str("command"), input: input, timeout: dbl("timeout") > 0 ? dbl("timeout") : 30,
                                   maxOutput: int("maxOutput") > 0 ? int("maxOutput") : 4_000_000)
                if r.exitCode == 255 && r.stdout.isEmpty && !c.alive { throw SSHFail(code: "lost", message: c.lastError ?? "Соединение потеряно") }
                return jsonData(["stdout": String(decoding: r.stdout, as: UTF8.self), "stderr": String(decoding: r.stderr, as: UTF8.self),
                                 "exitCode": Int(r.exitCode), "timedOut": r.timedOut, "truncated": r.truncated])

            case "ssh.close":
                if let c = reg.removeConn(int("id")) {
                    for s in reg.shells(of: c) { _ = reg.removeShell(s.id); s.close() }
                    c.close()
                }
                return jsonData(["ok": true])

            // MARK: Терминал
            case "shell.open":
                guard let c = reg.conn(int("id")) else { throw SSHFail(code: "lost", message: "Нет соединения") }
                let s = try ShellSession(id: reg.newID(), conn: c, cols: int("cols"), rows: int("rows"),
                                         cellW: max(1, int("cellW")), cellH: max(1, int("cellH")), command: opt("command"), history: opt("history"))
                reg.set(shell: s)
                return jsonData(["shell": s.id])

            case "shell.write":
                guard let s = reg.shell(int("shell")) else { throw SSHFail(code: "closed", message: "Сеанс закрыт") }
                try s.write([UInt8](Data(base64Encoded: str("data")) ?? Data()))
                return jsonData(["ok": true])

            case "shell.input", "shell.key", "shell.paste":
                guard let s = reg.shell(int("shell")), !s.closed else { throw SSHFail(code: "closed", message: "Сеанс закрыт") }
                if method == "shell.input" { s.engine.sendText(str("text")) }
                else if method == "shell.key" { return jsonData(["sent": s.engine.sendKey(str("name"), modifiers: int("mods"))]) }
                else { return jsonData(["sent": s.engine.paste(str("text"), allowUnsafe: bool("force"))]) }
                return jsonData(["ok": true])

            case "shell.resize":
                reg.shell(int("shell"))?.resize(cols: int("cols"), rows: int("rows"), cellW: max(1, int("cellW")), cellH: max(1, int("cellH")))
                return jsonData(["ok": true])

            case "shell.status":
                guard let s = reg.shell(int("shell")) else { return jsonData(["closed": true, "version": 0, "title": "", "bell": 0, "exit": -1]) }
                var o: [String: Any] = ["closed": s.closed, "version": s.engine.version, "title": s.engine.title, "bell": s.engine.bellCount,
                                        "exit": Int(s.exitCode), "offset": s.engine.scrollOffset,
                                        "appCursor": s.engine.applicationCursor, "mouse": s.engine.mouseEnabled, "bracketed": s.engine.bracketedPaste]
                if let spans = s.engine.selectionSpans { o["selection"] = spans }
                if let clip = s.engine.takeClipboard() { o["clipboard"] = String(decoding: clip, as: UTF8.self) }
                return jsonData(o)

            case "shell.snapshot":
                guard let s = reg.shell(int("shell")) else { return [] }
                return [UInt8](s.engine.snapshot())

            case "shell.image":
                guard let s = reg.shell(int("shell")), let d = s.engine.imagePixels(key: UInt32(truncatingIfNeeded: int("key"))) else { return [] }
                return [UInt8](d)

            case "shell.scroll":
                guard let s = reg.shell(int("shell")) else { return jsonData(["offset": 0]) }
                let off = s.engine.scroll(by: bool("bottom") ? Int.max : int("delta"))
                return jsonData(["offset": off])

            case "shell.mouse":
                guard let s = reg.shell(int("shell")), let a = TerminalEngine.MouseAction(rawValue: str("action")) else { return jsonData(["sent": false]) }
                return jsonData(["sent": s.engine.mouse(a, col: int("col"), row: int("row"))])

            case "shell.history":
                return jsonData(["text": reg.shell(int("shell"))?.engine.historyText() ?? ""])

            case "shell.select", "shell.selectionText", "shell.find":
                guard let s = reg.shell(int("shell")) else { return jsonData(["text": "", "total": 0]) }
                if method == "shell.selectionText" { return jsonData(["text": s.engine.selectionText]) }
                if method == "shell.select" {
                    s.engine.select(action: int("action"), col: int("col"), row: int("row"), mode: int("mode"))
                    return jsonData(["ok": true])
                }
                let found = s.engine.find(str("term"), forward: bool("forward"))
                return jsonData(["index": found?.index ?? 0, "total": found?.total ?? 0])

            case "shell.close":
                reg.removeShell(int("shell"))?.close()
                return jsonData(["ok": true])

            // MARK: SFTP
            case "sftp.list":
                guard let c = reg.conn(int("id")) else { throw SSHFail(code: "lost", message: "Нет соединения") }
                let list = try c.sftpList(str("path"))
                return encodable(list)
            case "sftp.stat":
                guard let c = reg.conn(int("id")) else { throw SSHFail(code: "lost", message: "Нет соединения") }
                return encodable(try c.sftpStat(str("path")))
            case "sftp.realpath":
                guard let c = reg.conn(int("id")) else { throw SSHFail(code: "lost", message: "Нет соединения") }
                return jsonData(["path": try c.sftpRealpath(str("path"))])
            case "sftp.mkdir":
                guard let c = reg.conn(int("id")) else { throw SSHFail(code: "lost", message: "Нет соединения") }
                try c.sftpMkdir(str("path")); return jsonData(["ok": true])
            case "sftp.rename":
                guard let c = reg.conn(int("id")) else { throw SSHFail(code: "lost", message: "Нет соединения") }
                try c.sftpRename(str("from"), str("to")); return jsonData(["ok": true])
            case "sftp.chmod":
                guard let c = reg.conn(int("id")) else { throw SSHFail(code: "lost", message: "Нет соединения") }
                try c.sftpChmod(str("path"), int("mode")); return jsonData(["ok": true])
            case "sftp.delete":
                guard let c = reg.conn(int("id")) else { throw SSHFail(code: "lost", message: "Нет соединения") }
                try c.sftpDelete(str("path"), recursive: bool("recursive")); return jsonData(["ok": true])
            case "sftp.readText":
                guard let c = reg.conn(int("id")) else { throw SSHFail(code: "lost", message: "Нет соединения") }
                let r = try c.sftpReadAll(str("path"), limit: int("limit") > 0 ? int("limit") : 512 * 1024)
                let binary = r.data.prefix(4096).contains(0)
                return jsonData(["text": binary ? "" : String(decoding: r.data, as: UTF8.self), "binary": binary, "truncated": r.truncated, "size": r.data.count])

            case "sftp.download", "sftp.upload":
                guard let c = reg.conn(int("id")) else { throw SSHFail(code: "lost", message: "Нет соединения") }
                let t = Transfer(); let tid = reg.newID(); reg.set(transfer: t, id: tid)
                let fd = Int32(int("fd"))
                let remote = str("remote"); let size = Int64(dbl("size")); let overwrite = bool("overwrite")
                let th = Thread {
                    if method == "sftp.download" { c.sftpDownload(remote, fd: fd, transfer: t) }
                    else { c.sftpUpload(fd: fd, size: size, remote: remote, overwrite: overwrite, transfer: t) }
                }
                th.name = "nexus-transfer-\(tid)"; th.qualityOfService = .utility; th.start()
                return jsonData(["transfer": tid])
            case "transfer.progress":
                guard let t = reg.transfer(int("transfer")) else { return jsonData(["done": 0, "total": 0, "finished": true, "error": "нет передачи"]) }
                let o: [String: Any] = ["done": t.done, "total": t.total, "finished": t.finished, "error": (t.error.map { $0 as Any } ?? NSNull())]
                if t.finished && bool("forget") { reg.removeTransfer(int("transfer")) }
                return jsonData(o)
            case "transfer.cancel":
                reg.transfer(int("transfer"))?.cancel(); return jsonData(["ok": true])

            default:
                return [UInt8](LogicAPI.call(method, String(decoding: payload, as: UTF8.self)).utf8)
            }
        } catch {
            return fail(error)
        }
    }
}

/// Вызывается из C-слоя JNI (cjni.c).
@_cdecl("nexus_call")
public func nexus_call(_ method: UnsafePointer<CChar>?, _ payload: UnsafePointer<UInt8>?, _ len: Int, _ outLen: UnsafeMutablePointer<Int>?) -> UnsafeMutablePointer<UInt8>? {
    let m = method.map { String(cString: $0) } ?? ""
    let input = payload.map { Array(UnsafeBufferPointer(start: $0, count: len)) } ?? []
    let out = Bridge.handle(m, input)
    outLen?.pointee = out.count
    guard !out.isEmpty else { return nil }
    let buf = malloc(out.count)!.assumingMemoryBound(to: UInt8.self)
    out.withUnsafeBufferPointer { buf.update(from: $0.baseAddress!, count: out.count) }
    return buf
}
