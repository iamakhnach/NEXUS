import Foundation
import NEXUSKit

/// Полный жизненный цикл агента на настоящем SSH-сервере (симулированный Linux, scripts/fake-linux-sshd.sh).
/// Сервер подменяет /proc и /sys через SetEnv, а агент — настоящий Go-бинарник (сборка под macOS,
/// выдаётся за linux-amd64, потому что сам сервер на самом деле macOS).
@MainActor
func runAgentIntegration(linuxDir dir: String) async {
    print("\n— Агент на настоящем SSH-сервере (127.0.0.1:2223) —")
    let bin = devAgentBinary()
    guard FileManager.default.isExecutableFile(atPath: bin.path) else {
        print("  (пропущено: нет \(bin.path); выполните scripts/build-agent.sh --dev)")
        return
    }
    let verOut = try? await ProcessRunner.run(executable: bin.path, arguments: ["version"], timeout: 10)
    let ver = (verOut.flatMap { try? JSONDecoder().decode(AgentVersionInfo.self, from: $0.stdout) })?.version ?? "?"
    let me = NSUserName()
    let agentDir = "\(dir)/agenthome"
    try? FileManager.default.removeItem(atPath: agentDir)
    let work = tempURL("w").deletingLastPathComponent()
    let paths = SSHPaths(appKnownHosts: work.appendingPathComponent("known_hosts"), systemKnownHosts: nil,
                         runDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("nxa", isDirectory: true))
    let verifier = HostKeyVerifier(paths: paths)
    let keys = (try? await verifier.scan(host: "127.0.0.1", port: 2223)) ?? []
    guard !keys.isEmpty else { print("  ✗ демо-сервер на 2223 недоступен"); failures += 1; total += 1; return }
    try? verifier.trust(keys, host: "127.0.0.1", port: 2223)

    func installer(provider: AgentBinaryProvider?) -> AgentInstaller {
        AgentInstaller(directory: agentDir, supportedOS: ["Linux"], provider: provider)
    }
    let provider = try! DirectoryAgentBinaries(version: ver, files: ["linux-amd64": bin])
    let store = ServerStore(store: JSONFileStore(url: tempURL("servers.json")))
    let profile = ServerProfile(name: "демо Linux", host: "127.0.0.1", port: 2223, username: me,
                                authMethod: .key, keyPath: "\(dir)/key")
    store.add(profile)
    let manager = ConnectionManager(servers: store, secrets: InMemorySecretStore(), paths: paths, askpassPath: nil,
                                    keychainService: "app.nexus.NEXUS.checks", agentInstaller: installer(provider: provider))
    let conn = manager.connection(for: profile.id)!
    let agent = manager.agent(for: profile.id)!
    let monitor = manager.monitoring(for: profile.id)!
    defer {
        monitor.stop()
        conn.disconnect()
        Task { _ = try? await ProcessRunner.run(executable: "/usr/bin/pkill", arguments: ["-f", agentDir], timeout: 5) }
    }

    await test("Агент: подключение и проверка — не установлен") {
        conn.connect()
        await checkA(await waitUntil(20) { conn.state == .connected }, "\(conn.state)")
        await agent.refresh()
        check(agent.state == .notInstalled, "\(agent.state)")
        check(!FileManager.default.fileExists(atPath: agentDir), "до установки на сервере ничего нет")
    }

    await test("Агент: Dashboard без агента работает через SSH-опрос") {
        monitor.start(interval: 1)
        await checkA(await waitUntil(25) { monitor.snapshot?.cpu?.usage != nil }, "фаза \(monitor.phase) ошибка \(monitor.lastError ?? "")")
        check(monitor.dataSource == .ssh)
    }

    var firstPID = 0
    await test("Агент: установка (загрузка по SSH, SHA-256, запуск службы) и переход Dashboard на агента") {
        var steps: [AgentInstallStep] = []
        let obs = Task { @MainActor in
            while !Task.isCancelled {
                if let s = agent.step, steps.last != s { steps.append(s) }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        await agent.install()
        obs.cancel()
        check(agent.lastError == nil, agent.lastError ?? "")
        check(agent.state == .running(ver), "\(agent.state)")
        check(steps.contains(.upload) && steps.contains(.verify) && steps.contains(.start), "шаги: \(steps)")
        check(agent.status?.daemon.mode == "process" && agent.status?.daemon.running == true, "нет systemd → фоновый процесс")
        check(agent.note?.contains("без systemd") == true, "пользователя предупреждают о режиме: \(agent.note ?? "")")
        check(FileManager.default.fileExists(atPath: "\(agentDir)/nexus-agent"))
        let mode = (try? FileManager.default.attributesOfItem(atPath: "\(agentDir)/nexus-agent")[.posixPermissions] as? Int) ?? 0
        check(mode == 0o700, "бинарник доступен только владельцу: \(String(mode, radix: 8))")
        check(!FileManager.default.fileExists(atPath: "\(agentDir)/nexus-agent.new"), "временный файл убран")
        firstPID = agent.status?.daemon.pid ?? 0
        check(firstPID > 1)
        // Dashboard сам переходит на поток агента.
        await checkA(await waitUntil(20) { if case .agent = monitor.dataSource { return true } else { return false } }, "источник: \(monitor.dataSource)")
    }

    await test("Агент: живой поток — типизированные снимки с точными скоростями и процессами") {
        await checkA(await waitUntil(15) { monitor.snapshot?.cpu?.usage != nil && monitor.snapshot?.topCPU != nil }, "snapshot: \(String(describing: monitor.snapshot?.cpu?.usage))")
        let s = monitor.snapshot
        check(s?.cpu?.usage.map { (0...100).contains($0) } == true && s?.cpu?.perCore.count == 8)
        check(s?.network?.rxRate != nil && s?.network?.interfaces.first?.name == "eth0")
        check(s?.disk?.readRate != nil && s?.temperatures?.isEmpty == false && s?.cpuTemperature != nil)
        check(s?.gpus?.first?.name == "NVIDIA GeForce RTX 4080")
        check(s?.topCPU?.first?.user == "demo" && s?.topCPU?.map(\.command).contains("nginx") == true, "процессы с именами пользователей")
        check(monitor.info?.hostname == "demo-linux" && monitor.info?.isLinux == true)
        check(monitor.history.count >= 1)
        // Свежий снимок для отчёта готов сразу (без ожидания второго замера).
        let t0 = Date()
        let (_, snap) = try await monitor.collectForReport()
        check(Date().timeIntervalSince(t0) < 1.0 && snap.cpu?.usage != nil, "отчёт от агента мгновенный")
    }

    await test("Агент: история накапливается на сервере; запросы, пакеты, экспорт") {
        try await Task.sleep(nanoseconds: 12_000_000_000)
        await agent.reloadStatus()
        let st = agent.status!
        check(st.db.rawRows > 100 && st.db.metrics > 20 && st.db.sizeBytes > 0, "база: \(st.db)")
        guard let client = await agent.liveClient() else { check(false, "нет клиента"); return }
        let now = Date()
        let h = try await client.history(metric: "cpu.usage", from: now.addingTimeInterval(-120), to: now, maxPoints: 50)
        check(h.tier == "raw" && h.points.count >= 2 && h.points.allSatisfy { (0...100).contains($0.v) && $0.min <= $0.v && $0.v <= $0.max }, "\(h.points.count) точек")
        let ms = try await client.metrics()
        check(ms.contains { $0.name == "cpu.usage" } && ms.contains { $0.name == "net.if.rx" && $0.label == "eth0" })
        // Пакетная передача с возобновлением после «обрыва».
        var cursor = AgentCursor(), got = 0, calls = 0
        while calls < 200 {
            let b = try await client.batch(tier: "raw", after: cursor, limit: 60)
            got += b.rows.count; cursor = b.next; calls += 1
            if b.done { break }
        }
        check(got >= Int(st.db.rawRows) && calls > 2, "получено \(got) строк за \(calls) вызовов")
        let csv = try await client.export(format: "csv", metric: "cpu.usage", from: now.addingTimeInterval(-120), to: now.addingTimeInterval(5))
        check(csv.hasPrefix("time_utc,metric,label,avg,min,max,samples\n") && csv.split(separator: "\n").count >= 4, "csv: \(csv.prefix(60))")
        let json = try await client.export(format: "json", metric: "cpu.usage", from: now.addingTimeInterval(-120), to: now.addingTimeInterval(5))
        check((try? JSONSerialization.jsonObject(with: Data(json.utf8))) != nil, "экспорт JSON валиден")
    }

    await test("Метрики: сервис загружает ряды с реального агента (каталог, слой, отмена устаревших запросов)") {
        let ms = manager.metrics(for: profile.id)!
        await ms.reloadCatalog()
        let names = Set(ms.available.map(\.name))
        check(["cpu.usage", "mem.usedPct", "net.rx", "disk.read", "gpu.util", "temp.cpu", "cpu.idle", "mem.buffers", "net.err"].allSatisfy(names.contains),
              "каталог агента: \(names.sorted().joined(separator: ", "))")
        // Графики для групп строятся из реального каталога, ядра — по меткам агента.
        let cpuCharts = MetricsCatalog.charts(for: .cpu, available: ms.available)
        check(cpuCharts.map(\.id).contains("metrics.chart.cores") && cpuCharts.first { $0.id == "metrics.chart.cores" }?.series.count == 8)
        check(!MetricsCatalog.charts(for: .gpu, available: ms.available).isEmpty && !MetricsCatalog.charts(for: .network, available: ms.available).isEmpty)

        ms.setPreset(300)
        let keys: Set<SeriesKey> = [SeriesKey("cpu.usage"), SeriesKey("mem.usedPct"), SeriesKey("net.rx"), SeriesKey("cpu.core", "3")]
        await ms.loadAndWait(keys)
        check(ms.phase == .ready && ms.data.count == 4 && ms.errors.isEmpty, "\(ms.phase) \(ms.errors)")
        let cpu = ms.data[SeriesKey("cpu.usage")]
        check(cpu?.tier == "raw" && (cpu?.points.count ?? 0) >= 3 && cpu!.points.allSatisfy { (0...100).contains($0.v) })
        check(ms.data[SeriesKey("cpu.core", "3")]?.points.isEmpty == false, "ряд ядра из подробного слоя")
        check(MetricsAnalysis.stats(cpu!.points) != nil && abs(ms.window.duration - 300) < 1)

        // Два запроса подряд: результат только последнего (устаревший отбрасывается).
        ms.load([SeriesKey("cpu.usage")])
        await ms.loadAndWait([SeriesKey("mem.usedPct")])
        check(Set(ms.data.keys) == [SeriesKey("mem.usedPct")], "после двух вызовов остался результат последнего: \(ms.data.keys.map(\.name))")

        // Приближение выделением и сдвиг тоже работают с реальными данными.
        ms.zoom(to: TimeSpan(from: Date().addingTimeInterval(-60), to: Date()))
        await ms.loadAndWait([SeriesKey("cpu.usage")])
        check(ms.phase == .ready && (ms.data[SeriesKey("cpu.usage")]?.points.count ?? 0) >= 2)
        // Неизвестный ряд — пустой результат, а не ошибка и не нули.
        await ms.loadAndWait([SeriesKey("нет.такого")])
        check(ms.data[SeriesKey("нет.такого")]?.points.isEmpty == true && ms.phase == .ready)
        // Очень широкий период (30 дней) тоже отвечает без ошибок.
        ms.setPreset(30 * 86400)
        await ms.loadAndWait([SeriesKey("cpu.usage")])
        check(ms.phase == .ready && ms.errors.isEmpty)
        ms.stop()
    }

    await test("Агент: настройки сбора применяются; недопустимые отклоняются") {
        var cfg = agent.status!.config
        cfg.intervalSec = 1; cfg.retentionDays = 7
        await agent.apply(config: cfg)
        check(agent.lastError == nil && agent.status?.config.intervalSec == 1 && agent.status?.config.retentionDays == 7, agent.lastError ?? "")
        var bad = cfg; bad.intervalSec = 0
        await agent.apply(config: bad)
        check(agent.lastError != nil && agent.status?.config.intervalSec == 1, "неверные параметры не применены")
        let before = agent.status?.db.rawRows ?? 0
        try await Task.sleep(nanoseconds: 7_000_000_000)
        await agent.reloadStatus()
        check((agent.status?.db.rawRows ?? 0) > before + 100, "после смены интервала на 1 с запись идёт чаще")
    }

    await test("Агент: история продолжается, пока приложение отключено (сервер собирает сам)") {
        monitor.stop()
        let sampleBefore = agent.status?.daemon.lastSampleMs ?? 0
        conn.disconnect()
        check(agent.state == .unknown, "при отключении состояние агента сбрасывается: \(agent.state)")
        try await Task.sleep(nanoseconds: 6_000_000_000)
        conn.connect()
        await checkA(await waitUntil(20) { conn.state == .connected })
        await agent.refresh()
        check(agent.state == .running(ver), "\(agent.state)")
        check((agent.status?.daemon.lastSampleMs ?? 0) > sampleBefore + 4000, "демон продолжал писать без приложения")
        check(agent.status?.daemon.pid == firstPID, "тот же процесс демона")
        guard let client = await agent.liveClient() else { check(false); return }
        let gap = try await client.history(metric: "cpu.usage", from: Date(timeIntervalSince1970: Double(sampleBefore) / 1000), to: Date(), maxPoints: 200)
        check(gap.points.count >= 4, "в истории есть точки за время отключения: \(gap.points.count)")
    }

    await test("Агент: обновление не теряет историю и перезапускает демон") {
        let rows = agent.status?.db.rawRows ?? 0
        await agent.install()
        check(agent.lastError == nil && agent.state == .running(ver), "\(agent.state) \(agent.lastError ?? "")")
        check(agent.status?.daemon.pid != firstPID && (agent.status?.daemon.pid ?? 0) > 1, "демон перезапущен новой версией")
        check((agent.status?.db.rawRows ?? 0) >= rows, "история сохранена")
    }

    await test("Агент: подмена файла при загрузке отклоняется, старый агент не затронут") {
        let ex = installer(provider: LyingProvider(real: provider))
        let tampered = AgentManager(executor: conn, installer: ex)
        await tampered.install()
        check(tampered.lastError == AgentError.checksumMismatch.errorDescription, "ошибка: \(tampered.lastError ?? "нет")")
        check(!FileManager.default.fileExists(atPath: "\(agentDir)/nexus-agent.new"), "подозрительный файл удалён")
        await agent.refresh()
        check(agent.state == .running(ver), "прежний агент продолжает работать: \(agent.state)")
    }

    await test("Агент: остановка → Dashboard возвращается к SSH-опросу; запуск → снова агент") {
        monitor.start(interval: 1)
        await checkA(await waitUntil(15) { if case .agent = monitor.dataSource { return true } else { return false } })
        await agent.stopService()
        check(agent.state == .stopped(ver), "\(agent.state)")
        await checkA(await waitUntil(20) { monitor.dataSource == .ssh }, "источник: \(monitor.dataSource)")
        let last = agent.status?.daemon.lastSampleMs
        try await Task.sleep(nanoseconds: 3_000_000_000)
        await agent.reloadStatus()
        await agent.refresh()
        check(agent.status?.daemon.running == false && agent.status?.daemon.lastSampleMs == last, "сбор остановлен")
        await agent.startService()
        check(agent.state == .running(ver), "\(agent.state)")
        await checkA(await waitUntil(20) { if case .agent = monitor.dataSource { return true } else { return false } })
        monitor.stop()
    }

    await test("Метрики: без агента — понятное состояние «нет агента», а не пустые графики") {
        let ms = MetricsService(agent: agent)
        await agent.uninstall(purge: true)
        await ms.reloadCatalog()
        check(ms.phase == .noAgent && ms.available.isEmpty, "\(ms.phase)")
        ms.load([SeriesKey("cpu.usage")])
        try await Task.sleep(nanoseconds: 300_000_000)
        check(ms.phase == .noAgent && ms.data.isEmpty)
    }

    await test("Агент: удаление с историей — на сервере ничего не остаётся") {
        await agent.uninstall(purge: true)
        check(agent.lastError == nil && agent.state == .notInstalled, "\(agent.state) \(agent.lastError ?? "")")
        check(!FileManager.default.fileExists(atPath: agentDir), "каталог агента удалён")
        let r = try await ProcessRunner.run(executable: "/usr/bin/pgrep", arguments: ["-f", "\(agentDir)/nexus-agent"], timeout: 5)
        check(r.exitCode != 0, "процесса агента нет")
    }

    // Даём главному соединению закрыться до выхода из проверок (иначе ssh-процесс может остаться).
    monitor.stop()
    conn.disconnect()
    try? await Task.sleep(nanoseconds: 1_500_000_000)
}

/// Поставщик, который выдаёт «поддельный» файл с чужой контрольной суммой в манифесте.
struct LyingProvider: AgentBinaryProvider {
    let real: AgentBinaryProvider
    var release: AgentRelease {
        var r = real.release
        r.binaries = r.binaries.mapValues { _ in String(repeating: "0", count: 64) }
        return r
    }
    func binary(for platform: String) throws -> Data { try real.binary(for: platform) }
}
