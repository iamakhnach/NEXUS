import Foundation
import NEXUSKit

final class TerminationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _fired = false
    private var _error: SSHError?
    func record(_ e: SSHError?) { lock.lock(); _fired = true; _error = e; lock.unlock() }
    var fired: Bool { lock.lock(); defer { lock.unlock() }; return _fired }
    var error: SSHError? { lock.lock(); defer { lock.unlock() }; return _error }
}

private func sh(_ exe: String, _ args: [String]) async -> String {
    let r = try? await ProcessRunner.run(executable: exe, arguments: args, timeout: 20)
    return String(decoding: r?.stdout ?? Data(), as: UTF8.self)
}

/// Проверки на настоящем sshd (scripts/test-sshd.sh): реальные подключения, без подделок.
@MainActor
func runIntegrationChecks(fixtureDir dir: String) async {
    print("\n— Интеграционные проверки SSH (127.0.0.1:2222) —")
    let work = tempURL("w").deletingLastPathComponent()
    let runDir = FileManager.default.temporaryDirectory.appendingPathComponent("nxc", isDirectory: true)
    let paths = SSHPaths(appKnownHosts: work.appendingPathComponent("known_hosts"),
                         systemKnownHosts: nil, runDirectory: runDir)
    let verifier = HostKeyVerifier(paths: paths)
    let me = NSUserName()
    let service = "app.nexus.NEXUS.checks"

    func endpoint(_ key: String, port: Int = 2222, id: UUID = UUID(), method: AuthMethod = .key) -> SSHEndpoint {
        SSHEndpoint(serverID: id, host: "127.0.0.1", port: port, username: me,
                    authMethod: method, keyPath: "\(dir)/\(key)")
    }

    func makeSession(_ e: SSHEndpoint, box: TerminationBox = TerminationBox(), withAskpass: Bool = false) -> SSHSession {
        SSHSession(endpoint: e, paths: paths, askpassPath: nil,
                   keychainService: service, onTerminated: { box.record($0) })
    }

    func trustLocalhost() async throws {
        let keys = try await verifier.scan(host: "127.0.0.1", port: 2222)
        try verifier.trust(keys, host: "127.0.0.1", port: 2222)
    }

    await test("Host key: отпечаток совпадает с ssh-keygen, новый хост — «неизвестный»") {
        let keys = try await verifier.scan(host: "127.0.0.1", port: 2222)
        let ed = keys.first { $0.type == "ssh-ed25519" }
        check(ed != nil)
        let out = await sh("/usr/bin/ssh-keygen", ["-lf", "\(dir)/host_ed25519.pub"])
        check(out.contains(ed?.fingerprint ?? "нет"), "ssh-keygen: \(out)")
        let verdict = try await verifier.check(host: "127.0.0.1", port: 2222)
        if case .unknown = verdict {} else { check(false, "ожидали unknown, получили \(verdict)") }
    }

    await test("Host key: без доверия подключение отклоняется (нет автодоверия)") {
        let box = TerminationBox()
        let s = makeSession(endpoint("key_plain"), box: box)
        do { try await s.connect(); check(false, "подключение не должно пройти") }
        catch let e as SSHError { check(e == .hostKeyRejected || e == .hostKeyChanged, "\(e)") }
        check(!FileManager.default.fileExists(atPath: paths.appKnownHosts.path), "known_hosts не должен создаваться сам")
    }

    await test("Host key: после доверия — «доверенный»; подмена ключа — «изменён»; замена по явному решению") {
        try await trustLocalhost()
        let v1 = try await verifier.check(host: "127.0.0.1", port: 2222)
        check(v1 == .trusted)

        // Имитация подмены: в known_hosts записан другой ключ этого же типа.
        let other = HostKeyVerifier.parseKeyLines(
            "[127.0.0.1]:2222 " + (try String(contentsOfFile: "\(dir)/host2_ed25519.pub")))
        try? FileManager.default.removeItem(at: paths.appKnownHosts)
        try verifier.trust(other, host: "127.0.0.1", port: 2222)
        let v2 = try await verifier.check(host: "127.0.0.1", port: 2222)
        if case .changed = v2 {} else { check(false, "ожидали changed, получили \(v2)") }

        // ssh сам тоже должен отказать при подмене.
        let s = makeSession(endpoint("key_plain"))
        do { try await s.connect(); check(false, "подключение при смене ключа") }
        catch let e as SSHError { check(e == .hostKeyChanged, "\(e)") }

        let scanned = try await verifier.scan(host: "127.0.0.1", port: 2222)
        try await verifier.replace(with: scanned, host: "127.0.0.1", port: 2222)
        let v3 = try await verifier.check(host: "127.0.0.1", port: 2222)
        check(v3 == .trusted)
    }

    await test("Подключение ключом: exec, код возврата, stderr, кириллица, пробелы") {
        let box = TerminationBox()
        let s = makeSession(endpoint("key_plain"), box: box)
        try await s.connect()
        await checkA(await s.isConnected)

        let who = try await s.exec("whoami")
        check(who.succeeded && who.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) == me)

        let code = try await s.exec("exit 7")
        check(code.exitCode == 7)

        let err = try await s.exec("echo ошибка 1>&2; echo ok")
        check(err.stderr.contains("ошибка") && err.stdoutString.contains("ok"))

        let uni = try await s.exec("printf '%s' 'файл с пробелом.txt'")
        check(uni.stdoutString == "файл с пробелом.txt")

        // Одновременные команды по одному соединению.
        async let a = s.exec("sleep 1; echo a")
        async let b = s.exec("sleep 1; echo b")
        let started = Date()
        let (ra, rb) = try await (a, b)
        check(ra.stdoutString.hasPrefix("a") && rb.stdoutString.hasPrefix("b"))
        check(Date().timeIntervalSince(started) < 1.9, "команды должны идти параллельно")

        // Большой вывод не раздувает память: лимит.
        let big = try await s.exec("head -c 3000000 /dev/zero", maxOutput: 1_000_000)
        check(big.stdout.count == 1_000_000)

        await s.disconnect()
        await checkA(!(await s.isConnected))
        do { _ = try await s.exec("true"); check(false, "exec после disconnect") }
        catch let e as SSHError { check(e == .notConnected) }
        await checkA(await waitUntil(3) { box.fired }, "должно прийти уведомление об отключении")
        check(box.error == nil, "ручное отключение — не ошибка")
        check(!FileManager.default.fileExists(atPath: paths.controlPath(for: endpoint("key_plain").serverID)))
    }

    await test("Таймаут команды") {
        let s = makeSession(endpoint("key_plain"))
        try await s.connect()
        do { _ = try await s.exec("sleep 10", timeout: 1); check(false, "ожидали таймаут") }
        catch let e as SSHError { check(e == .commandTimeout, "\(e)") }
        await s.disconnect()
    }

    await test("Ошибки подключения распознаются") {
        // Неверный ключ
        do { try await makeSession(endpoint("key_unknown")).connect(); check(false) }
        catch let e as SSHError { check(e == .authFailed, "неверный ключ: \(e)") }
        // Нет файла ключа
        do { try await makeSession(endpoint("нет_такого")).connect(); check(false) }
        catch let e as SSHError { if case .keyFileMissing = e {} else { check(false, "\(e)") } }
        // Закрытый порт
        do { try await makeSession(endpoint("key_plain", port: 2299)).connect(); check(false) }
        catch let e as SSHError { check(e == .connectionRefused, "закрытый порт: \(e)") }
        // Несуществующее имя
        var bad = endpoint("key_plain"); bad.host = "no-such-host.invalid"
        do { try await makeSession(bad).connect(); check(false) }
        catch let e as SSHError { check(e == .dnsFailure, "DNS: \(e)") }
    }

    await test("Passphrase передаётся ssh через механизм SSH_ASKPASS (запрос и id сервера доходят до программы)") {
        // Keychain здесь не используется: чужой процесс мог бы вызвать системный диалог с запросом пароля.
        // Чтение из Keychain проверено отдельно, а выбор записи по тексту запроса — в модульной проверке.
        let id = UUID()
        let e = endpoint("key_pass", id: id)
        func helper(_ answer: String?) throws -> String {
            let url = tempURL("askpass.sh")
            let body = answer.map { "echo \"$@\" | grep -qi passphrase && [ \"$NEXUS_ASKPASS_SERVER\" = \"\(id.uuidString)\" ] && echo '\($0)'" } ?? "exit 1"
            try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return url.path
        }
        func session(_ path: String) -> SSHSession {
            SSHSession(endpoint: e, paths: paths, askpassPath: path, keychainService: service, onTerminated: { _ in })
        }
        do { try await session(try helper(nil)).connect(); check(false, "без passphrase не должно подключаться") }
        catch is SSHError {}
        let s = session(try helper("test-passphrase-123"))
        try await s.connect()
        let r = try await s.exec("echo passphrase-ok")
        check(r.stdoutString.contains("passphrase-ok"))
        await s.disconnect()
        do { try await session(try helper("wrong")).connect(); check(false, "неверный passphrase") }
        catch is SSHError {}
    }

    await test("Обрыв соединения: пользователь уведомлён, причина указана") {
        let box = TerminationBox()
        let e = endpoint("key_plain")
        let s = makeSession(e, box: box)
        try await s.connect()
        _ = await sh("/usr/bin/pkill", ["-f", "ControlPath=\(paths.controlPath(for: e.serverID))"])
        await checkA(await waitUntil(5) { box.fired }, "уведомление об обрыве")
        check(box.error != nil, "обрыв — это ошибка, а не ручное отключение")
        await checkA(!(await s.isConnected))
    }

    // MARK: ConnectionManager и ServerConnection (весь сценарий как в приложении)

    await test("Менеджер: подтверждение ключа → подключение → задержка → отключение") {
        try? FileManager.default.removeItem(at: paths.appKnownHosts)
        let store = ServerStore(store: JSONFileStore(url: tempURL("servers.json")))
        let profile = ServerProfile(name: "локальный", host: "127.0.0.1", port: 2222, username: me,
                                    authMethod: .key, keyPath: "\(dir)/key_plain")
        store.add(profile)
        let manager = ConnectionManager(servers: store, secrets: InMemorySecretStore(), paths: paths,
                                        askpassPath: nil, keychainService: service)
        guard let conn = manager.connection(for: profile.id) else { check(false, "нет соединения"); return }
        check(conn.state == .disconnected)

        conn.connect()
        await checkA(await waitUntil(15) { conn.state == .awaitingHostKey }, "ждём подтверждения, состояние: \(conn.state)")
        check(manager.challengeConnection === conn)
        check(conn.challenge?.kind == .unknown && conn.challenge?.scanned.isEmpty == false)

        // Отказ пользователя.
        conn.rejectChallenge()
        check(conn.state == .disconnected && conn.lastError != nil && manager.challengeConnection == nil)
        check(!FileManager.default.fileExists(atPath: paths.appKnownHosts.path))

        // Согласие.
        conn.connect()
        await checkA(await waitUntil(15) { conn.state == .awaitingHostKey })
        conn.acceptChallenge()
        await checkA(await waitUntil(20) { conn.state == .connected }, "подключение, состояние: \(conn.state)")
        await checkA(await waitUntil(10) { conn.latencyMs != nil }, "задержка должна появиться")
        check(!conn.trustedKeys.isEmpty)
        check(manager.connectedCount == 1)
        let updated = store.server(id: profile.id)
        check(updated?.lastConnectedAt != nil, "время последнего подключения сохранено")

        let r = try await conn.exec("echo через-менеджер")
        check(r.stdoutString.contains("через-менеджер"))

        // Обрыв → автопереподключение (ограниченное).
        _ = await sh("/usr/bin/pkill", ["-f", "ControlPath=\(paths.controlPath(for: profile.id))"])
        await checkA(await waitUntil(5) { if case .reconnecting = conn.state { return true } else { return false } },
              "ожидали переподключение, состояние: \(conn.state)")
        await checkA(await waitUntil(25) { conn.state == .connected }, "после переподключения, состояние: \(conn.state)")

        // Ручное отключение не вызывает переподключения.
        conn.disconnect()
        check(conn.state == .disconnected)
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        check(conn.state == .disconnected, "не должно переподключаться само, состояние: \(conn.state)")
        check(manager.connectedCount == 0)

        // Повторное подключение теперь без вопросов (ключ доверенный).
        conn.connect()
        await checkA(await waitUntil(20) { conn.state == .connected }, "повторное подключение: \(conn.state)")
        conn.disconnect()

        // Подмена ключа сервера: ssh отклоняет, пользователь получает предупреждение.
        try? FileManager.default.removeItem(at: paths.appKnownHosts)
        let other = HostKeyVerifier.parseKeyLines(
            "[127.0.0.1]:2222 " + (try String(contentsOfFile: "\(dir)/host2_ed25519.pub")))
        try verifier.trust(other, host: "127.0.0.1", port: 2222)
        conn.connect()
        await checkA(await waitUntil(20) { conn.state == .awaitingHostKey }, "подмена: \(conn.state)")
        check(conn.challenge?.kind == .changed, "должно быть предупреждение о смене ключа")
        check(conn.challenge?.known.isEmpty == false && conn.challenge?.scanned.isEmpty == false)
        conn.rejectChallenge()
        check(conn.state == .disconnected, "после отказа подключения нет")
        conn.connect()
        await checkA(await waitUntil(20) { conn.state == .awaitingHostKey })
        conn.acceptChallenge()
        await checkA(await waitUntil(20) { conn.state == .connected }, "после явной замены: \(conn.state)")
        conn.disconnect()

        // Удаление сервера.
        manager.removeServer(id: profile.id)
        check(store.servers.isEmpty && manager.connection(for: profile.id) == nil)
    }

    await test("Менеджер: ошибки показываются и не вызывают бесконечных повторов") {
        let store = ServerStore(store: JSONFileStore(url: tempURL("servers.json")))
        let profile = ServerProfile(name: "закрытый порт", host: "127.0.0.1", port: 2299, username: me,
                                    authMethod: .key, keyPath: "\(dir)/key_plain")
        store.add(profile)
        let manager = ConnectionManager(servers: store, secrets: InMemorySecretStore(), paths: paths,
                                        askpassPath: nil, keychainService: service)
        let conn = manager.connection(for: profile.id)!
        conn.connect()
        // Сначала host key scan не получит ключей → понятная ошибка, а не зависание.
        await checkA(await waitUntil(30) { if case .failed = conn.state { return true } else { return false } },
              "состояние: \(conn.state)")
        check(conn.lastError?.isEmpty == false)

        // Невалидный профиль не доходит до сети.
        var bad = profile; bad.host = "-oProxyCommand=evil"
        store.update(bad)
        conn.connect()
        await checkA(await waitUntil(5) { if case .failed = conn.state { return true } else { return false } })
        check(conn.lastError?.isEmpty == false)
    }

    await test("Менеджер: пароль не сохранён — понятная ошибка без обращения к сети") {
        let store = ServerStore(store: JSONFileStore(url: tempURL("servers.json")))
        let profile = ServerProfile(name: "парольный", host: "127.0.0.1", port: 2222, username: me, authMethod: .password)
        store.add(profile)
        let manager = ConnectionManager(servers: store, secrets: InMemorySecretStore(), paths: paths,
                                        askpassPath: nil, keychainService: service)
        let conn = manager.connection(for: profile.id)!
        conn.connect()
        await checkA(await waitUntil(5) { if case .failed = conn.state { return true } else { return false } })
        check(conn.lastError == L10n.t("ssh.error.invalidProfile", L10n.t("validation.passwordMissing")), "\(conn.lastError ?? "")")
    }

    await test("Мониторинг через настоящий SSH: команда доходит через login-оболочку и разбирается") {
        let f = try LinuxFixture(step: 0)
        defer { f.cleanup() }
        let s = makeSession(endpoint("key_plain"))
        try await s.connect()
        // Та же команда, что отправляет приложение; пути фикстуры — через переменные окружения.
        let inner = MetricsScript.remoteCommand(for: MetricsScript.sampleScript(.init(includeProcesses: true)))
        let cmd = inner.replacingOccurrences(
            of: "| sh",
            with: "| NEXUS_PROC=\(f.proc) NEXUS_SYS=\(f.sys) NEXUS_ETC=\(f.etc) PATH=\(f.bin):/usr/bin:/bin:/usr/sbin:/sbin sh")
        let r = try await s.exec(cmd, timeout: 30)
        let raw = MetricsParser.parseSample(r.stdoutString)
        check(raw.complete && raw.memory?.total == 16_384_000 * 1024, "ssh-вывод: \(r.stdoutString.prefix(200)) / \(r.stderr)")
        check(raw.topCPU?.first?.command == "nginx" && raw.gpus?.count == 2)

        let st = try await s.exec(MetricsScript.remoteCommand(for: MetricsScript.staticScript()), timeout: 30)
        let info = MetricsParser.parseStatic(st.stdoutString)
        check(info.os == "Darwin" && !info.isLinux, "реальный сервер (macOS): \(info.os)")
        await s.disconnect()
    }

    await test("Dashboard на реальном соединении: сервер не Linux → понятное «не поддерживается»") {
        try? FileManager.default.removeItem(at: paths.appKnownHosts)
        try await trustLocalhost()
        let store = ServerStore(store: JSONFileStore(url: tempURL("servers.json")))
        let profile = ServerProfile(name: "mac", host: "127.0.0.1", port: 2222, username: me,
                                    authMethod: .key, keyPath: "\(dir)/key_plain")
        store.add(profile)
        let manager = ConnectionManager(servers: store, secrets: InMemorySecretStore(), paths: paths,
                                        askpassPath: nil, keychainService: service)
        let conn = manager.connection(for: profile.id)!
        conn.connect()
        await checkA(await waitUntil(20) { conn.state == .connected }, "\(conn.state)")
        let svc = manager.monitoring(for: profile.id)!
        svc.start(interval: 1)
        await checkA(await waitUntil(15) { if case .unsupported = svc.phase { return true } else { return false } }, "\(svc.phase)")
        check(svc.phase == .unsupported("Darwin") && svc.snapshot == nil, "никаких выдуманных цифр")
        svc.stop()
        // Отчёт для не-Linux — ошибка, а не пустой файл.
        do { _ = try await svc.collectForReport(); check(false, "ожидали ошибку") }
        catch { check(error.localizedDescription.contains("Darwin"), error.localizedDescription) }
        conn.disconnect()
    }

    _ = await sh("/usr/bin/pkill", ["-f", "nxc/"])
    try? FileManager.default.removeItem(at: runDir)
}
