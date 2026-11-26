import Foundation
import NEXUSKit

/// Исполнитель команд для проверок: запускает ту же самую команду, что ушла бы по SSH
/// (`printf … | base64 -d | sh`), но локально, на фикстуре Linux.
@MainActor
final class FixtureExecutor: RemoteExecutor {
    var isReadyForCommands = true
    var failNext = 0
    var sampleCalls = 0
    var staticCalls = 0
    var darwin = false
    private let fixtures: [LinuxFixture]

    init(steps: Int = 2) throws {
        fixtures = try (0..<steps).map { try LinuxFixture(step: $0) }
    }

    func cleanup() { fixtures.forEach { $0.cleanup() } }

    func exec(_ command: String, timeout: TimeInterval) async throws -> ExecResult {
        if failNext > 0 { failNext -= 1; throw SSHError.connectionLost("тест") }
        let isStatic = Data(base64Encoded: String(command.dropFirst("printf %s ".count).prefix(while: { $0 != " " })))
            .map { String(decoding: $0, as: UTF8.self).contains("@@cpuinfo") } ?? false
        var env = ProcessInfo.processInfo.environment
        if !darwin {
            let f = fixtures[min(isStatic ? 0 : sampleCalls, fixtures.count - 1)]
            env["PATH"] = "\(f.bin):/usr/bin:/bin:/usr/sbin:/sbin"
            env["NEXUS_PROC"] = f.proc; env["NEXUS_SYS"] = f.sys; env["NEXUS_ETC"] = f.etc
        }
        if isStatic { staticCalls += 1 } else { sampleCalls += 1 }
        let r = try await ProcessRunner.run(executable: "/bin/sh", arguments: ["-c", command], environment: env, timeout: 20)
        return ExecResult(stdout: r.stdout, stderr: r.stderr, exitCode: r.exitCode)
    }
}

@MainActor
func runDashboardChecks() async {
    print("\n— Dashboard: сервис опроса, отчёты, раскладка —")

    await test("Форматирование: русские единицы, запятая, «—» вместо нулей") {
        check(Fmt.bytes(512) == "512 Б" && Fmt.bytes(1536) == "1,5 КБ" && Fmt.bytes(24 * 1_073_741_824) == "24 ГБ")
        check(Fmt.bytes(nil) == "—" && Fmt.percent(nil) == "—" && Fmt.rate(nil) == "—" && Fmt.temperature(nil) == "—")
        check(Fmt.percent(37.5) == "38 %" || Fmt.percent(37.5) == "37 %", Fmt.percent(37.5))
        check(Fmt.percent(5.25) == "5,3 %" || Fmt.percent(5.25) == "5,2 %", Fmt.percent(5.25))
        check(Fmt.rate(3_072_000) == "2,9 МБ/с", Fmt.rate(3_072_000))
        check(Fmt.rate(0) == "0 Б/с")
        check(Fmt.frequency(mhz: 3500) == "3,50 ГГц" && Fmt.frequency(mhz: 800) == "800 МГц")
        check(Fmt.duration(90061) == "1 д 01:01" && Fmt.duration(3725) == "01:02:05")
        check(Fmt.temperature(57.4) == "57 °C" && Fmt.power(120.5) == "121 Вт" || Fmt.power(120.5) == "120 Вт")
        check(Fmt.rate(-5) == "—", "отрицательная скорость недопустима")
    }

    await test("Сервис: опрос Linux-фикстуры, история, значения после двух замеров") {
        let ex = try FixtureExecutor()
        defer { ex.cleanup() }
        let svc = MonitoringService(executor: ex)
        check(svc.phase == .idle)
        svc.start(interval: 1)
        await checkA(await waitUntil(15) { svc.snapshot?.cpu?.usage != nil }, "фаза: \(svc.phase), ошибка: \(svc.lastError ?? "")")
        svc.stop()
        check(svc.info?.isLinux == true && svc.info?.hostname == "logos" && ex.staticCalls == 1, "статика запрашивается один раз")
        check(svc.phase == .running && svc.isStale == false)
        check(near2(svc.snapshot?.cpu?.usage, 37.5) && near2(svc.snapshot?.network?.rxRate, 1_000_000, 1))
        check(svc.history.count >= 2 && svc.history.last?.cpu != nil && svc.history.first?.cpu == nil,
              "в истории первая точка без CPU (нет второго замера), а не ноль")
        check(svc.snapshot?.topCPU?.first?.command == "nginx" && svc.snapshot?.interfaces?.isEmpty == false)
        check(!svc.isPolling)
    }

    await test("Сервис: ошибка → данные помечены устаревшими, после восстановления — свежие") {
        let ex = try FixtureExecutor()
        defer { ex.cleanup() }
        let svc = MonitoringService(executor: ex)
        svc.start(interval: 1)
        await checkA(await waitUntil(15) { svc.snapshot?.cpu?.usage != nil })
        let before = svc.snapshot

        ex.failNext = 2
        await checkA(await waitUntil(8) { svc.isStale }, "устаревание")
        check(svc.snapshot == before, "последние данные не стираются и не обнуляются")
        check(svc.lastError?.contains("тест") == true && svc.phase == .running)

        await checkA(await waitUntil(10) { !svc.isStale }, "восстановление")
        check(svc.lastError == nil)

        // Соединение отключено: сервер не опрашивается.
        ex.isReadyForCommands = false
        let calls = ex.sampleCalls
        await checkA(await waitUntil(5) { svc.isStale })
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        check(ex.sampleCalls == calls, "при отключённом SSH команды не отправляются")
        svc.stop()
    }

    await test("Сервис: не-Linux сервер → «не поддерживается», опрос прекращается") {
        let ex = try FixtureExecutor()
        ex.darwin = true
        defer { ex.cleanup() }
        let svc = MonitoringService(executor: ex)
        svc.start(interval: 1)
        await checkA(await waitUntil(10) { if case .unsupported = svc.phase { return true } else { return false } }, "\(svc.phase)")
        check(svc.phase == .unsupported("Darwin") && svc.snapshot == nil && ex.sampleCalls == 0)
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        check(!svc.isPolling && ex.staticCalls == 1, "после «не поддерживается» сервер больше не опрашивается")
    }

    await test("Сервис: опрос только пока экран открыт (stop прекращает запросы)") {
        let ex = try FixtureExecutor()
        defer { ex.cleanup() }
        let svc = MonitoringService(executor: ex)
        svc.start(interval: 1)
        await checkA(await waitUntil(10) { ex.sampleCalls >= 1 })
        svc.stop()
        try? await Task.sleep(nanoseconds: 300_000_000)
        let n = ex.sampleCalls
        try? await Task.sleep(nanoseconds: 1_800_000_000)
        check(ex.sampleCalls == n, "после stop запросов нет")
    }

    await test("Отчёт: полный и краткий снимок содержат нужное и не содержат секретов") {
        let ex = try FixtureExecutor()
        defer { ex.cleanup() }
        let svc = MonitoringService(executor: ex)
        let (info, collected) = try await svc.collectForReport()
        var snap = collected
        snap.timestamp = Date(timeIntervalSince1970: 1_700_000_000)   // ISO 8601 хранит целые секунды
        let profile = ServerProfile(
            name: "logos", host: "10.0.0.5", port: 2222, username: "root", authMethod: .key,
            keyPath: "/Users/me/.ssh/SECRET_KEY_FILE", notes: "TOP_SECRET_NOTE", extraOptions: "ProxyJump=secret-bastion")
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let full = ReportBuilder.make(profile: profile, info: info, snapshot: snap, detail: .full, now: now)
        let brief = ReportBuilder.make(profile: profile, info: info, snapshot: snap, detail: .brief, now: now)
        let tf = ReportBuilder.text(full), tb = ReportBuilder.text(brief)
        let jf = String(decoding: try ReportBuilder.json(full), as: UTF8.self)
        let jb = String(decoding: try ReportBuilder.json(brief), as: UTF8.self)

        for (name, text) in [("полный текст", tf), ("краткий текст", tb), ("полный JSON", jf), ("краткий JSON", jb)] {
            check(!text.contains("SECRET_KEY_FILE") && !text.contains("TOP_SECRET_NOTE") && !text.contains("secret-bastion"),
                  "\(name): утечка секретов из профиля")
            check(text.contains("logos") && text.contains("10.0.0.5"), "\(name): сведения о сервере")
        }
        check(tf.contains("ДИАГНОСТИЧЕСКИЙ ОТЧЁТ NEXUS (полный)") && tb.contains("(краткий)"))
        check(tf.contains("Debian GNU/Linux 12 (bookworm)") && tf.contains("6.1.0-18-amd64") && tf.contains("192.168.1.5"))
        check(tf.contains("Загрузка: 38 %") || tf.contains("Загрузка: 37 %"), "CPU")
        check(tf.contains("7,8 ГБ (50 %)"), "RAM (8 192 000 КиБ = 7,8 ГиБ)")
        check(tf.contains("NVIDIA GeForce RTX 3090") && tf.contains("NVIDIA T4"))
        check(tf.contains("/mnt/data disk") && tf.contains("xfs"))
        check(tf.contains("eth0:") && tf.contains("52:54:00:12:34:56") && tf.contains("1000 Мбит/с"))
        check(tf.contains("nginx") && tf.contains("postgres") && tf.contains("Процессы (по памяти)"))
        check(tf.contains("Package id 0") || tf.contains("coretemp Package id 0"), "температуры")
        check(tf.contains("По ядрам") && !tb.contains("По ядрам"), "краткий — без деталей по ядрам")
        check(tb.count < tf.count && !tb.contains("Процессы (по памяти)"))
        check(tf.contains("Недоступные показатели"))
        check(full.unavailable.isEmpty, "на полной фикстуре всё доступно: \(full.unavailable)")

        // JSON читается обратно без потерь.
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let back = try dec.decode(ServerReport.self, from: try ReportBuilder.json(full))
        check(back == full)

        // Недоступные показатели честно перечисляются.
        var bare = snap
        bare.gpus = nil; bare.temperatures = nil; bare.topCPU = nil; bare.network = nil
        let tbare = ReportBuilder.text(ReportBuilder.make(profile: profile, info: info, snapshot: bare, detail: .full, now: now))
        check(tbare.contains("- GPU") && tbare.contains("- Сеть") && tbare.contains("- Список процессов") && tbare.contains("- Температуры"))
        check(tbare.contains("Данные недоступны"))
    }

    await test("Отчёт: враждебные имена процессов очищены") {
        var bad = MetricSnapshot(timestamp: Date())
        bad.topCPU = [ProcessEntry(pid: 1, user: "u", cpu: 1, memory: 1, rssBytes: 1, elapsedSeconds: 1, state: "S",
                                   command: Sanitize.text("a\u{1B}[2Jb\nc"))]
        let info = SystemInfo(os: "Linux", kernel: nil, architecture: nil, hostname: nil, distribution: nil, cpuModel: nil,
                              logicalCPUs: nil, physicalCores: nil, addresses: [], hasSystemd: false, isRoot: nil, tools: [], interfaces: [])
        let t = ReportBuilder.text(ReportBuilder.make(profile: ServerProfile(name: "x", host: "h", username: "u"),
                                                      info: info, snapshot: bad, detail: .full))
        check(!t.contains("\u{1B}"), "escape-последовательности не попадают в отчёт")
    }

    await test("Раскладка: порядок, скрытие, ширина, сброс, сохранение, старые файлы") {
        let url = tempURL("dashboard.json")
        let s = DashboardStore(store: JSONFileStore(url: url))
        check(s.visibleCards == DashboardCard.allCases && s.interval == 2 && s.isWide(.processes))

        s.move(.network, before: .cpu)
        check(s.visibleCards.first == .network && s.visibleCards[1] == .cpu)
        s.move(.network, by: 1)
        check(s.visibleCards.first == .cpu && s.visibleCards[1] == .network)
        s.move(.cpu, by: -5)
        check(s.visibleCards.first == .cpu, "за границы списка не выходит")
        s.setHidden(.gpu, true); s.setWide(.cpu, true); s.setInterval(10)
        s.setInterval(7)
        check(s.interval == 10, "недопустимый интервал игнорируется")

        let again = DashboardStore(store: JSONFileStore(url: url))
        check(!again.visibleCards.contains(.gpu) && again.isWide(.cpu) && again.interval == 10)

        again.resetLayout()
        check(again.visibleCards == DashboardCard.allCases && !again.isWide(.cpu) && again.interval == 10, "сброс не меняет интервал")

        // Файл от другой версии: неизвестная карточка отбрасывается, новые добавляются.
        try #"{"order":["network","ghost","cpu"],"hidden":["ghost"],"intervalSeconds":99}"#
            .write(to: url, atomically: true, encoding: .utf8)
        let old = DashboardStore(store: JSONFileStore(url: url))
        check(Array(old.settings.order.prefix(2)) == [.network, .cpu] && Set(old.settings.order) == Set(DashboardCard.allCases))
        check(old.interval == 2 && old.settings.hidden.isEmpty)
    }
}

private func near2(_ a: Double?, _ b: Double, _ eps: Double = 0.01) -> Bool {
    guard let a else { return false }
    return abs(a - b) <= eps
}
