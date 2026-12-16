import Foundation
import CSSH2
#if canImport(Android)
import Android
#endif
import NEXUSLogic

let EAGAIN_CODE: Int32 = -37 // LIBSSH2_ERROR_EAGAIN

/// Ошибка SSH-слоя. `code` передаётся в Kotlin как стабильный идентификатор причины.
struct SSHFail: Error {
    var code: String
    var message: String
    var extra: [String: String] = [:]
}

struct ExecOutput {
    var stdout: Data
    var stderr: Data
    var exitCode: Int32
    var timedOut: Bool
    var truncated: Bool
}

/// Один канал SSH (exec, shell или сабсистема). Данные забирает поток-насос соединения.
final class SSHChannel: @unchecked Sendable {
    let ptr: OpaquePointer
    /// Память канала отдана libssh2. Читать и менять только под `SSHConn.big`.
    var freed = false
    let cond = NSCondition()
    var stdout = Data()
    var stderr = Data()
    var truncated = false
    var maxOutput = 4_000_000
    var eof = false
    var closed = false
    var exitCode: Int32 = -1
    /// Для оболочки: данные идут сразу в эмулятор, а не копятся.
    var onData: (([UInt8]) -> Void)?
    var onClosed: (() -> Void)?

    init(_ p: OpaquePointer) { ptr = p }

    func deliver(_ bytes: UnsafeBufferPointer<UInt8>, stream: Int) {
        if let onData, stream == 0 || stream == 1 {
            onData(Array(bytes))
            return
        }
        cond.lock()
        if stream == 0 {
            let room = max(0, maxOutput - stdout.count)
            if bytes.count > room { truncated = true }
            stdout.append(bytes.baseAddress!, count: min(room, bytes.count))
        } else if stderr.count < 64_000 {
            stderr.append(bytes.baseAddress!, count: min(64_000 - stderr.count, bytes.count))
        }
        cond.unlock()
    }

    func markEOF(exit: Int32) {
        cond.lock(); eof = true; exitCode = exit; cond.broadcast(); cond.unlock()
        onClosed?()
    }
    func markClosed() {
        cond.lock(); closed = true; eof = true; cond.broadcast(); cond.unlock()
        onClosed?()
    }
}

/// Соединение с сервером: один сокет и одна сессия libssh2 на сервер, много каналов.
/// libssh2 не потокобезопасна внутри сессии, поэтому каждый её вызов идёт под `big`,
/// а ожидание сокета — вне блокировки. Чтение всех каналов делает один поток-насос.
/// Указатели сессии и канала берутся только под `big` с проверкой, что они ещё не освобождены:
/// закрыть канал или всё соединение может любой поток в любой момент.
final class SSHConn: @unchecked Sendable {
    let id: Int
    var session: OpaquePointer?
    var sock: Int32 = -1
    let big = NSLock()
    /// Недоотправленный пакет libssh2 нельзя перебить другим: отправляющие операции идут по одной.
    let sendLock = NSRecursiveLock()
    private let chanLock = NSLock()
    private var channels: [ObjectIdentifier: SSHChannel] = [:]
    private var running = false
    private var pump: Thread?
    private(set) var lastError: String?
    private var aliveFlag = false
    var sftp: OpaquePointer?
    let sftpLock = NSRecursiveLock()
    var keepaliveSeconds: Int32 = 15

    init(id: Int) { self.id = id }

    var alive: Bool { chanLock.lock(); defer { chanLock.unlock() }; return aliveFlag }

    // MARK: Подключение

    struct Params {
        var host: String
        var port: Int
        var user: String
        var password: String?
        var privateKey: String?
        var passphrase: String?
        var knownHostsPath: String
        var connectTimeout: Double = 20
        var extra: [String] = []
    }

    static let allowedOptions: Set<String> = [
        "compression", "addressfamily", "ciphers", "macs", "kexalgorithms", "hostkeyalgorithms", "serveraliveinterval",
        "serveralivecountmax", "connecttimeout", "tcpkeepalive", "connectionattempts",
        // Принимаются профилем, но на Android не действуют (ssh-agent, ProxyJump, QoS, привязка адреса).
        "proxyjump", "pubkeyacceptedalgorithms", "ipqos", "bindaddress",
    ]

    func connect(_ p: Params) throws {
        var options: [String: String] = [:]
        for line in p.extra {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") { continue }
            let parts = t.split(maxSplits: 1, whereSeparator: { $0 == "=" || $0 == " " })
            guard parts.count == 2 else { throw SSHFail(code: "profile", message: "Неверная опция: \(t)") }
            let key = String(parts[0]).lowercased()
            guard Self.allowedOptions.contains(key) else { throw SSHFail(code: "profile", message: "Опция не разрешена: \(parts[0])") }
            let value = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "= "))
            guard !value.isEmpty, !value.hasPrefix("-"), value.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw SSHFail(code: "profile", message: "Неверное значение опции \(parts[0])")
            }
            options[key] = value
        }
        if options["proxyjump"] != nil {
            throw SSHFail(code: "unsupported", message: "ProxyJump пока не поддерживается на Android")
        }
        guard !p.host.hasPrefix("-"), !p.user.hasPrefix("-"), !p.host.isEmpty, !p.user.isEmpty, (1...65535).contains(p.port) else {
            throw SSHFail(code: "profile", message: "Неверный адрес, порт или имя пользователя")
        }
        let timeout = Double(options["connecttimeout"] ?? "") ?? p.connectTimeout
        sock = try Self.openSocket(host: p.host, port: p.port, timeout: timeout, family: options["addressfamily"], keepalive: options["tcpkeepalive"] != "no")

        guard let s = nx_session_init() else { closeSocket(); throw SSHFail(code: "internal", message: "libssh2: не удалось создать сессию") }
        session = s
        libssh2_session_set_blocking(s, 1)
        libssh2_session_set_timeout(s, Int(timeout * 1000))
        if options["compression"] == "yes" { libssh2_session_flag(s, Int32(LIBSSH2_FLAG_COMPRESS), 1) }
        for (opt, method) in [("kexalgorithms", LIBSSH2_METHOD_KEX), ("hostkeyalgorithms", LIBSSH2_METHOD_HOSTKEY),
                              ("ciphers", LIBSSH2_METHOD_CRYPT_CS), ("macs", LIBSSH2_METHOD_MAC_CS)] {
            guard let v = options[opt] else { continue }
            _ = libssh2_session_method_pref(s, method, v)
            if opt == "ciphers" { _ = libssh2_session_method_pref(s, LIBSSH2_METHOD_CRYPT_SC, v) }
            if opt == "macs" { _ = libssh2_session_method_pref(s, LIBSSH2_METHOD_MAC_SC, v) }
        }
        let rc = libssh2_session_handshake(s, sock)
        if rc != 0 { let m = errorText(); teardown(); throw SSHFail(code: "handshake", message: "Рукопожатие SSH не удалось: \(m)") }

        try verifyHostKey(host: p.host, port: p.port, file: p.knownHostsPath)
        try authenticate(p)

        libssh2_session_set_blocking(s, 0)
        libssh2_session_set_timeout(s, 0)
        if let v = options["serveraliveinterval"], let n = Int32(v), n > 0 { keepaliveSeconds = max(5, n) }
        libssh2_keepalive_config(s, 1, UInt32(keepaliveSeconds))
        #if os(Android)
        // libssh2 не считает ответы на keepalive. Пропавшую сеть замечает ядро системы: если отправленное
        // не подтверждается дольше этого срока (TCP_USER_TIMEOUT = 18), сокет получает ошибку.
        var unacked = UInt32(keepaliveSeconds) * UInt32(max(1, Int(options["serveralivecountmax"] ?? "") ?? 3)) * 1000
        setsockopt(sock, Int32(IPPROTO_TCP), 18, &unacked, socklen_t(MemoryLayout<UInt32>.size))
        #endif
        chanLock.lock(); aliveFlag = true; running = true; chanLock.unlock()
        let t = Thread { [weak self] in self?.pumpLoop() }
        t.name = "nexus-ssh-pump-\(id)"
        t.qualityOfService = .userInitiated
        pump = t
        t.start()
    }

    private func errorText() -> String {
        guard let s = session else { return "нет сессии" }
        var msg: UnsafeMutablePointer<CChar>?
        var len: Int32 = 0
        libssh2_session_last_error(s, &msg, &len, 0)
        return msg.map { String(cString: $0) } ?? "ошибка \(libssh2_session_last_errno(s))"
    }

    private static func openSocket(host: String, port: Int, timeout: Double, family: String?, keepalive: Bool) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_socktype = Int32(SOCK_STREAM)
        hints.ai_family = family == "inet" ? AF_INET : family == "inet6" ? AF_INET6 : AF_UNSPEC
        var res: UnsafeMutablePointer<addrinfo>?
        let gai = getaddrinfo(host, String(port), &hints, &res)
        guard gai == 0, let first = res else {
            throw SSHFail(code: "dns", message: "Не удалось найти адрес «\(host)»")
        }
        defer { freeaddrinfo(res) }
        var lastErr = ECONNREFUSED
        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let ai = cur {
            let fd = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
            if fd >= 0 {
                _ = nx_set_blocking(fd, 0)
                let rc = nx_connect_fd(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen)
                var ok = rc == 0
                if !ok && nx_errno() == EINPROGRESS {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let pr = poll(&pfd, 1, Int32(timeout * 1000))
                    if pr > 0 {
                        var err: Int32 = 0; var len = socklen_t(MemoryLayout<Int32>.size)
                        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
                        ok = err == 0; if !ok { lastErr = err }
                    } else { lastErr = pr == 0 ? ETIMEDOUT : nx_errno() }
                } else if !ok { lastErr = nx_errno() }
                if ok {
                    _ = nx_set_blocking(fd, 1)
                    var one: Int32 = 1
                    setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
                    if keepalive { setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, socklen_t(MemoryLayout<Int32>.size)) }
                    return fd
                }
                _ = nx_close_fd(fd)
            }
            cur = ai.pointee.ai_next
        }
        throw SSHFail(code: lastErr == ETIMEDOUT ? "timeout" : "connect",
                      message: lastErr == ETIMEDOUT ? "Сервер не отвечает (таймаут)" : "Не удалось подключиться: \(String(cString: strerror(lastErr)))")
    }

    // MARK: Ключ хоста

    static func keyTypeName(_ t: Int32) -> String {
        switch t {
        case LIBSSH2_HOSTKEY_TYPE_RSA: return "ssh-rsa"
        case LIBSSH2_HOSTKEY_TYPE_DSS: return "ssh-dss"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_256: return "ecdsa-sha2-nistp256"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_384: return "ecdsa-sha2-nistp384"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_521: return "ecdsa-sha2-nistp521"
        case LIBSSH2_HOSTKEY_TYPE_ED25519: return "ssh-ed25519"
        default: return "unknown"
        }
    }

    private func verifyHostKey(host: String, port: Int, file: String) throws {
        guard let s = session else { throw SSHFail(code: "internal", message: "нет сессии") }
        var len = 0; var type: Int32 = 0
        guard let raw = libssh2_session_hostkey(s, &len, &type), len > 0 else {
            teardown(); throw SSHFail(code: "hostkey", message: "Сервер не прислал ключ хоста")
        }
        let blob = Data(bytes: raw, count: len)
        var fp = "SHA256:"
        if let h = libssh2_hostkey_hash(s, Int32(LIBSSH2_HOSTKEY_HASH_SHA256)) {
            fp += Data(bytes: h, count: 32).base64EncodedString().replacingOccurrences(of: "=", with: "")
        }
        let typeName = Self.keyTypeName(type)
        switch KnownHosts.check(file: file, host: host, port: port, keyBase64: blob.base64EncodedString()) {
        case .match: return
        case .unknown:
            teardown()
            throw SSHFail(code: "hostkey.unknown", message: "Неизвестный ключ хоста", extra: ["fingerprint": fp, "keyType": typeName, "key": blob.base64EncodedString()])
        case .changed(let old):
            teardown()
            throw SSHFail(code: "hostkey.changed", message: "Ключ хоста изменился", extra: ["fingerprint": fp, "keyType": typeName, "key": blob.base64EncodedString(), "oldKeys": old.joined(separator: " ")])
        case .unreadable:
            teardown()
            throw SSHFail(code: "knownhosts", message: "Не удалось прочитать список известных серверов: подключение отменено")
        }
    }

    // MARK: Аутентификация

    private func authenticate(_ p: Params) throws {
        guard let s = session else { return }
        let listPtr = nx_auth_list(s, p.user)
        if libssh2_userauth_authenticated(s) != 0 { return }
        let methods = listPtr.map { String(cString: $0) } ?? "password,publickey,keyboard-interactive"

        if let key = p.privateKey, !key.isEmpty {
            guard methods.contains("publickey") else { teardown(); throw SSHFail(code: "auth", message: "Сервер не принимает вход по ключу") }
            let rc = key.withCString { k in nx_auth_pubkey_mem(s, p.user, k, strlen(k), p.passphrase) }
            if rc == 0 { return }
            let m = errorText()
            teardown()
            if m.lowercased().contains("passphrase") || m.lowercased().contains("decrypt") || m.lowercased().contains("unable to extract") {
                throw SSHFail(code: "auth.passphrase", message: "Не удалось прочитать ключ: неверная фраза или неподдерживаемый формат (\(m))")
            }
            throw SSHFail(code: "auth", message: "Вход по ключу отклонён: \(m)")
        }
        if let pw = p.password {
            if methods.contains("password"), nx_auth_password(s, p.user, pw) == 0 { return }
            if methods.contains("keyboard-interactive"), nx_auth_kbdint(s, p.user, pw) == 0 { return }
            teardown()
            throw SSHFail(code: "auth", message: "Неверный пароль или вход по паролю запрещён")
        }
        teardown()
        throw SSHFail(code: "auth.missing", message: "Не задан пароль или ключ")
    }

    // MARK: Поток-насос

    func waitSocket(_ ms: Int32) {
        var events: Int16 = Int16(POLLIN)
        big.lock()
        if let s = session, libssh2_session_block_directions(s) & LIBSSH2_SESSION_BLOCK_OUTBOUND != 0 { events |= Int16(POLLOUT) }
        big.unlock()
        var pfd = pollfd(fd: sock, events: events, revents: 0)
        _ = poll(&pfd, 1, ms)
    }

    private func register(_ c: SSHChannel) { chanLock.lock(); channels[ObjectIdentifier(c)] = c; chanLock.unlock() }
    private func unregister(_ c: SSHChannel) { chanLock.lock(); channels[ObjectIdentifier(c)] = nil; chanLock.unlock() }

    /// SOCKET_SEND, SOCKET_DISCONNECT, SOCKET_RECV: после них сессия больше не работает.
    private static let socketErrors: Set<Int32> = [-7, -13, -43]

    private func pumpLoop() {
        let size = 32 * 1024
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buf.deallocate() }
        var lastKeep = Date()
        var failure: String?
        while true {
            chanLock.lock(); let go = running; let list = Array(channels.values); chanLock.unlock()
            if !go { break }
            var progressed = false
            for ch in list {
                for stream in 0...1 {
                    while true {
                        guard let n = locked(ch, { p in buf.withMemoryRebound(to: CChar.self, capacity: size) { nx_channel_read(p, Int32(stream), $0, size) } }) else { break }
                        if n > 0 {
                            progressed = true
                            ch.deliver(UnsafeBufferPointer(start: buf, count: n), stream: stream)
                        } else if n == 0 || Int32(n) == EAGAIN_CODE { break }
                        else {
                            if Self.socketErrors.contains(Int32(n)) { failure = "Соединение потеряно (\(n))" }
                            ch.markClosed(); break
                        }
                    }
                }
                if !ch.eof, let (e, st) = locked(ch, { (libssh2_channel_eof($0), libssh2_channel_get_exit_status($0)) }), e == 1 {
                    progressed = true; ch.markEOF(exit: Int32(st))
                }
            }
            if Date().timeIntervalSince(lastKeep) >= Double(keepaliveSeconds) / 2 {
                lastKeep = Date()
                var next: Int32 = 0
                // Если идёт чужая отправка, keepalive не нужен: соединение и так занято.
                if sendLock.try() {
                    big.lock(); let rc = session.map { libssh2_keepalive_send($0, &next) } ?? 0; big.unlock()
                    sendLock.unlock()
                    if rc < 0 && rc != EAGAIN_CODE { failure = "Соединение потеряно (\(rc))"; break }
                }
            }
            // Сокет закрыт сервером: poll вернёт POLLIN, а чтение даст ошибку транспорта.
            if !progressed {
                var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
                let pr = poll(&pfd, 1, 200)
                if pr > 0 && (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 { failure = "Соединение закрыто сервером"; break }
                if pr > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                    // Данные пришли, но ни один канал их не взял: проверяем, жива ли сессия.
                    var probe: UInt8 = 0
                    let r = recv(sock, &probe, 1, Int32(MSG_PEEK | MSG_DONTWAIT))
                    if r == 0 { failure = "Соединение закрыто сервером"; break }
                    if r < 0 && errno != EAGAIN && errno != EINTR { failure = "Соединение потеряно: \(String(cString: strerror(errno)))"; break }
                    // Пакет прочитает следующий вызов libssh2 (например ответ на keepalive без открытых каналов).
                    // poll на такой сокет возвращается сразу, поэтому без паузы цикл крутил бы процессор.
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
        }
        chanLock.lock()
        aliveFlag = false
        let rest = Array(channels.values)
        chanLock.unlock()
        if let failure { lastError = failure }
        for c in rest { c.markClosed() }
    }

    // MARK: Каналы

    /// Вызов libssh2 над живым каналом. nil — канал или сессия уже освобождены.
    func locked<T>(_ ch: SSHChannel, _ op: (OpaquePointer) -> T) -> T? {
        big.lock(); defer { big.unlock() }
        guard session != nil, !ch.freed else { return nil }
        return op(ch.ptr)
    }

    /// Повторяет вызов libssh2, пока он отвечает EAGAIN. `op` получает живую сессию и выполняется под `big`.
    @discardableResult
    func retry(deadline: Date? = nil, _ op: (OpaquePointer) -> Int32) throws -> Int32 {
        while true {
            big.lock()
            guard let s = session else { big.unlock(); throw SSHFail(code: "lost", message: lastError ?? "Соединение потеряно") }
            let rc = op(s)
            big.unlock()
            if rc != EAGAIN_CODE { return rc }
            if let d = deadline, Date() > d { throw SSHFail(code: "timeout", message: "Таймаут операции") }
            if !alive { throw SSHFail(code: "lost", message: lastError ?? "Соединение потеряно") }
            waitSocket(100)
        }
    }

    /// Отправляющая операция над каналом.
    @discardableResult
    func retry(_ ch: SSHChannel, deadline: Date, _ op: (OpaquePointer) -> Int32) throws -> Int32 {
        sendLock.lock(); defer { sendLock.unlock() }
        return try retry(deadline: deadline) { _ in
            ch.freed ? Int32(LIBSSH2_ERROR_CHANNEL_CLOSED) : op(ch.ptr)
        }
    }

    func openChannel(deadline: Date = Date().addingTimeInterval(30)) throws -> SSHChannel {
        guard alive else { throw SSHFail(code: "lost", message: lastError ?? "Нет соединения") }
        sendLock.lock(); defer { sendLock.unlock() }
        var channel: OpaquePointer?
        var err: Int32 = 0
        try retry(deadline: deadline) { s in
            channel = nx_channel_open_session(s)
            err = channel == nil ? libssh2_session_last_errno(s) : 0
            return channel == nil ? err : 0
        }
        guard let channel else { throw SSHFail(code: "channel", message: "Не удалось открыть канал (\(err))") }
        let ch = SSHChannel(channel)
        register(ch)
        return ch
    }

    func closeChannel(_ ch: SSHChannel) {
        unregister(ch)
        let deadline = Date().addingTimeInterval(3)
        _ = try? retry(ch, deadline: deadline) { nx_channel_close($0) }
        // Если освободить не удалось, память заберёт libssh2_session_free при закрытии соединения.
        _ = try? retry(ch, deadline: deadline) { p in
            let rc = libssh2_channel_free(p)
            if rc != EAGAIN_CODE { ch.freed = true }
            return rc
        }
    }

    /// Обрывается, если минуту не уходит ни байта.
    func write(_ ch: SSHChannel, _ bytes: [UInt8]) throws {
        sendLock.lock(); defer { sendLock.unlock() }
        var off = 0
        var deadline = Date().addingTimeInterval(60)
        while off < bytes.count {
            guard alive else { throw SSHFail(code: "lost", message: "Соединение потеряно") }
            let rc = locked(ch) { p in
                bytes.withUnsafeBufferPointer { b in
                    b.baseAddress!.advanced(by: off).withMemoryRebound(to: CChar.self, capacity: bytes.count - off) {
                        nx_channel_write(p, $0, bytes.count - off)
                    }
                }
            }
            guard let rc else { throw SSHFail(code: "closed", message: "Канал закрыт") }
            if rc > 0 { off += rc; deadline = Date().addingTimeInterval(60) }
            else if Int32(rc) == EAGAIN_CODE {
                if Date() > deadline { throw SSHFail(code: "timeout", message: "Таймаут отправки") }
                waitSocket(50)
            } else { throw SSHFail(code: "write", message: "Ошибка записи в канал (\(rc))") }
        }
    }

    /// Выполняет команду через удалённую оболочку.
    func exec(_ command: String, input: Data?, timeout: TimeInterval, maxOutput: Int) throws -> ExecOutput {
        let deadline = Date().addingTimeInterval(timeout)
        let ch = try openChannel(deadline: deadline)
        ch.maxOutput = maxOutput
        defer { closeChannel(ch) }
        let rc = try retry(ch, deadline: deadline) { p in command.withCString { nx_channel_exec(p, $0) } }
        guard rc == 0 else { throw SSHFail(code: "exec", message: "Не удалось запустить команду (\(rc))") }
        if let input, !input.isEmpty { try write(ch, [UInt8](input)) }
        if input != nil { _ = try? retry(ch, deadline: deadline) { nx_channel_send_eof($0) } }
        var timedOut = false
        ch.cond.lock()
        while !ch.eof {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { timedOut = true; break }
            ch.cond.wait(until: Date().addingTimeInterval(min(remaining, 1)))
        }
        // Небольшая пауза: хвост вывода мог прийти вместе с EOF.
        ch.cond.unlock()
        ch.cond.lock()
        let out = ExecOutput(stdout: ch.stdout, stderr: ch.stderr, exitCode: ch.exitCode, timedOut: timedOut, truncated: ch.truncated)
        ch.cond.unlock()
        if !alive && !timedOut && ch.exitCode < 0 && out.stdout.isEmpty { throw SSHFail(code: "lost", message: lastError ?? "Соединение потеряно") }
        return out
    }

    // MARK: Завершение

    func close() {
        chanLock.lock(); running = false; let list = Array(channels.values); chanLock.unlock()
        pump?.cancel()
        // Дождаться завершения насоса (до 2 с), затем освободить всё.
        let end = Date().addingTimeInterval(2)
        while alive && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
        for c in list { c.markClosed() }
        teardown()
    }

    func teardown() {
        sftpLock.lock()
        big.lock()
        if let s = session {
            libssh2_session_set_blocking(s, 1)
            libssh2_session_set_timeout(s, 2000)
            if let h = sftp { libssh2_sftp_shutdown(h); sftp = nil }
            _ = libssh2_session_disconnect_ex(s, SSH_DISCONNECT_BY_APPLICATION, "NEXUS", "")
            libssh2_session_free(s)
            session = nil
        }
        big.unlock()
        sftpLock.unlock()
        closeSocket()
        chanLock.lock(); aliveFlag = false; chanLock.unlock()
    }

    private func closeSocket() { if sock >= 0 { _ = nx_close_fd(sock); sock = -1 } }
}

let SSH_DISCONNECT_BY_APPLICATION: Int32 = 11
