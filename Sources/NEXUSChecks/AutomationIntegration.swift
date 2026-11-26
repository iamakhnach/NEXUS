import Foundation
import NEXUSKit

/// Команды, сценарии и редактор на настоящем SSH (127.0.0.1:2222).
@MainActor
func runAutomationIntegration(fixtureDir dir: String) async {
    print("\n— Автоматизация на настоящем SSH (127.0.0.1:2222) —")
    let me = NSUserName()
    let work = tempURL("w").deletingLastPathComponent()
    let runDir = FileManager.default.temporaryDirectory.appendingPathComponent("nxa", isDirectory: true)
    let paths = SSHPaths(appKnownHosts: work.appendingPathComponent("known_hosts"), systemKnownHosts: nil, runDirectory: runDir)
    let verifier = HostKeyVerifier(paths: paths)
    guard let keys = try? await verifier.scan(host: "127.0.0.1", port: 2222), !keys.isEmpty else {
        print("  ✗ sshd на 2222 недоступен"); failures += 1; total += 1; return
    }
    try? verifier.trust(keys, host: "127.0.0.1", port: 2222)
    let servers = ServerStore(store: JSONFileStore(url: tempURL("servers.json")))
    let profile = ServerProfile(name: "локальный", host: "127.0.0.1", port: 2222, username: me, authMethod: .key, keyPath: "\(dir)/key_plain")
    servers.add(profile)
    let manager = ConnectionManager(servers: servers, secrets: InMemorySecretStore(), paths: paths, askpassPath: nil, keychainService: "app.nexus.NEXUS.checks")
    let admin = AdminWorkspace(connections: manager)
    let conn = manager.connection(for: profile.id)!
    conn.connect()
    await checkA(await waitUntil(20) { conn.state == .connected }, "\(conn.state)")
    let store = tempURL("lib").deletingLastPathComponent()
    let lib = CommandLibrary(connections: manager, admin: admin, terminal: nil,
                             commandsStore: JSONFileStore(url: store.appendingPathComponent("c.json")), runsStore: JSONFileStore(url: store.appendingPathComponent("r.json")))
    let scn = ScenarioLibrary(connections: manager, admin: admin, store: JSONFileStore(url: store.appendingPathComponent("s.json")), historyStore: JSONFileStore(url: store.appendingPathComponent("sr.json")))

    await test("Команда в фоне: параметр с кавычками, кириллица, код возврата и вывод в истории") {
        let c = SavedCommand(name: "эхо", text: "echo {{msg}}; echo err >&2; exit {{code}}", params: [CommandParam(name: "msg"), CommandParam(name: "code", defaultValue: "0")], target: .background)
        check(lib.save(c) == nil)
        let o = try lib.run(c, serverID: profile.id, values: ["msg": "привет 'мир' $(id)", "code": "3"])
        guard case .background(let runID) = o else { check(false); return }
        await checkA(await waitUntil(15) { lib.runs.first { $0.id == runID }?.end != nil })
        let run = lib.runs.first { $0.id == runID }!
        check(run.exitCode == 3 && run.output.contains("привет 'мир' $(id)") && run.output.contains("err") && !run.ok, "\(run)")
        check(lib.runs(for: c.id).count == 1)
    }

    await test("Сценарий на сервере: условия и ветвление по реальным кодам возврата, журнал и история") {
        let fix = ScenarioStep(title: "починка", text: "echo починено")
        let final = ScenarioStep(title: "финал", text: "echo готово")
        let s = Scenario(name: "Интеграция", steps: [
            ScenarioStep(title: "проверка", text: "test -d /definitely-missing", onFailure: .goTo(fix.id)),
            ScenarioStep(title: "не выполнится", text: "echo не должно", onSuccessGoTo: final.id),
            fix, final,
        ])
        check(lib.save(SavedCommand(name: "x", text: "ls")) == nil)
        check(scn.save(s) == nil)
        scn.start(s, servers: [profile.id])
        await checkA(await waitUntil(30) { !scn.history.isEmpty && scn.live.isEmpty })
        let r = scn.history.last!
        check(r.status == .ok && r.logs.map(\.title) == ["проверка", "починка", "финал"], "\(r.logs.map(\.title)) \(r.status) \(String(describing: r.failureReason))")
        check(r.logs[0].status == .failed && r.logs[0].exitCode == 1 && r.logs[2].output.contains("готово"))
        // Отмена: долгая пауза прерывается.
        let slow = Scenario(name: "Долгий", steps: [ScenarioStep(title: "ждём", kind: .pause, pauseSeconds: 600)])
        _ = scn.save(slow)
        scn.start(slow, servers: [profile.id])
        await checkA(await waitUntil(5) { !scn.live.isEmpty })
        scn.cancelAll()
        await checkA(await waitUntil(10) { scn.live.isEmpty && scn.history.last?.scenarioName == "Долгий" })
        check(scn.history.last?.status == .cancelled)
    }

    await test("Редактор: файл через ssh -s sftp, сохранение, конфликт") {
        let fm = FileManager.default
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let raw = tempURL("cfgi").deletingLastPathComponent()
        let root = realpath(raw.path, &buf) != nil ? String(cString: buf) : raw.path
        defer { try? fm.removeItem(atPath: root) }
        let file = root + "/app.yaml"
        try "name: тест\n".write(toFile: file, atomically: true, encoding: .utf8)
        let editor = ConfigEditorStore(connection: conn, bundle: admin.bundle(for: conn), path: file)
        defer { editor.close() }
        editor.load()
        await checkA(await waitUntil(15) { editor.state == .ready })
        check(editor.text == "name: тест\n" && editor.format == .yaml && !editor.isDirty)
        editor.text = "name: тест\nport: 8080\n"
        check(editor.isDirty)
        editor.save()
        await checkA(await waitUntil(15) { !editor.isDirty && editor.lastBackup != nil })
        try check(try String(contentsOfFile: file, encoding: .utf8) == "name: тест\nport: 8080\n")
        try "чужое\n".write(toFile: file, atomically: false, encoding: .utf8)
        editor.text = "моё\n"
        editor.save()
        await checkA(await waitUntil(15) { editor.conflict })
        try check(try String(contentsOfFile: file, encoding: .utf8) == "чужое\n", "при конфликте чужое не затёрто")
        editor.save(force: true)
        await checkA(await waitUntil(15) { !editor.isDirty })
        try check(try String(contentsOfFile: file, encoding: .utf8) == "моё\n")
    }

    conn.disconnect()
    _ = await waitUntil(5) { conn.state == .disconnected }
}
