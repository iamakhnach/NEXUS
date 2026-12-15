import Foundation
import NEXUSKit

/// Управление моделью через AIStore на настоящем SSH (127.0.0.1:2222) с поддельным llama-server:
/// запуск, готовность API, повторный запуск, остановка, чужой процесс, журнал, ключ.
@MainActor
func runAIIntegration(fixtureDir dir: String) async {
    print("\n— ИИ-сервер на настоящем SSH (127.0.0.1:2222, поддельный llama-server) —")
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let build = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-ai-build")
    try? FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
    guard AIFixture.compileFake(source: repo.appendingPathComponent("scripts/fake-llama-server.c").path, into: build) else {
        print("(cc недоступен: проверка пропущена)"); return
    }
    let me = NSUserName()
    let work = tempURL("w").deletingLastPathComponent()
    let runDir = FileManager.default.temporaryDirectory.appendingPathComponent("nxi", isDirectory: true)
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
    guard conn.state == .connected else { return }

    // Каталог на сервере (он же локальная машина): всё в отдельной папке, состояние — в профиле с уникальным id.
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-aiint-\(UUID().uuidString.prefix(8))")
    let fm = FileManager.default
    try? fm.createDirectory(at: root.appendingPathComponent("model"), withIntermediateDirectories: true)
    try? fm.copyItem(at: build.appendingPathComponent("fake-llama-server"), to: root.appendingPathComponent("llama-server"))
    try? Data("fake".utf8).write(to: root.appendingPathComponent("model/m.gguf"))
    let port = AIFixture.freePort()
    let pid = "it-" + UUID().uuidString.prefix(8).lowercased()
    var prof = AIModelProfile(id: String(pid), name: "Интеграция", host: "127.0.0.1")
    prof.binaryPath = root.appendingPathComponent("llama-server").path
    prof.cliPath = root.appendingPathComponent("llama-cli").path
    prof.modelsRoot = root.path
    prof.modelDir = root.appendingPathComponent("model").path
    prof.modelFile = "m.gguf"
    prof.port = port
    prof.apiKeyFile = root.appendingPathComponent("key").path
    prof.gpuLayers = 7
    prof.startTimeoutSeconds = 40
    prof.stopTimeoutSeconds = 10
    let ai = admin.bundle(for: conn).ai
    defer {
        let sd = NSHomeDirectory() + "/.local/share/nexus-ai/\(pid)"
        try? fm.removeItem(atPath: sd)
        try? fm.removeItem(at: root)
    }
    func listing() -> [Int] {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/ps"); p.arguments = ["-axww", "-o", "pid=,args="]
        let pipe = Pipe(); p.standardOutput = pipe; try? p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { l in
            let s = l.trimmingCharacters(in: .whitespaces)
            guard s.contains(prof.binaryPath), s.contains("--port \(port)") else { return nil }
            return Int(s.split(separator: " ").first ?? "")
        }
    }
    defer { for p in listing() { kill(Int32(p), SIGKILL) } }

    await test("AIStore по SSH: профиль сохраняется, ключ создаётся на сервере и не попадает в приложение") {
        check(ai.saveProfile(prof) == nil)
        ai.selectedID = prof.id
        check(ai.profile.port == port)
        await ai.createKey()
        let k = try String(contentsOfFile: prof.apiKeyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        check(k.count >= 32, "ключ создан")
        let attrs = try fm.attributesOfItem(atPath: prof.apiKeyFile)
        check((attrs[.posixPermissions] as? Int ?? 0) & 0o077 == 0, "права 600")
        check(!(ai.notice ?? "").contains(k), "значение ключа не показывается")
        await ai.createKey()
        check(ai.notice == L10n.t("ai.key.exists"), "существующий ключ не перезаписывается: \(ai.notice ?? "")")
    }

    await test("AIStore по SSH: без NVIDIA GPU запуск с -ngl 7 отклоняется проверкой, процесс не создаётся") {
        let hasSmi = FileManager.default.isExecutableFile(atPath: "/usr/bin/nvidia-smi")
        if hasSmi { return }
        let ok = await ai.startModel()
        check(!ok && listing().isEmpty && ai.preflight.contains { $0.status == .fail }, "\(ai.state) \(ai.preflight)")
        check((ai.notice ?? "").contains("nvidia-smi") || ai.state != .stopped, "понятная причина: \(ai.notice ?? "")")
        // Дальше проверяем остальное без GPU: -ngl 0.
        var cpu = ai.profile; cpu.gpuLayers = 0
        check(ai.saveProfile(cpu) == nil)
    }

    await test("AIStore по SSH: запуск → API готово → состояние «Работает», PID, журнал; второй запуск невозможен") {
        let ok = await ai.startModel()
        check(ok, "запуск: \(ai.notice ?? "") \(ai.startLog)")
        check(ai.state == .running, "\(ai.state)")
        check(listing().count == 1, "один процесс: \(listing())")
        check(ai.snapshot?.process?.pid == listing().first && ai.snapshot?.portListening == true && ai.snapshot?.health == .ok)
        let again = await ai.startModel()
        check(!again && listing().count == 1, "дубликат не создаётся: \(listing())")
        await ai.loadLogs(lines: 50)
        check(!ai.logLines.isEmpty, "журнал прочитан")
        let secret = try String(contentsOfFile: prof.apiKeyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        check(!ai.logLines.map(\.text).joined().contains(secret), "ключ не в журнале")
    }

    await test("AIStore по SSH: проверка API и тест генерации (ключ читается только на сервере)") {
        await ai.checkAPI()
        check(ai.health?.healthCode == 200 && ai.health?.modelsCode == 200, "\(String(describing: ai.health))")
        let r = await ai.runGenerationTest(prompt: "привет", maxTokens: 16)
        check(r?.ok == true, "\(String(describing: r))")
        let key = try String(contentsOfFile: prof.apiKeyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        check(!(r?.content ?? "").contains(key) && !(r?.error ?? "").contains(key))
        await ai.loadProcesses()
        check(ai.processes.contains { $0.pid == listing().first }, "процесс виден в списке процессов ИИ")
    }

    await test("AIStore по SSH: перезапуск даёт новый PID без дубликатов; остановка SIGTERM; повторная остановка безопасна") {
        let before = listing().first
        await ai.restartModel()
        check(ai.state == .running && listing().count == 1 && listing().first != before, "\(ai.state) \(listing()) было \(String(describing: before))")
        let stopped = await ai.stopModel()
        check(stopped && listing().isEmpty && ai.state == .stopped, "\(ai.state) \(listing())")
        let again = await ai.stopModel()
        check(again && listing().isEmpty)
    }

    await test("AIStore по SSH: чужой процесс с тем же файлом и портом не трогается, помечается «внешний»") {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: prof.binaryPath)
        p.arguments = ["-m", prof.modelDir + "/m.gguf", "--host", "127.0.0.1", "--port", String(port)]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run()
        defer { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }
        await checkA(await waitUntil(15) { !listing().isEmpty })
        _ = await ai.refreshOnce()
        if case .external(let x) = ai.state { check(Int(x) == Int(p.processIdentifier), "\(x)") } else { check(false, "\(ai.state)") }
        _ = await ai.stopModel()
        check(listing().contains(Int(p.processIdentifier)), "чужой процесс остался жив")
        let started = await ai.startModel()
        check(!started && listing().count == 1, "запуск поверх чужого процесса заблокирован")
    }
}

/// Несколько экземпляров одной модели, каталог моделей и контроллер на настоящем SSH.
@MainActor
func runAIStudioIntegration(fixtureDir dir: String) async {
    print("\n— AI Studio на настоящем SSH: каталог, несколько экземпляров, контроллер —")
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let build = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-ai-build")
    try? FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
    guard AIFixture.compileFake(source: repo.appendingPathComponent("scripts/fake-llama-server.c").path, into: build) else { print("(cc недоступен: проверка пропущена)"); return }
    let me = NSUserName()
    let work = tempURL("w").deletingLastPathComponent()
    let runDir = FileManager.default.temporaryDirectory.appendingPathComponent("nxs", isDirectory: true)
    let paths = SSHPaths(appKnownHosts: work.appendingPathComponent("known_hosts"), systemKnownHosts: nil, runDirectory: runDir)
    let verifier = HostKeyVerifier(paths: paths)
    guard let keys = try? await verifier.scan(host: "127.0.0.1", port: 2222), !keys.isEmpty else { print("  ✗ sshd на 2222 недоступен"); failures += 1; total += 1; return }
    try? verifier.trust(keys, host: "127.0.0.1", port: 2222)
    let servers = ServerStore(store: JSONFileStore(url: tempURL("servers.json")))
    let profile = ServerProfile(name: "локальный", host: "127.0.0.1", port: 2222, username: me, authMethod: .key, keyPath: "\(dir)/key_plain")
    servers.add(profile)
    let manager = ConnectionManager(servers: servers, secrets: InMemorySecretStore(), paths: paths, askpassPath: nil, keychainService: "app.nexus.NEXUS.checks")
    let admin = AdminWorkspace(connections: manager)
    let conn = manager.connection(for: profile.id)!
    conn.connect()
    await checkA(await waitUntil(20) { conn.state == .connected }, "\(conn.state)")
    guard conn.state == .connected else { return }
    let runner = admin.bundle(for: conn).runner

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("nexus-aistudio-\(UUID().uuidString.prefix(8))")
    try? fm.createDirectory(at: root.appendingPathComponent("models"), withIntermediateDirectories: true)
    try? fm.copyItem(at: build.appendingPathComponent("fake-llama-server"), to: root.appendingPathComponent("llama-server"))
    try? GGUFBuilderPublic.model(arch: "gpt-oss", fileType: 38, ctx: 4096).write(to: root.appendingPathComponent("models/one.gguf"))
    try? GGUFBuilderPublic.model(arch: "llama", name: "Второй", fileType: 15, ctx: 8192).write(to: root.appendingPathComponent("models/two.gguf"))
    let regURL = root.appendingPathComponent("registry.json")
    let studio = AIStudioStore(serverID: profile.id, serverHost: "127.0.0.1", storeURL: regURL)
    let ctl = AIInstanceController(studio: studio, runner: runner, connection: conn)
    let launchStore = AILaunchStore(url: root.appendingPathComponent("launches.json"))
    ctl.launches = launchStore
    var instanceIDs: [String] = []
    defer {
        for id in instanceIDs { try? fm.removeItem(atPath: NSHomeDirectory() + "/.local/share/nexus-ai/\(id)") }
        for pid in procs(root.appendingPathComponent("llama-server").path) { kill(Int32(pid), SIGKILL) }
        try? fm.removeItem(at: root)
    }
    func procs(_ bin: String, port: Int? = nil) -> [Int] {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/ps"); p.arguments = ["-axww", "-o", "pid=,args="]
        let pipe = Pipe(); p.standardOutput = pipe; try? p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { l in
            let s = l.trimmingCharacters(in: .whitespaces)
            guard s.contains(bin) else { return nil }
            if let port, !s.contains("--port \(port)") { return nil }
            return Int(s.split(separator: " ").first ?? "")
        }
    }
    let bin = root.appendingPathComponent("llama-server").path
    let portA = AIFixture.freePort()
    var portB = AIFixture.freePort()
    while portB == portA { portB = AIFixture.freePort() }

    await test("Каталог по SSH: модели находятся, метаданные читаются, runtime определяется") {
        let res = try await AIModelCatalog.scan(roots: [root.appendingPathComponent("models").path], serverID: profile.id, runner: runner)
        check(res.artifacts.count == 2 && res.artifacts.contains { $0.metadata?.quantization == "Q4_K_M" } && res.artifacts.contains { $0.metadata?.quantization == "MXFP4" }, "\(res.artifacts.map(\.metadata))")
        studio.mergeDiscovered(res.artifacts, scannedRoots: [root.appendingPathComponent("models").path])
        let found = LlamaCppRuntime().parseDiscovery(try await runner.run(LlamaCppRuntime().discoverScript(extraDirectories: [root.path]), timeout: 20).stdout)
        check(found.contains(bin), "\(found)")
        var install = AIRuntimeInstall(id: "rt", serverID: profile.id, kind: .llamaCpp, name: "llama.cpp", binaryPath: bin, cliPath: root.appendingPathComponent("llama-cli").path)
        let det = await LlamaCppRuntime().detect(install, runner: runner)
        install = det.install
        check(install.version?.contains("fake") == true && install.lastError == nil && install.detectedAt != nil, "\(String(describing: install.version)) \(String(describing: install.lastError))")
        check(studio.saveRuntime(install) == nil)
        let bad = await LlamaCppRuntime().detect(AIRuntimeInstall(id: "x", serverID: profile.id, kind: .llamaCpp, name: "x", binaryPath: root.path + "/нет", cliPath: root.path + "/нет2"), runner: runner)
        check(bad.install.lastError != nil && bad.install.version == nil, "отсутствующий runtime — явная ошибка")
    }

    await test("Несколько экземпляров одной модели: запуск обоих, у каждого свой PID и порт, без дубликатов") {
        guard let art = studio.registry.artifacts.first(where: { $0.metadata?.quantization == "MXFP4" }) else { check(false, "нет модели"); return }
        check(studio.saveConfig(AILaunchConfig(id: "c1", name: "CPU", values: ["-ngl": "0", "-c": "4096"], startTimeoutSeconds: 40, stopTimeoutSeconds: 10)) == nil)
        check(studio.saveConfig(AILaunchConfig(id: "c2", name: "CPU 2", values: ["-ngl": "0", "-c": "2048", "-t": "2"], startTimeoutSeconds: 40, stopTimeoutSeconds: 10)) == nil)
        let keyA = root.appendingPathComponent("keyA").path, keyB = root.appendingPathComponent("keyB").path
        guard case .success(let a) = studio.createInstance(name: "A", artifactID: art.id, configID: "c1", runtimeID: "rt", host: "127.0.0.1", port: portA, apiKeyFile: keyA),
              case .success(let b) = studio.createInstance(name: "B", artifactID: art.id, configID: "c2", runtimeID: "rt", host: "127.0.0.1", port: portB, apiKeyFile: keyB) else { check(false, "создание"); return }
        instanceIDs = [a.id, b.id]
        check(studio.createInstance(name: "C", artifactID: art.id, configID: "c1", runtimeID: "rt", host: "127.0.0.1", port: portA, apiKeyFile: keyA).isFailure, "конфликт порта")
        check(ctl.status(a.id).status == .unknown, "до первого опроса состояние неизвестно")
        await ctl.createKey(a.id); await ctl.createKey(b.id)
        let okA = await ctl.start(a.id)
        check(okA && ctl.status(a.id).status == .running, "A: \(ctl.status(a.id).status) \(ctl.notice ?? "")")
        let okB = await ctl.start(b.id)
        check(okB && ctl.status(b.id).status == .running, "B: \(ctl.status(b.id).status) \(ctl.notice ?? "")")
        let pa = procs(bin, port: portA), pb = procs(bin, port: portB)
        check(pa.count == 1 && pb.count == 1 && pa != pb, "два процесса: \(pa) \(pb)")
        check(ctl.status(a.id).pid == pa.first && ctl.status(b.id).pid == pb.first, "PID экземпляров совпадают с процессами")
        check(ctl.status(a.id).rssBytes != nil && ctl.status(a.id).uptimeSeconds != nil)
        let again = await ctl.start(a.id)
        check(!again || procs(bin, port: portA).count == 1, "повторный запуск не создаёт процесс")
        check(procs(bin, port: portA).count == 1 && procs(bin, port: portA) == pa, "тот же процесс: \(procs(bin, port: portA))")
        // Параметры раздельные: -c 4096 у A, -c 2048 и -t 2 у B.
        let argsA = try studio.launchSpec(for: a.id).arguments, argsB = try studio.launchSpec(for: b.id).arguments
        check(argsA.contains("4096") && !argsA.contains("-t") && argsB.contains("2048") && argsB.contains("-t"))
        // API, список моделей и сведения о загруженной модели.
        let h = await ctl.checkAPI(b.id)
        check(h?.healthCode == 200 && h?.modelsCode == 200 && h?.loadedModelPath == art.path && h?.loadedContext == 2048, "\(String(describing: h))")
        check(studio.endpoint(b.endpointID)?.cachedModels.isEmpty == false, "список моделей endpoint сохранён")
        let log = await ctl.logs(a.id, lines: 20)
        check(!log.isEmpty)
        // Запуск разобран автоматически после готовности API: слои и буферы из журнала, история запусков, время загрузки измерено.
        let rec = launchStore.latest(instanceID: a.id)
        check(rec?.layout.gpuLayers == 0 && rec?.layout.totalLayers == 25 && rec?.layout.cpuLayers == 25 && rec?.requested["-ngl"] == "0" && rec?.layout.contextSize == 4096, "\(String(describing: rec?.layout))")
        check(rec?.pid == ctl.status(a.id).pid && rec?.layout.bufferMiB(device: "CPU", kind: .compute) == 110, "буферы CPU без GPU: \(String(describing: rec?.layout.buffers))")
        check((ctl.startupDurations[a.id] ?? 0) > 0 && (ctl.startupDurations[a.id] ?? 99) < 40, "время загрузки измерено: \(String(describing: ctl.startupDurations[a.id]))")
        let again2 = await ctl.captureLaunch(a.id)
        check(again2?.id == rec?.id && launchStore.records(instanceID: a.id).count == 1, "повторный разбор не создаёт дубликат")
    }

    await test("Чат через SSH: потоковый ответ с фактической статистикой, ошибки, отмена; текст диалога не попадает в аргументы процессов") {
        guard let b = studio.registry.instances.first(where: { $0.name == "B" }), let ep = studio.endpoint(b.endpointID) else { check(false, "нет экземпляра B"); return }
        let t = AISSHTransport(executor: conn, baseURL: ep.baseURL, keyFile: ep.remoteKeyFile)
        let caps = LlamaCppRuntime().capabilities
        func body(_ text: String) throws -> Data { try AIChatWire.body(model: "m", turns: [AIChatTurn(role: .user, content: text)], params: AIChatParams(), capabilities: caps) }
        let models = try await t.listModels()
        check(models == ["gpt-oss-20b"], "\(models)")
        let ttft = await AIChatGenerator.run(transport: t, body: try body("[[ttft]] привет")) { _, _ in }
        check(ttft.status == .complete && (ttft.stats.firstTokenSeconds ?? 0) >= 0.35 && (ttft.stats.firstTokenSeconds ?? 9) < 5, "TTFT через SSH: \(String(describing: ttft.stats.firstTokenSeconds))")
        let r = await AIChatGenerator.run(transport: t, body: try body("привет")) { _, _ in }
        check(r.status == .complete && r.content.hasPrefix("слово0 слово1") && r.reasoning == "думаю " && r.stats.promptTokens == 12 && r.stats.completionTokens == 6 && r.stats.generationPerSecond == 50, "\(r)")
        let bad = AISSHTransport(executor: conn, baseURL: ep.baseURL, keyFile: root.path + "/нет-ключа")
        let denied = await AIChatGenerator.run(transport: bad, body: try body("привет")) { _, _ in }
        check(denied.status == .failed && denied.error == AIChatError.unauthorized.errorDescription, "\(denied)")
        let e400 = await AIChatGenerator.run(transport: t, body: try body("[[err400]]")) { _, _ in }
        check(e400.status == .failed && e400.error?.contains("top_p") == true, "\(e400)")
        let empty = await AIChatGenerator.run(transport: t, body: try body("[[empty]]")) { _, _ in }
        check(empty.status == .failed && empty.error == AIChatError.empty.errorDescription)
        let cut = await AIChatGenerator.run(transport: t, body: try body("[[cut]]")) { _, _ in }
        check(cut.status == .partial && cut.content.hasPrefix("слово0"), "\(cut)")
        let dead = AISSHTransport(executor: conn, baseURL: "http://127.0.0.1:1/v1", keyFile: nil)
        let down = await AIChatGenerator.run(transport: dead, body: try body("x")) { _, _ in }
        check(down.status == .failed && down.error?.isEmpty == false, "API недоступен: \(down)")
        // Отмена длинного ответа и проверка, что текст диалога не виден в аргументах процессов.
        let marker = "МАРКЕР-" + UUID().uuidString.prefix(8)
        let task = Task { @MainActor in await AIChatGenerator.run(transport: t, body: try! body("[[long]] " + marker)) { _, _ in } }
        try await Task.sleep(nanoseconds: 700_000_000)
        let ps = Process(); ps.executableURL = URL(fileURLWithPath: "/bin/ps"); ps.arguments = ["-axww", "-o", "args="]
        let pipe = Pipe(); ps.standardOutput = pipe; try ps.run()
        let listing = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); ps.waitUntilExit()
        check(!listing.contains(marker) && !listing.contains(Data(marker.utf8).base64EncodedString().prefix(16)), "текст диалога не в аргументах процессов")
        let t0 = Date(); task.cancel()
        let c = await task.value
        check(c.status == .cancelled && c.content.hasPrefix("слово0") && Date().timeIntervalSince(t0) < 3, "отмена: \(c.status) за \(Date().timeIntervalSince(t0)) с")
        await checkA(await waitUntil(5) { procs(bin, port: b.port).count == 1 }, "сервер жив после отмены клиента")
    }

    await test("Остановка одного экземпляра не затрагивает другой; чужой процесс не трогается; перезапуск без дубликатов") {
        guard let a = studio.registry.instances.first(where: { $0.name == "A" }), let b = studio.registry.instances.first(where: { $0.name == "B" }) else { check(false); return }
        let pbBefore = procs(bin, port: b.port)
        let stopped = await ctl.stop(a.id)
        check(stopped && ctl.status(a.id).status == .stopped && procs(bin, port: a.port).isEmpty, "A остановлен: \(ctl.status(a.id).status)")
        await ctl.refreshAll()
        check(ctl.status(b.id).status == .running && procs(bin, port: b.port) == pbBefore, "B не затронут")
        // Чужой процесс на порту A.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["-m", root.path + "/models/one.gguf", "--host", "127.0.0.1", "--port", String(a.port)]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run()
        defer { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }
        await checkA(await waitUntil(15) { !procs(bin, port: a.port).isEmpty })
        await ctl.refresh(a.id)
        if case .external = ctl.status(a.id).status {} else { check(false, "\(ctl.status(a.id).status)") }
        let externalStopped = await ctl.stop(a.id)
        check(!externalStopped && procs(bin, port: a.port).contains(Int(p.processIdentifier)),
              "остановка чужого процесса отклонена, процесс жив")
        let blocked = await ctl.start(a.id)
        check(!blocked && procs(bin, port: a.port).count == 1, "запуск поверх чужого процесса заблокирован")
        kill(p.processIdentifier, SIGKILL); p.waitUntilExit()
        await checkA(await waitUntil(15) { procs(bin, port: a.port).isEmpty })
        // Перезапуск B: новый PID, один процесс.
        await ctl.restart(b.id)
        let pbAfter = procs(bin, port: b.port)
        check(ctl.status(b.id).status == .running && pbAfter.count == 1 && pbAfter != pbBefore, "перезапуск: \(pbBefore) → \(pbAfter), \(ctl.status(b.id).status)")
        // Удаление: запущенный не удаляется, остановленный удаляется вместе с endpoint.
        let removedRunning = await ctl.remove(b.id)
        check(!removedRunning && studio.instance(b.id) != nil)
        _ = await ctl.stop(b.id)
        await ctl.refresh(a.id)
        let removedStopped = await ctl.remove(b.id)
        check(removedStopped && studio.instance(b.id) == nil && studio.endpoint(b.endpointID) == nil && procs(bin).allSatisfy { $0 != pbAfter.first })
    }

    await test("Телеметрия по SSH: метрики выключены — причина и запасные источники; с --metrics — счётчики и скорость; включение метрик не перезапускает экземпляр") {
        guard let art = studio.registry.artifacts.first(where: { $0.metadata?.quantization == "MXFP4" }) else { check(false); return }
        let tel = AIInstanceTelemetryStore(studio: studio, runner: runner, connection: conn)
        check(studio.saveConfig(AILaunchConfig(id: "cm", name: "С метриками", values: ["-ngl": "0", "--metrics": "on"], startTimeoutSeconds: 40, stopTimeoutSeconds: 10)) == nil)
        let keyM = root.appendingPathComponent("keyM").path
        // Экземпляр без метрик (конфигурация c1).
        let portN = AIFixture.freePort()
        guard case .success(let n) = studio.createInstance(name: "N", artifactID: art.id, configID: "c1", runtimeID: "rt", host: "127.0.0.1", port: portN, apiKeyFile: keyM) else { check(false, "N"); return }
        instanceIDs.append(n.id)
        await ctl.createKey(n.id)
        let startedN = await ctl.start(n.id)
        check(startedN, ctl.notice ?? "")
        _ = await tel.refreshOnce(n.id)
        let rn = tel.runtime[n.id]
        check(rn?.metricsStatus == .notEnabled && rn?.slotsStatus == .ok && tel.details[n.id]?.pid == ctl.status(n.id).pid, "\(String(describing: rn?.metricsStatus))")
        check(tel.details[n.id]?.argValue("--port") == String(portN) && tel.details[n.id]?.argValue("-ngl") == "0" && tel.details[n.id]?.exePath != nil || tel.details[n.id]?.arguments.isEmpty != false, "аргументы процесса читаются из /proc (на macOS /proc нет — тогда недоступно)")
        let m0 = tel.metrics(n.id, logContext: nil)
        check(!m0.metricsEnabled && m0.generationAverage.note == L10n.t("ai.studio.rt.needMetrics") && m0.activeRequests.value == 0 && m0.activeRequests.note == "/slots", "запасной источник — слоты")
        // Включение метрик меняет только конфигурацию; процесс не перезапускается.
        let pidBefore = ctl.status(n.id).pid
        let users = studio.enableMetrics(configID: "c1")
        check(users.contains { $0.id == n.id } && studio.config("c1")?.values["--metrics"] == "on")
        await ctl.refresh(n.id)
        check(ctl.status(n.id).pid == pidBefore && ctl.status(n.id).status == .running, "экземпляр не перезапущен автоматически")
        _ = await tel.refreshOnce(n.id)
        check(tel.runtime[n.id]?.metricsStatus == .notEnabled, "метрики появятся только после перезапуска")
        await ctl.restart(n.id)
        check(ctl.status(n.id).status == .running && ctl.status(n.id).pid != pidBefore)
        _ = await tel.refreshOnce(n.id)
        check(tel.runtime[n.id]?.metricsStatus == .ok, "после перезапуска метрики включены")
        // Запрос и скорость по счётчикам.
        guard let ep = studio.endpoint(n.endpointID) else { check(false); return }
        let transport = AISSHTransport(executor: conn, baseURL: ep.baseURL, keyFile: ep.remoteKeyFile)
        _ = await tel.refreshOnce(n.id)
        let outcome = await AIChatGenerator.run(transport: transport, body: try AIChatWire.body(model: "m", turns: [AIChatTurn(role: .user, content: "привет")], params: AIChatParams(), capabilities: LlamaCppRuntime().capabilities)) { _, _ in }
        check(outcome.status == .complete)
        _ = await tel.refreshOnce(n.id)
        let m1 = tel.metrics(n.id, logContext: nil)
        check(m1.metricsEnabled && abs((m1.generationInstant.value ?? 0) - 50) < 1 && m1.generationInstant.confidence == .approximate && m1.generationAverage.value == 50, "скорость по счётчикам: \(String(describing: m1.generationInstant.value))")
        check(m1.totalSlots.value == 2 && m1.buildInfo.value == "b9999-fake" && m1.contextCapacity.value == 4096, "/props: слоты, сборка, контекст")
        check((tel.runtimeHistory[n.id]?.count ?? 0) >= 3 && (tel.histories[n.id]?.count ?? 0) >= 3, "история накапливается")
        // Экземпляр остановлен — устаревшие данные процесса не выдаются за текущие.
        _ = await ctl.stop(n.id)
        _ = await tel.refreshOnce(n.id)
        check(tel.details[n.id] == nil && tel.runtime[n.id]?.metricsStatus == .unreachable)
    }

    await test("Запуск с неверной конфигурацией и несуществующей моделью: понятная ошибка, процесс не создаётся") {
        guard let art = studio.registry.artifacts.first(where: { $0.metadata?.quantization == "Q4_K_M" }) else { check(false); return }
        let port = AIFixture.freePort()
        guard case .success(let i) = studio.createInstance(name: "Z", artifactID: art.id, configID: "c1", runtimeID: "rt", host: "127.0.0.1", port: port, apiKeyFile: root.appendingPathComponent("keyZ").path) else { check(false); return }
        instanceIDs.append(i.id)
        // Файл ключа не создан: проверка отклоняет запуск.
        let ok = await ctl.start(i.id)
        check(!ok && procs(bin, port: port).isEmpty && ctl.status(i.id).preflight.contains { $0.status == .fail }, "\(ctl.status(i.id).status) \(ctl.status(i.id).preflight)")
        if case .error = ctl.status(i.id).status {} else { check(false, "ожидали ошибку") }
        // Модель удалена с диска.
        await ctl.createKey(i.id)
        try? fm.removeItem(at: root.appendingPathComponent("models/two.gguf"))
        let ok2 = await ctl.start(i.id)
        check(!ok2 && procs(bin, port: port).isEmpty, "модель не найдена")
    }
}

enum GGUFBuilderPublic {
    static func u32(_ v: UInt32) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 4) }
    static func u64(_ v: UInt64) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 8) }
    static func str(_ s: String) -> Data { u64(UInt64(s.utf8.count)) + Data(s.utf8) }
    static func model(arch: String, name: String = "Тест", fileType: UInt32, ctx: UInt32) -> Data {
        let kvs: [Data] = [str("general.architecture") + u32(8) + str(arch), str("general.name") + u32(8) + str(name),
                           str("general.file_type") + u32(4) + u32(fileType), str("\(arch).context_length") + u32(4) + u32(ctx)]
        return Data("GGUF".utf8) + u32(3) + u64(0) + u64(UInt64(kvs.count)) + kvs.reduce(Data()) { $0 + $1 }
    }
}

/// Центр AI Studio на настоящем SSH: запись показателей чата, тест производительности, защита от параллельных тестов.
@MainActor
func runAIHubIntegration(fixtureDir dir: String) async {
    print("\n— AI Studio: показатели экземпляров и чат через центр (SSH) —")
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let build = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-ai-build")
    try? FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
    guard AIFixture.compileFake(source: repo.appendingPathComponent("scripts/fake-llama-server.c").path, into: build) else { print("(cc недоступен: проверка пропущена)"); return }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("nexus-aihub-\(UUID().uuidString.prefix(8))")
    try? fm.createDirectory(at: root.appendingPathComponent("models"), withIntermediateDirectories: true)
    // Данные приложения этого прогона — во временной папке, не в настоящем каталоге пользователя.
    let savedEnv = ProcessInfo.processInfo.environment["NEXUS_DATA_DIR"]
    setenv("NEXUS_DATA_DIR", root.appendingPathComponent("data").path, 1)
    defer { if let savedEnv { setenv("NEXUS_DATA_DIR", savedEnv, 1) } else { unsetenv("NEXUS_DATA_DIR") } }
    try? fm.copyItem(at: build.appendingPathComponent("fake-llama-server"), to: root.appendingPathComponent("llama-server"))
    try? GGUFBuilderPublic.model(arch: "gpt-oss", fileType: 38, ctx: 4096).write(to: root.appendingPathComponent("models/m.gguf"))
    let me = NSUserName()
    let work = tempURL("w").deletingLastPathComponent()
    let paths = SSHPaths(appKnownHosts: work.appendingPathComponent("known_hosts"), systemKnownHosts: nil, runDirectory: fm.temporaryDirectory.appendingPathComponent("nxh", isDirectory: true))
    let verifier = HostKeyVerifier(paths: paths)
    guard let keys = try? await verifier.scan(host: "127.0.0.1", port: 2222), !keys.isEmpty else { print("  ✗ sshd на 2222 недоступен"); failures += 1; total += 1; return }
    try? verifier.trust(keys, host: "127.0.0.1", port: 2222)
    let servers = ServerStore(store: JSONFileStore(url: tempURL("servers.json")))
    let profile = ServerProfile(name: "локальный", host: "127.0.0.1", port: 2222, username: me, authMethod: .key, keyPath: "\(dir)/key_plain")
    servers.add(profile)
    let manager = ConnectionManager(servers: servers, secrets: InMemorySecretStore(), paths: paths, askpassPath: nil, keychainService: "app.nexus.NEXUS.checks")
    let admin = AdminWorkspace(connections: manager)
    let conn = manager.connection(for: profile.id)!
    conn.connect()
    await checkA(await waitUntil(20) { conn.state == .connected }, "\(conn.state)")
    guard conn.state == .connected else { return }
    let bundle = admin.bundle(for: conn)
    let hub = AIStudioHub(connections: manager, servers: servers, admin: admin, secrets: InMemorySecretStore(),
                          settings: AIStudioSettingsStore(url: root.appendingPathComponent("s.json")), databaseURL: root.appendingPathComponent("chat.sqlite"), perfURL: root.appendingPathComponent("perf.json"))
    let bin = root.appendingPathComponent("llama-server").path
    var iid = ""
    defer {
        if !iid.isEmpty { try? fm.removeItem(atPath: NSHomeDirectory() + "/.local/share/nexus-ai/\(iid)") }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill"); p.arguments = ["-f", bin]; try? p.run(); p.waitUntilExit()
        try? fm.removeItem(at: root)
    }

    await test("Центр: тест производительности и запись ответов чата в показатели экземпляра; параллельный тест отклоняется") {
        let st = bundle.studio
        check(st.saveRuntime(AIRuntimeInstall(id: "rt", serverID: profile.id, kind: .llamaCpp, name: "llama.cpp", binaryPath: bin, cliPath: root.path + "/llama-cli")) == nil)
        check(st.addManualArtifact(path: root.path + "/models/m.gguf") == nil)
        check(st.saveConfig(AILaunchConfig(id: "c", name: "CPU", values: ["-ngl": "0"], startTimeoutSeconds: 40, stopTimeoutSeconds: 10)) == nil)
        let port = AIFixture.freePort()
        guard let art = st.registry.artifacts.first, case .success(let inst) = st.createInstance(name: "Хаб", artifactID: art.id, configID: "c", runtimeID: "rt", host: "127.0.0.1", port: port, apiKeyFile: root.path + "/key") else { check(false, "создание"); return }
        iid = inst.id
        // Не запущен — тест не стартует.
        if case .success = await hub.runPerformanceTest(serverID: profile.id, instanceID: inst.id) { check(false, "тест без запущенного экземпляра") }
        await bundle.instances.createKey(inst.id)
        let started = await bundle.instances.start(inst.id)
        check(started, bundle.instances.notice ?? "")
        // Два теста одновременно: один выполняется, второй отклонён.
        async let a = hub.runPerformanceTest(serverID: profile.id, instanceID: inst.id, promptTokens: 128, maxTokens: 16)
        async let b = hub.runPerformanceTest(serverID: profile.id, instanceID: inst.id, promptTokens: 128, maxTokens: 16)
        let results = await [a, b]
        let ok = results.compactMap { r -> AIPerfEntry? in if case .success(let e) = r { return e }; return nil }
        let rejected = results.filter { if case .failure(let e) = $0 { return e.errorDescription == L10n.t("ai.studio.perf.busy") }; return false }
        check(ok.count == 1 && rejected.count == 1, "\(results)")
        guard let e = ok.first else { return }
        check(e.source == .test && e.promptTokens == 12 && e.completionTokens == 6 && e.generationPerSecond == 50 && e.promptPerSecond == 50 && e.peakRSSBytes != nil && e.instanceID == inst.id, "\(e)")
        check(hub.perf.entries.count == 1 && hub.perfRunning == nil)
        // Ответ в чате на endpoint экземпляра записывается в показатели автоматически.
        let c = hub.chat.newConversation(serverID: profile.id, endpointID: inst.endpointID, model: "m")
        hub.chat.send("привет")
        await checkA(await waitUntil(20) { !hub.chat.isGenerating(c.id) })
        check(hub.chat.messages.last?.status == .complete && hub.chat.messages.last?.content.hasPrefix("слово0") == true, "\(String(describing: hub.chat.messages.last))")
        let chatEntries = hub.perf.entries.filter { $0.source == .chat }
        check(chatEntries.count == 1 && chatEntries[0].generationPerSecond == 50 && chatEntries[0].instanceName == "Хаб" && chatEntries[0].firstTokenSeconds != nil, "\(hub.perf.entries)")
        check(hub.chat.messages.last?.stats?.firstTokenSeconds != nil && hub.chat.messages.last?.stats?.timeline != nil, "показатели запроса сохранены в сообщении")
        // Endpoint экземпляра виден центру, ключ экземпляра остаётся на сервере.
        check(hub.endpoints().contains { $0.endpoint.id == inst.endpointID && $0.endpoint.access == .viaSSH && $0.endpoint.remoteKeyFile == root.path + "/key" })
        check(!hub.hasKey(inst.endpointID), "ключ экземпляра не хранится в Keychain приложения")
        _ = await bundle.instances.stop(inst.id)
    }

    await test("Монитор сервера по SSH: один пакетный запрос возвращает снимок и накапливает историю") {
        let mon = bundle.monitor
        let s = await mon.refreshOnce(includeStatic: true, gap: 0.5)
        check(s != nil && mon.issue == nil && mon.history.count == 1, "\(String(describing: mon.issue))")
        _ = await mon.refreshOnce(gap: 0.5)
        check(mon.history.count == 2)
        let n = mon.history.count
        // Параллельные замеры не накладываются.
        async let x = mon.refreshOnce(gap: 0.5)
        async let y = mon.refreshOnce(gap: 0.5)
        _ = await [x, y]
        check(mon.history.count <= n + 2 && mon.history.count >= n + 1)
    }
}
