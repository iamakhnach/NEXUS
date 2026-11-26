import Foundation
import NEXUSKit

private func near(_ a: Double?, _ b: Double, _ eps: Double = 0.01) -> Bool {
    guard let a else { return false }
    return abs(a - b) <= eps
}

@MainActor
func runMonitoringChecks() async {
    print("\n— Мониторинг: скрипт сбора и парсеры на Linux-фикстурах —")

    await test("Скрипт: транспорт безопасен для любой оболочки, содержимое восстанавливается") {
        let script = MetricsScript.sampleScript(.init(includeProcesses: true, includeInterfaces: true))
        let cmd = MetricsScript.remoteCommand(for: script)
        check(cmd.hasPrefix("printf %s ") && cmd.hasSuffix(" | base64 -d | sh"))
        let b64 = cmd.dropFirst("printf %s ".count).dropLast(" | base64 -d | sh".count)
        check(b64.allSatisfy { $0.isLetter || $0.isNumber || "+/=".contains($0) }, "только base64-символы")
        check(Data(base64Encoded: String(b64)).map { String(decoding: $0, as: UTF8.self) } == script)
        check(!cmd.contains("\n"), "команда однострочная (csh)")
        check(cmd.count < 20_000, "команда не должна быть огромной: \(cmd.count)")
    }

    await test("Скрипт под dash и /bin/sh: два замера → корректные значения") {
        for shell in ["/bin/dash", "/bin/sh"] {
            let f0 = try LinuxFixture(step: 0), f1 = try LinuxFixture(step: 1)
            defer { f0.cleanup(); f1.cleanup() }
            let opts = MetricsScript.Options(includeProcesses: true, includeInterfaces: true)
            let out0 = try await f0.run(script: MetricsScript.sampleScript(opts), shell: shell)
            let out1 = try await f1.run(script: MetricsScript.sampleScript(opts), shell: shell)
            let t0 = Date(), t1 = t0.addingTimeInterval(2)
            let raw0 = MetricsParser.parseSample(out0, at: t0)
            let raw1 = MetricsParser.parseSample(out1, at: t1)
            check(raw0.complete && raw1.complete, "\(shell): вывод дошёл до конца")

            // Первый замер: счётчики есть, скоростей ещё нет.
            let first = MetricsComputer.snapshot(previous: nil, current: raw0)
            check(first.cpu?.usage == nil, "\(shell): без двух замеров нет процента CPU")
            check(first.network?.rxRate == nil && first.disk?.readRate == nil)
            check(first.memory != nil && first.cpu?.load1 != nil)

            let s = MetricsComputer.snapshot(previous: raw0, current: raw1)

            // CPU: по 400 «тиков»: user 100, system 40+10, iowait 10, idle 240
            check(near(s.cpu?.usage, 37.5), "\(shell): CPU \(String(describing: s.cpu?.usage))")
            check(near(s.cpu?.user, 25) && near(s.cpu?.system, 12.5) && near(s.cpu?.iowait, 2.5) && near(s.cpu?.idle, 60))
            check(s.cpu?.perCore.count == 2 && near(s.cpu?.perCore[0], 50) && near(s.cpu?.perCore[1], 25))
            check(near(s.cpu?.load1, 0.52) && near(s.cpu?.load15, 0.40))
            check(near(s.cpu?.frequencyMHz, 3500) && near(s.cpu?.maxFrequencyMHz, 4200))

            // Память
            check(s.memory?.total == 16_384_000 * 1024 && s.memory?.used == 8_192_000 * 1024)
            check(near(s.memory?.usedFraction, 0.5))
            check(s.memory?.cached == (4_096_000 + 256_000) * 1024 && s.memory?.swapUsed == 97_152 * 1024)

            // Сеть: eth0 +2 МБ rx и +1 МБ tx за 2 с; docker0 и lo в суммарную скорость не входят
            check(near(s.network?.rxRate, 1_000_000, 1) && near(s.network?.txRate, 500_000, 1), "\(shell): сеть")
            check(s.network?.rxTotal == 3_000_000 && s.network?.txTotal == 1_500_000)
            check(s.network?.interfaces.map(\.name) == ["docker0", "eth0"], "lo не показывается")
            check(near(s.network?.interfaces.first { $0.name == "docker0" }?.rxRate, 100_000, 1))
            check(s.network?.interfaces.first { $0.name == "eth0" }?.rxErrors == 1)
            check(s.network?.establishedConnections == 2 && s.network?.listeningSockets == 2)

            // Диски: только целые устройства sda и nvme0n1 (разделы и loop игнорируются)
            check(near(s.disk?.readRate, 3_072_000, 1) && near(s.disk?.writeRate, 3_072_000, 1), "\(shell): диск \(String(describing: s.disk?.readRate))")
            check(near(s.disk?.iops, 250, 0.01))
            let fs = s.disk?.filesystems ?? []
            check(fs.map(\.mountPoint) == ["/", "/mnt/data disk"], "\(shell): ФС \(fs.map(\.mountPoint))")
            check(fs.first?.type == "ext4" && fs.last?.type == "xfs")
            check(fs.first?.totalBytes == 102_400_000 * 1024 && near(fs.first?.usedFraction, 0.5))

            // Температуры
            check(near(s.cpuTemperature, 57), "\(shell): CPU temp \(String(describing: s.cpuTemperature))")
            check(s.temperatures?.contains { $0.label == "nvme Composite" && near($0.celsius, 41.85) && $0.group == .other } == true)
            check(s.temperatures?.contains { $0.label == "acpitz" && $0.group == .other } == true)

            // GPU: значения [N/A] не превращаются в нули
            check(s.gpus?.count == 2)
            let g0 = s.gpus?.first, g1 = s.gpus?.last
            check(g0?.name == "NVIDIA GeForce RTX 3090" && near(g0?.utilization, 40) && near(g0?.temperature, 61))
            check(g0?.vramUsed == 2048 * 1_048_576 && g0?.vramTotal == 24576 * 1_048_576)
            check(near(g0?.powerWatts, 120.5) && near(g0?.clockMHz, 1695))
            check(g1?.temperature == nil && g1?.powerWatts == nil, "N/A = недоступно, а не 0")
            check(near(g1?.utilization, 0), "реальный 0 остаётся 0")

            // Процессы и интерфейсы
            check(s.topCPU?.first?.command == "nginx" && near(s.topCPU?.first?.cpu, 12.5) && s.topCPU?.first?.rssBytes == 204800 * 1024)
            check(s.topCPU?[1].command == "php-fpm: pool www" && s.topCPU?[1].user == "www-data")
            check(s.topMemory?.first?.command == "postgres" && near(s.topMemory?.first?.memory, 25))
            check(s.interfaces?.first { $0.name == "eth0" }?.speedMbps == 1000)
            check(s.interfaces?.first { $0.name == "eth0" }?.mac == "52:54:00:12:34:56")
            check(near(s.uptime, 1002))
        }
    }

    await test("Скрипт: статические сведения (ОС, процессор, адреса, инструменты)") {
        let f = try LinuxFixture(step: 0)
        defer { f.cleanup() }
        let out = try await f.run(script: MetricsScript.staticScript(), shell: "/bin/dash")
        let info = MetricsParser.parseStatic(out)
        check(info.isLinux && info.kernel == "6.1.0-18-amd64" && info.architecture == "x86_64")
        check(info.hostname == "logos" && info.distribution == "Debian GNU/Linux 12 (bookworm)")
        check(info.cpuModel == "Intel(R) Core(TM) i7-8700 CPU @ 3.20GHz")
        check(info.logicalCPUs == 8 && info.physicalCores == 4)
        check(info.addresses == ["192.168.1.5", "2001:db8::5"], "link-local и loopback не показываются: \(info.addresses)")
        check(info.isRoot == false)
        check(info.interfaces.first { $0.name == "eth0" }.map { $0.addresses.contains("192.168.1.5") && $0.speedMbps == 1000 } == true)
    }

    await test("Парсер: нет GPU → пустой список (не «ошибка» и не нули)") {
        let f = try LinuxFixture(step: 0, hasGPU: false)
        defer { f.cleanup() }
        // nvidia-smi завершается с ошибкой, видеокарт нет.
        let out = try await f.run(script: MetricsScript.sampleScript(), shell: "/bin/dash")
        let raw = MetricsParser.parseSample(out)
        check(raw.gpus == nil && raw.gpuNote != nil, "nvidia-smi сломан → нет данных + пояснение")

        // Совсем без nvidia-smi и AMD: опрос завершён, видеокарт нет.
        let clean = "@@begin\n@@amdgpu\n@@end\n"
        let raw2 = MetricsParser.parseSample(clean)
        check(raw2.gpus?.isEmpty == true && raw2.gpuNote == nil)
    }

    await test("Парсер: AMD GPU и старое ядро без MemAvailable") {
        let out = """
        @@begin
        @@meminfo
        MemTotal:        1000 kB
        MemFree:          100 kB
        Buffers:           50 kB
        Cached:           150 kB
        @@amdgpu
        card0|63|2147483648|8589934592|71000|45000000
        @@end
        """
        let r = MetricsParser.parseSample(out)
        check(r.memory?.available == 300 * 1024, "оценка доступной памяти")
        let g = r.gpus?.first
        check(g?.vendor == "AMD" && near(g?.utilization, 63) && near(g?.temperature, 71) && near(g?.powerWatts, 45))
        check(g?.vramUsed == 2_147_483_648 && g?.vramTotal == 8_589_934_592)
    }

    await test("Парсер: мусор и враждебный вывод не ломают разбор") {
        // Случайные байты/строки
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let len = Int.random(in: 0..<400, using: &rng)
            let bytes = (0..<len).map { _ in UInt8.random(in: 0...255, using: &rng) }
            let text = String(decoding: bytes, as: UTF8.self)
            _ = MetricsParser.parseSample(text)
            _ = MetricsParser.parseStatic(text)
        }
        // Правдоподобные секции с мусорными значениями
        let nasty = """
        @@begin
        @@stat
        cpu  abc def
        cpu0
        cpu99999999999999999999999 1 2 3 4
        @@meminfo
        MemTotal: -5 kB
        MemFree: 99999999999999999999 kB
        @@netdev
        a
        b
        eth0: 1 2 3
        @@diskstats
        8 0 sda x y z
        @@df
        Filesystem
        /dev/sda1 abc def ghi 50% /
        @@thermal
        x|notanumber
        y|999999999
        @@ps_cpu
        1 root nan inf 5 6 S cmd
        @@end
        """
        let r = MetricsParser.parseSample(nasty)
        check(r.memory == nil || r.memory!.total > 0)
        check((r.temperatures ?? []).isEmpty, "нереальные температуры отбрасываются")
        let snap = MetricsComputer.snapshot(previous: r, current: r)
        check(snap.cpu?.usage == nil)

        // Управляющие символы и escape-последовательности в именах очищаются.
        let evil = "@@begin\n@@ps_cpu\n 7 ro\u{1B}[31mot 1.0 1.0 10 5 S \u{202E}rm -rf\u{07}x\n@@end\n"
        let p = MetricsParser.parseSample(evil).topCPU?.first
        check(p?.user == "ro[31mot" && p?.command == "rm -rfx", "\(String(describing: p))")
        check(Sanitize.text(String(repeating: "я", count: 1000)).count == 200)
    }

    await test("Расчёт: сброс счётчиков, одинаковые замеры и слишком короткий интервал") {
        let f0 = try LinuxFixture(step: 0), f1 = try LinuxFixture(step: 1)
        defer { f0.cleanup(); f1.cleanup() }
        let o0 = try await f0.run(script: MetricsScript.sampleScript(), shell: "/bin/dash")
        let o1 = try await f1.run(script: MetricsScript.sampleScript(), shell: "/bin/dash")
        let t = Date()
        let a = MetricsParser.parseSample(o0, at: t), b = MetricsParser.parseSample(o1, at: t.addingTimeInterval(2))

        // Перезагрузка сервера: счётчики меньше предыдущих — это «нет данных», а не отрицательная скорость.
        let reset = MetricsComputer.snapshot(previous: b, current: a)
        check(reset.network?.rxRate == nil && reset.disk?.readRate == nil && reset.cpu?.usage == nil, "сброс счётчиков")

        // Одинаковые счётчики: интервал нулевой → нет скоростей.
        let same = MetricsComputer.snapshot(previous: a, current: a)
        check(same.network?.rxRate == nil && same.cpu?.usage == nil)

        // Интервал короче 0,2 с не используется.
        var tiny = b; tiny.uptime = (a.uptime ?? 0) + 0.05
        check(MetricsComputer.snapshot(previous: a, current: tiny).network?.rxRate == nil)
    }

    await test("Отчёт о ненайденных данных: пустой вывод даёт nil, а не нули") {
        let empty = MetricsParser.parseSample("")
        let s = MetricsComputer.snapshot(previous: nil, current: empty)
        check(s.cpu == nil && s.memory == nil && s.network == nil && s.disk == nil)
        check(s.temperatures == nil && s.gpus == nil && s.topCPU == nil)
    }

    await test("Не-Linux сервер распознаётся (реальный macOS: скрипт без /proc)") {
        // Выполняем настоящий скрипт на этой машине без фикстур.
        let r = try await ProcessRunner.run(executable: "/bin/sh",
                                            arguments: ["-c", MetricsScript.staticScript()], timeout: 20)
        let info = MetricsParser.parseStatic(String(decoding: r.stdout, as: UTF8.self))
        check(info.os == "Darwin" && !info.isLinux, "os=\(info.os)")
    }

    await test("Локализованы названия карточек") {
        for c in DashboardCard.allCases { check(!c.title.hasPrefix("dashboard.card."), c.rawValue) }
    }
}
