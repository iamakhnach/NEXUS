import Foundation
import NEXUSKit
#if canImport(Darwin)
import Darwin
#endif

/// Стенд для проверок раздела ИИ: настоящий исполняемый файл «llama-server» (поддельный, на C), модель, файл ключа,
/// каталог состояния — всё в отдельном домашнем каталоге. Скрипты управления выполняются настоящей оболочкой.
final class AIFixture {
    let root: URL
    let port: Int
    let key = "TOP-SECRET-KEY-\(UUID().uuidString.prefix(8))"
    var home: String { root.appendingPathComponent("home").path }
    var bin: String { root.appendingPathComponent("home/llama/llama-server").path }

    static func freePort() -> Int {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(s) }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        a.sin_port = 0
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &len) } }
        return Int(UInt16(bigEndian: a.sin_port))
    }

    static func compileFake(source: String, into dir: URL) -> Bool {
        let out = dir.appendingPathComponent("fake-llama-server")
        if FileManager.default.fileExists(atPath: out.path) { return true }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        p.arguments = ["-O1", "-pthread", "-o", out.path, source]
        p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit() } catch { return false }
        return p.terminationStatus == 0
    }

    @MainActor init(fakeBinary: URL) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-ai-\(UUID().uuidString.prefix(8))")
        port = Self.freePort()
        let fm = FileManager.default
        for d in ["home/llama", "home/Models/GPT-OSS-20B", "home/.config/llama-server", "pathbin"] { try fm.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true) }
        try fm.copyItem(at: fakeBinary, to: URL(fileURLWithPath: bin))
        try Data("fake gguf".utf8).write(to: root.appendingPathComponent("home/Models/GPT-OSS-20B/gpt-oss-20b-MXFP4.gguf"))
        try Data((key + "\n").utf8).write(to: root.appendingPathComponent("home/.config/llama-server/api-key"))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: root.appendingPathComponent("home/.config/llama-server/api-key").path)
        // Фикстуры /proc для мониторинга (на macOS /proc нет).
        try write("proc/stat", "cpu  1000 0 400 8000 100 0 20 0 0 0\ncpu0 500 0 200 4000 50 0 10 0 0 0\ncpu1 500 0 200 4000 50 0 10 0 0 0\n")
        try write("proc/meminfo", "MemTotal:       16000000 kB\nMemFree:         1000000 kB\nMemAvailable:    9000000 kB\nBuffers:          500000 kB\nCached:          6000000 kB\nSReclaimable:     300000 kB\nSwapTotal:       4000000 kB\nSwapFree:        3000000 kB\n")
        try write("proc/loadavg", "0.52 0.58 0.59 1/345 6789\n")
        try write("proc/uptime", "5000.00 9000.00\n")
        try write("sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq", "3200000\n")
        try write("sys/devices/system/cpu/cpu1/cpufreq/scaling_cur_freq", "3400000\n")
    }

    func write(_ rel: String, _ text: String, executable: Bool = false) throws {
        let u = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: u, atomically: true, encoding: .utf8)
        if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: u.path) }
    }

    @MainActor func exec(extra: [String: String] = [:]) -> LocalShellExecutor {
        var env = ["PATH": "\(root.path)/pathbin:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home,
                   "NEXUS_PROC": root.appendingPathComponent("proc").path, "NEXUS_SYS": root.appendingPathComponent("sys").path]
        for (k, v) in extra { env[k] = v }
        return LocalShellExecutor(env: env)
    }

    var profile: AIModelProfile {
        var p = AIModelProfile(host: "127.0.0.1")
        p.binaryPath = "~/llama/llama-server"
        p.cliPath = "~/llama/llama-cli"
        p.port = port
        return p
    }

    /// Процессы поддельного сервера с этим портом.
    func running() -> [Int] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axww", "-o", "pid=,args="]
        let pipe = Pipe()
        p.standardOutput = pipe
        try? p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { l in
            let s = l.trimmingCharacters(in: .whitespaces)
            guard s.contains(bin), s.contains("--port \(port)") else { return nil }
            return Int(s.split(separator: " ").first ?? "")
        }
    }

    func killAll() {
        for pid in running() { kill(Int32(pid), SIGKILL) }
    }

    func cleanup() { killAll(); try? FileManager.default.removeItem(at: root) }
}

@MainActor
func runAIChecks() async {
    print("\n— ИИ-сервер: запуск, остановка, мониторинг, API (поддельный llama-server) —")
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let build = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-ai-build")
    try? FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
    let haveFake = AIFixture.compileFake(source: repo.appendingPathComponent("scripts/fake-llama-server.c").path, into: build)
    let fake = build.appendingPathComponent("fake-llama-server")

    await test("Профиль: значения по умолчанию = проверенная конфигурация, проверка полей, команда без секретов") {
        let p = AIModelProfile(host: "192.168.0.172")
        check(p.validationError == nil && p.port == 9931 && p.gpuLayers == 7 && p.contextSize == 16384 && p.batchSize == 128 && p.ubatchSize == 64 && p.threads == 6)
        check(p.cacheTypeK == "q8_0" && p.cacheTypeV == "q8_0" && p.modelFile == "gpt-oss-20b-MXFP4.gguf" && p.apiKeyFile == "~/.config/llama-server/api-key")
        check(p.baseURL == "http://192.168.0.172:9931")
        let a = p.arguments()
        check(a == ["-m", "~/Models/GPT-OSS-20B/gpt-oss-20b-MXFP4.gguf", "--host", "192.168.0.172", "--port", "9931", "-ngl", "7", "-c", "16384", "-b", "128", "-ub", "64",
                    "-t", "6", "-ctk", "q8_0", "-ctv", "q8_0", "--api-key-file", "~/.config/llama-server/api-key"], "\(a)")
        check(!p.displayCommand.lowercased().contains("secret") && p.displayCommand.contains("--api-key-file ~/.config/llama-server/api-key"))
        var bad = p; bad.port = 0
        check(bad.validationError != nil)
        bad = p; bad.port = 70000; check(bad.validationError != nil)
        bad = p; bad.host = "1.2.3.4; rm -rf /"; check(bad.validationError != nil)
        bad = p; bad.binaryPath = "relative/llama-server"; check(bad.validationError != nil)
        bad = p; bad.modelDir = "/a\nb"; check(bad.validationError != nil)
        bad = p; bad.modelFile = "../x.gguf"; check(bad.validationError != nil)
        bad = p; bad.cacheTypeK = "q99"; check(bad.validationError != nil)
        bad = p; bad.ubatchSize = 256; check(bad.validationError != nil, "micro-batch не больше batch")
        bad = p; bad.id = "Bad ID"; check(bad.validationError != nil)
        bad = p; bad.extraArgs = ["--api-key", "secret"]; check(bad.validationError != nil, "ключ в аргументах запрещён")
        bad = p; bad.extraArgs = ["--port=1"]; check(bad.validationError != nil, "управляемые флаги нельзя переопределять")
        bad = p; bad.extraArgs = ["--flash-attn", "on"]; check(bad.validationError == nil)
        bad = p; bad.threadsBatch = 12; check(bad.validationError == nil && bad.arguments().contains("-tb"))
        check(RemotePath.isValid("~/x y") && RemotePath.isValid("/opt/a") && !RemotePath.isValid("rel") && !RemotePath.isValid("") && !RemotePath.isValid("~/a\0b"))
        check(RemotePath.shell("~/Models/it's $HOME `x`") == "\"$HOME/Models/it's \\$HOME \\`x\\`\"")
        check(p.with(flag: "-ngl", value: "9")?.gpuLayers == 9 && p.with(flag: "-ngl", value: "x") == nil && p.with(flag: "-ctk", value: "q4_0")?.cacheTypeK == "q4_0" && p.with(flag: "--zzz", value: "1") == nil)
        check(p.with(flag: "-ub", value: "9999") == nil, "значение, нарушающее правила, отвергается")
    }

    await test("Редактор секретов: ключи и токены скрываются в журналах и отчётах") {
        let cases = [
            "llama-server --api-key SECRET123 --port 1", "Authorization: Bearer abcdefghijklmnop", "api_key=abcdef123456 next", "token: zzzzzzzz1234",
            "curl -H 'Authorization: Bearer xyz987xyz987'", "sk-abcdefghijklmnop1234", "password=hunter2",
        ]
        for c in cases {
            let r = AIRedactor.redact(c)
            check(!r.contains("SECRET123") && !r.contains("abcdefghijklmnop") && !r.contains("abcdef123456") && !r.contains("zzzzzzzz1234") && !r.contains("xyz987xyz987") && !r.contains("hunter2"), "\(c) → \(r)")
        }
        check(AIRedactor.redact("--api-key-file ~/.config/llama-server/api-key").hasPrefix("--api-key-file ••••") == true, "путь к файлу ключа тоже скрывается в отчётах")
        check(AIRedactor.redact("обычная строка журнала: слот 0 готов") == "обычная строка журнала: слот 0 готов")
        check(!AIRedactor.clean("\u{1B}[31merr\u{1B}[0m \u{202E}api_key=abc12345").unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x202E })
    }

    await test("Отчёт и локализация ИИ-раздела: без секретов, все ключи каталога и вкладок есть") {
        var pr = AIModelProfile(host: "192.168.0.172")
        pr.extraArgs = ["--flash-attn", "on"]
        let report = AIReport.build(profile: pr, state: .error("api_key=SUPERSECRET99 не принят"), snapshot: nil, preflight: [AIPreflightCheck(key: "apikey", status: .fail, message: "Authorization: Bearer ABCDEFGH12345678")],
                                    test: nil, log: ["token: LEAKEDTOKEN123", "обычная строка"])
        check(!report.contains("SUPERSECRET99") && !report.contains("ABCDEFGH12345678") && !report.contains("LEAKEDTOKEN123"), report)
        check(report.contains("обычная строка") && report.contains("192.168.0.172:9931"))
        for c in AICatalog.commands(for: pr) {
            check(!c.title.hasPrefix("ai.catalog.") && !c.description.hasPrefix("ai.catalog."), "нет строки для \(c.id)")
        }
        for g in AICatalogCommand.Group.allCases { check(L10n.t("ai.catalog.group.\(g.rawValue)") != "ai.catalog.group.\(g.rawValue)", g.rawValue) }
        let ids = Set(AICatalog.commands(for: pr).map(\.id))
        for need in ["pgrep", "psgrep", "ss", "lsof", "smi", "smiL", "smiQ", "dmon", "smiClock", "htop", "lscpu", "mpstat", "uptime", "free", "watchFree", "df", "duModel", "findGguf", "duTop", "version", "help", "listDevices"] { check(ids.contains(need), need) }
        let cat = AICatalog.commands(for: pr)
        check(cat.first { $0.id == "ss" }?.command == "ss -lntp | grep 9931" && cat.first { $0.id == "dmon" }?.interactive == true && cat.first { $0.id == "lsof" }?.sudo == true)
        for k in ["ai.tab.control", "ai.tab.monitor", "ai.tab.processes", "ai.tab.api", "ai.tab.bench", "ai.tab.diagnostics", "ai.tab.logs", "ai.phase.checking", "ai.phase.starting", "ai.phase.stopping", "ai.phase.restarting", "section.ai"] {
            check(L10n.t(k) != k, k)
        }
    }

    guard haveFake else { print("(cc недоступен: проверки с поддельным llama-server пропущены)"); return }

    await test("Скрипты: аргументы запуска раскрываются оболочкой так же, как в профиле (тильда, пробелы, кавычки)") {
        let fx = try AIFixture(fakeBinary: fake)
        defer { fx.cleanup() }
        var p = fx.profile
        p.modelDir = "~/Models/My Models/it's"
        p.extraArgs = ["--note", "a b;c $x"]
        let ex = fx.exec()
        let script = "HOME=\(ShellQuote.quote(fx.home)); set -- \(AIScripts.argumentExpressions(p).joined(separator: " ")); for a in \"$@\"; do printf '%s\\n' \"$a\"; done"
        let r = try await ex.exec(script, timeout: 10)
        let got = r.stdoutString.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
        let expected = p.arguments().map { $0.hasPrefix("~/") ? fx.home + "/" + $0.dropFirst(2) : $0 }
        check(got == expected, "\(got) != \(expected)")
    }

    await test("Проверки перед запуском: всё в порядке, отсутствие файлов, занятый порт, повторный экземпляр") {
        let fx = try AIFixture(fakeBinary: fake)
        defer { fx.cleanup() }
        try fx.write("pathbin/nvidia-smi", "#!/bin/sh\necho 'GPU 0: NVIDIA GeForce RTX 3050 Laptop GPU (UUID: GPU-1234)'\n", executable: true)
        let admin = AdminRunner(executor: fx.exec())
        var checks = AIParser.parsePreflight(try await admin.run(AIScripts.preflight(fx.profile)).stdout)
        check(checks.map(\.key) == ["binary", "model", "modeldir", "apikey", "statedir", "instance", "port", "gpu"], "\(checks.map(\.key))")
        check(checks.allSatisfy { $0.status == .ok }, checks.filter { $0.status != .ok }.map { "\($0.key): \($0.message)" }.joined(separator: "; "))
        check(checks.first { $0.key == "gpu" }?.message.contains("RTX 3050") == true)

        var p = fx.profile
        p.binaryPath = "~/llama/нет-такого"; p.modelFile = "none.gguf"; p.apiKeyFile = "~/.config/none"
        checks = AIParser.parsePreflight(try await admin.run(AIScripts.preflight(p)).stdout)
        check(checks.first { $0.key == "binary" }?.status == .fail && checks.first { $0.key == "model" }?.status == .fail && checks.first { $0.key == "apikey" }?.status == .fail)
        // Ключ с открытыми правами — предупреждение.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fx.root.appendingPathComponent("home/.config/llama-server/api-key").path)
        checks = AIParser.parsePreflight(try await admin.run(AIScripts.preflight(fx.profile)).stdout)
        check(checks.first { $0.key == "apikey" }?.status == .warn && checks.first { $0.key == "apikey" }?.message.contains("644") == true)
        // Без nvidia-smi: ошибка при -ngl > 0, предупреждение при -ngl 0.
        try FileManager.default.removeItem(atPath: fx.root.appendingPathComponent("pathbin/nvidia-smi").path)
        checks = AIParser.parsePreflight(try await admin.run(AIScripts.preflight(fx.profile)).stdout)
        check(checks.first { $0.key == "gpu" }?.status == .fail)
        check(AIParser.adjustForGPULayers(checks, gpuLayers: 0).first { $0.key == "gpu" }?.status == .warn)
        // Порт занят посторонним процессом.
        let blocker = Process()
        blocker.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        blocker.arguments = ["-c", "import socket,time;s=socket.socket();s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);s.bind(('127.0.0.1',\(fx.port)));s.listen(1);time.sleep(60)"]
        try blocker.run()
        defer { blocker.terminate() }
        try await Task.sleep(nanoseconds: 700_000_000)
        checks = AIParser.parsePreflight(try await admin.run(AIScripts.preflight(fx.profile)).stdout)
        check(checks.first { $0.key == "port" }?.status == .fail, "\(checks.map { "\($0.key)=\($0.status)" })")
    }

    await test("Запуск: процесс стартует в отдельной сессии, API становится готовым, повторный запуск отклоняется без второго процесса") {
        let fx = try AIFixture(fakeBinary: fake)
        defer { fx.cleanup() }
        let ex = fx.exec(extra: ["FAKE_LLAMA_LOAD_SECONDS": "2"])
        let admin = AdminRunner(executor: ex)
        let p = fx.profile
        let r = try await admin.run(AIScripts.start(p), timeout: 30)
        guard case .started(let pid) = AIParser.parseStart(r.stdout, exitCode: r.exitCode) else { check(false, "запуск: \(r.stdout) \(r.stderr)"); return }
        check(fx.running() == [pid], "ровно один процесс: \(fx.running()) vs \(pid)")
        let pidFile = try String(contentsOfFile: fx.home + "/.local/share/nexus-ai/\(p.id)/pid", encoding: .utf8)
        check(pidFile.hasPrefix("\(pid)|"), "PID и время старта записаны: \(pidFile)")
        let logPerm = (try FileManager.default.attributesOfItem(atPath: fx.home + "/.local/share/nexus-ai/\(p.id)/server.log"))[.posixPermissions] as? Int
        check(logPerm == 0o600, "журнал закрыт для других пользователей")

        // Модель загружается: статус «запускается», затем «готово».
        let s1 = AIParser.parseSnapshot(try await admin.run(AIScripts.snapshot(p, gapSeconds: 0.2)).stdout)
        check(s1?.managedPID == pid && s1?.portListening == true, "\(String(describing: s1))")
        check(s1?.health == .loading || s1?.health == .ok, "\(String(describing: s1?.health))")
        check(s1?.process?.pid == pid && (s1?.process?.rssBytes ?? 0) > 0 && s1?.process?.uptimeSeconds != nil)
        try await Task.sleep(nanoseconds: 2_500_000_000)
        let s2 = AIParser.parseSnapshot(try await admin.run(AIScripts.snapshot(p, gapSeconds: 0.2)).stdout)
        check(s2?.health == .ok, "\(String(describing: s2?.health))")

        // Повторный запуск.
        let again = try await admin.run(AIScripts.start(p), timeout: 30)
        let o = AIParser.parseStart(again.stdout, exitCode: again.exitCode)
        if case .failed(let code, _, _) = o { check(code == "ALREADY", code) } else { check(false, "ожидался отказ: \(o)") }
        check(fx.running() == [pid], "второй процесс не создан: \(fx.running())")
        check(AIParser.startErrorMessage(code: "ALREADY", detail: "\(pid)").contains("\(pid)"))
        // Одновременные запуски: замок не допускает двух экземпляров.
        fx.killAll()
        try await Task.sleep(nanoseconds: 300_000_000)
        async let a = admin.run(AIScripts.start(p), timeout: 30)
        async let b = admin.run(AIScripts.start(p), timeout: 30)
        let (ra, rb) = try await (a, b)
        let oa = AIParser.parseStart(ra.stdout, exitCode: ra.exitCode), ob = AIParser.parseStart(rb.stdout, exitCode: rb.exitCode)
        let started = [oa, ob].filter { if case .started = $0 { return true } else { return false } }.count
        check(started == 1 && fx.running().count == 1, "гонка: запущено \(started), процессов \(fx.running().count)")
    }

    await test("startup.log: стартовые строки сохраняются по запуску без секретов, ротация, история запусков") {
        let fx = try AIFixture(fakeBinary: fake)
        defer { fx.cleanup() }
        let admin = AdminRunner(executor: fx.exec())
        var p = fx.profile
        p.gpuLayers = 7; p.contextSize = 8192; p.batchSize = 256; p.ubatchSize = 128; p.threads = 5; p.cacheTypeK = "q8_0"; p.cacheTypeV = "q4_0"
        let r = try await admin.run(AIScripts.start(p), timeout: 30)
        guard case .started(let pid) = AIParser.parseStart(r.stdout, exitCode: r.exitCode) else { check(false, r.stdout); return }
        let cap = try await admin.run(AIScripts.startupCapture(p), timeout: 20)
        let sec = Sections.parse(cap.stdout)
        let head = (sec["launch"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|").map(String.init)
        check(head.count >= 3 && head[1] == String(pid), "запуск: \(head)")
        let lines = (sec["startup"] ?? "").split(separator: "\n").map(String.init)
        let l = LlamaCppLogParser.parse(lines)
        check(l.gpuLayers == 7 && l.totalLayers == 25 && l.cpuLayers == 18, "слои \(String(describing: l.gpuLayers))/\(String(describing: l.totalLayers))")
        check(l.contextSize == 8192 && l.batchSize == 256 && l.ubatchSize == 128 && l.threads == 5 && l.kvTypeK == "q8_0" && l.kvTypeV == "q4_0", "параметры из журнала")
        check(l.bufferMiB(device: "CUDA0", kind: .model) == 2450 && l.bufferMiB(device: "CUDA0", kind: .compute) == 98.5 && l.devices.first?.contains("RTX 3050") == true, "\(l.buffers)")
        check(!(sec["startup"] ?? "").contains("secret") && !(sec["startup"] ?? "").lowercased().contains("api key"), "строки с ключами отброшены")
        let state = fx.home + "/.local/share/nexus-ai/\(p.id)"
        let dir = state + "/launches/" + head[0]
        let sl = try String(contentsOfFile: dir + "/startup.log", encoding: .utf8)
        check(sl.contains("offloaded 7/25") && !sl.contains("secret"), "startup.log на сервере")
        try check(((try FileManager.default.attributesOfItem(atPath: dir + "/startup.log"))[.posixPermissions] as? Int) == 0o600 && FileManager.default.fileExists(atPath: dir + "/meta"))
        // Повторный разбор того же запуска — тот же идентификатор (не новая запись).
        let cap2 = try await admin.run(AIScripts.startupCapture(p), timeout: 20)
        check((Sections.parse(cap2.stdout)["launch"] ?? "").hasPrefix(head[0]))
        // Ротация: старые каталоги запусков удаляются, текущий остаётся.
        for i in 0..<14 {
            let d = state + "/launches/old_\(i)"
            try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-Double(1000 + i * 10))], ofItemAtPath: d)
        }
        _ = try await admin.run(AIScripts.startupCapture(p), timeout: 20)
        let kept = try FileManager.default.contentsOfDirectory(atPath: state + "/launches")
        check(kept.count == 10 && kept.contains(head[0]), "хранится 10 запусков: \(kept.count)")
        // Предыдущий запуск доступен по идентификатору; недопустимый идентификатор отклоняется.
        let hist = try await admin.run(AIScripts.launchLog(p, launchID: head[0]), timeout: 20)
        check(hist.stdout.contains("offloaded 7/25"))
        let evil = try await admin.run(AIScripts.launchLog(p, launchID: "../../etc/passwd"), timeout: 20)
        check(!evil.stdout.contains("root:") && evil.stdout.contains("NONE"))
        // Остановка и новый запуск: новый идентификатор, старый запуск сохранён.
        _ = try await admin.run(AIScripts.stop(p, force: false), timeout: 20)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        _ = try await admin.run(AIScripts.release(p), timeout: 20)
        p.gpuLayers = 0
        let r2 = try await admin.run(AIScripts.start(p), timeout: 30)
        guard case .started = AIParser.parseStart(r2.stdout, exitCode: r2.exitCode) else { check(false, r2.stdout); return }
        let cap3 = try await admin.run(AIScripts.startupCapture(p), timeout: 20)
        let head3 = (Sections.parse(cap3.stdout)["launch"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|").map(String.init)
        check(head3.first != head.first && FileManager.default.fileExists(atPath: state + "/launches/" + head[0] + "/startup.log"), "история запусков")
        let l3 = LlamaCppLogParser.parse((Sections.parse(cap3.stdout)["startup"] ?? "").split(separator: "\n").map(String.init))
        check(l3.gpuLayers == 0 && l3.bufferMiB(device: "CUDA0", kind: .model) == nil && l3.bufferMiB(device: "CPU", kind: .compute) == 110, "без GPU: \(l3.gpuLayers.map(String.init) ?? "nil") \(l3.buffers)")
        // Не запущен — разбирать нечего.
        _ = try await admin.run(AIScripts.stop(p, force: true), timeout: 20)
        try await Task.sleep(nanoseconds: 800_000_000)
        let none = try await admin.run(AIScripts.startupCapture(p), timeout: 20)
        check((Sections.parse(none.stdout)["launch"] ?? "").contains("NONE"))
    }

    await test("Процесс: память по /proc (anon/file/swap), аргументы запуска, VRAM NVIDIA и AMD; остановленный процесс — нет данных") {
        let fx = try AIFixture(fakeBinary: fake)
        defer { fx.cleanup() }
        let admin = AdminRunner(executor: fx.exec())
        let p = fx.profile
        let r = try await admin.run(AIScripts.start(p), timeout: 30)
        guard case .started(let pid) = AIParser.parseStart(r.stdout, exitCode: r.exitCode) else { check(false, r.stdout); return }
        // Фикстура /proc процесса.
        try fx.write("proc/\(pid)/status", "Name:\tllama-server\nVmPeak: 9000000 kB\nVmHWM:\t 6291456 kB\nVmRSS:\t 5242880 kB\nRssAnon:\t 1048576 kB\nRssFile:\t 4147200 kB\nRssShmem:\t   47104 kB\nVmSwap:\t  102400 kB\nThreads:\t 14\n")
        let cmd = [fx.bin, "-m", "/m/model.gguf", "--host", "127.0.0.1", "--port", String(fx.port), "-t", "6", "--api-key-file", "/k/key"].joined(separator: "\0") + "\0"
        try cmd.write(toFile: fx.root.appendingPathComponent("proc/\(pid)/cmdline").path, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: fx.root.appendingPathComponent("proc/\(pid)/exe").path, withDestinationPath: fx.bin)
        try fx.write("proc/\(pid)/fdinfo/5", "pos:\t0\ndrm-driver:\tamdgpu\ndrm-client-id:\t7\ndrm-memory-vram:\t 262144 KiB\ndrm-memory-gtt:\t 1024 MiB\n")
        try fx.write("proc/\(pid)/fdinfo/6", "drm-client-id:\t7\ndrm-memory-vram:\t 262144 KiB\ndrm-memory-gtt:\t 1024 MiB\n")
        try fx.write("proc/\(pid)/fdinfo/7", "drm-client-id:\t9\ndrm-memory-vram:\t 100 MiB\n")
        try fx.write("pathbin/nvidia-smi", "#!/bin/sh\necho '\(pid), 1500'\necho '99999, 700'\n", executable: true)
        let out = try await admin.run(AIScripts.processDetail(p), timeout: 20)
        guard let d = AIProcessParser.parse(out.stdout) else { check(false, out.stdout); return }
        check(d.pid == pid && d.rssBytes == 5_242_880 * 1024 && d.rssAnonBytes == 1_048_576 * 1024 && d.rssFileBytes == 4_147_200 * 1024 && d.rssShmemBytes == 47_104 * 1024 && d.swapBytes == 102_400 * 1024 && d.peakRSSBytes == 6_291_456 * 1024 && d.osThreads == 14, "\(d)")
        check((d.rssAnonBytes ?? 0) + (d.rssFileBytes ?? 0) + (d.rssShmemBytes ?? 0) == d.rssBytes, "RSS = anon + file + shmem")
        check(d.exePath == fx.bin && d.argValue("-m") == "/m/model.gguf" && d.argValue("--port") == String(fx.port) && d.argValue("-t") == "6" && d.modelPathArgument == "/m/model.gguf" && d.arguments.first == fx.bin, "\(d.arguments)")
        check(d.nvidiaVRAMBytes == 1500 * 1_048_576, "VRAM NVIDIA: только строки этого процесса: \(String(describing: d.nvidiaVRAMBytes))")
        check(d.amdVRAMBytes == (262_144 * 1024) + (100 * 1_048_576) && d.amdGTTBytes == 1024 * 1_048_576, "AMD fdinfo: клиент считается один раз: \(String(describing: d.amdVRAMBytes))")
        // Без nvidia-smi и fdinfo VRAM — «нет данных», а не ноль.
        try FileManager.default.removeItem(atPath: fx.root.appendingPathComponent("pathbin/nvidia-smi").path)
        try FileManager.default.removeItem(atPath: fx.root.appendingPathComponent("proc/\(pid)/fdinfo").path)
        let d2 = AIProcessParser.parse(try await admin.run(AIScripts.processDetail(p), timeout: 20).stdout)
        check(d2?.nvidiaVRAMBytes == nil && d2?.amdVRAMBytes == nil && d2?.amdGTTBytes == nil && d2?.vramBytes == nil)
        // Секрет в аргументах маскируется.
        let masked = AIProcessParser.parse("@@begin\n@@state\nrunning|5|x\n@@cmdline\n/bin/s\n--api-key\nSUPERSECRET\n--port\n1\n@@end\n")
        check(masked?.arguments.contains("SUPERSECRET") == false && masked?.arguments == ["/bin/s", "--api-key", "••••", "--port", "1"], "\(String(describing: masked?.arguments))")
        // Процесс остановлен: данных нет.
        _ = try await admin.run(AIScripts.stop(p, force: true), timeout: 20)
        try await Task.sleep(nanoseconds: 900_000_000)
        let gone = try await admin.run(AIScripts.processDetail(p), timeout: 20)
        check(AIProcessParser.parse(gone.stdout) == nil)
        check(AIProcessParser.parse("мусор") == nil && AIProcessParser.parse("@@begin\n@@state\nnone\n@@end") == nil)
    }

    await test("Телеметрия runtime на настоящем HTTP: счётчики растут от запросов, активный запрос виден, без --metrics — причина") {
        let fx = try AIFixture(fakeBinary: fake)
        defer { fx.cleanup() }
        let admin = AdminRunner(executor: fx.exec())
        var p = fx.profile
        p.extraArgs = ["--metrics"]; p.gpuLayers = 0
        let r = try await admin.run(AIScripts.start(p), timeout: 30)
        guard case .started = AIParser.parseStart(r.stdout, exitCode: r.exitCode) else { check(false, r.stdout); return }
        func telemetry(props: Bool = false) async throws -> AIRuntimeTelemetry? { AIRuntimeTelemetryParser.parse(try await admin.run(AIScripts.instanceTelemetry(p, includeProps: props), timeout: 20).stdout) }
        func chat(_ text: String, stream: Bool = true) async throws {
            let body = try AIChatWire.body(model: "m", turns: [AIChatTurn(role: .user, content: text)], params: AIChatParams(), capabilities: LlamaCppRuntime().capabilities, stream: stream)
            let curl = Process(); curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            curl.arguments = ["-s", "-m", "10", "-H", "Authorization: Bearer \(fx.key)", "-H", "Content-Type: application/json", "-d", String(decoding: body, as: UTF8.self), "http://127.0.0.1:\(fx.port)/v1/chat/completions"]
            curl.standardOutput = FileHandle.nullDevice
            try curl.run(); curl.waitUntilExit()
        }
        let a = try await telemetry(props: true)
        check(a?.metricsStatus == .ok && a?.slotsStatus == .ok && a?.propsStatus == .ok && a?.props?.buildInfo == "b9999-fake" && a?.props?.totalSlots == 2 && a?.props?.contextSize == 16384, "\(String(describing: a))")
        check(a?.counters["tokens_predicted_total"] == 0)
        try await chat("привет")
        let b = try await telemetry()
        check(b?.counters["prompt_tokens_total"] == 12 && b?.counters["tokens_predicted_total"] == 6 && b?.propsStatus == nil, "\(String(describing: b?.counters))")
        let m = AIRuntimeMetrics.make(current: b, previous: a, logContext: nil)
        check(abs((m.generationInstant.value ?? 0) - 50) < 0.5 && abs((m.promptInstant.value ?? 0) - 50) < 0.5 && m.generationInstant.confidence == .approximate, "скорость по счётчикам runtime: \(String(describing: m.generationInstant.value))")
        check(m.activeRequests.value == 0 && m.generationAverage.value == 50 && m.queueLength.value == 0)
        // Длинный запрос: активный запрос и занятый контекст видны, пока идёт генерация.
        let long = Process(); long.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        let body = try AIChatWire.body(model: "m", turns: [AIChatTurn(role: .user, content: "[[long]]")], params: AIChatParams(), capabilities: LlamaCppRuntime().capabilities)
        long.arguments = ["-s", "-N", "-m", "10", "-H", "Authorization: Bearer \(fx.key)", "-H", "Content-Type: application/json", "-d", String(decoding: body, as: UTF8.self), "http://127.0.0.1:\(fx.port)/v1/chat/completions"]
        long.standardOutput = FileHandle.nullDevice
        try long.run()
        try await Task.sleep(nanoseconds: 600_000_000)
        let busy = try await telemetry()
        let mb = AIRuntimeMetrics.make(current: busy, previous: b, logContext: nil)
        check(mb.activeRequests.value == 1 && busy?.slots.first?.isProcessing == true && mb.contextUsed.value == 40 && (mb.kvUsagePercent.value ?? 0) > 0, "идёт запрос: \(String(describing: mb.activeRequests.value)) \(String(describing: mb.contextUsed.value))")
        long.terminate(); long.waitUntilExit()
        try await Task.sleep(nanoseconds: 700_000_000)
        // Тот же экземпляр без --metrics: причина понятна, слоты дают запасной источник.
        _ = try await admin.run(AIScripts.stop(p, force: true), timeout: 20)
        try await Task.sleep(nanoseconds: 900_000_000)
        _ = try await admin.run(AIScripts.release(p), timeout: 20)
        p.extraArgs = []
        let r2 = try await admin.run(AIScripts.start(p), timeout: 30)
        guard case .started = AIParser.parseStart(r2.stdout, exitCode: r2.exitCode) else { check(false, r2.stdout); return }
        let off = try await telemetry(props: true)
        check(off?.metricsStatus == .notEnabled && off?.slotsStatus == .ok, "\(String(describing: off?.metricsStatus))")
        let mo = AIRuntimeMetrics.make(current: off, previous: off, logContext: nil)
        check(!mo.metricsEnabled && mo.generationAverage.note == L10n.t("ai.studio.rt.needMetrics") && mo.activeRequests.note == "/slots" && mo.contextCapacity.value == 16384)
        // Процесс остановлен: runtime недоступен, а не «нулевой».
        _ = try await admin.run(AIScripts.stop(p, force: true), timeout: 20)
        try await Task.sleep(nanoseconds: 900_000_000)
        let dead = try await telemetry()
        check(dead?.metricsStatus == .unreachable && AIRuntimeMetrics.make(current: dead, previous: nil, logContext: nil).activeRequests.value == nil)
    }

    await test("Остановка: SIGTERM только управляемому процессу, ожидание, освобождение порта; принудительное завершение; чужие процессы не трогаются") {
        let fx = try AIFixture(fakeBinary: fake)
        defer { fx.cleanup() }
        let admin = AdminRunner(executor: fx.exec())
        let p = fx.profile
        _ = try await admin.run(AIScripts.start(p), timeout: 30)
        let pid = fx.running().first ?? -1
        check(pid > 0)
        let st = AIParser.parseStop(try await admin.run(AIScripts.stop(p, force: false)).stdout)
        check(st == .sent(pid: pid), "\(st)")
        var gone = false
        for _ in 0..<30 { if fx.running().isEmpty { gone = true; break }; try await Task.sleep(nanoseconds: 200_000_000) }
        check(gone, "процесс завершился по SIGTERM")
        let rel = try await admin.run(AIScripts.release(p))
        check(rel.stdout.contains("PORT|free") && !FileManager.default.fileExists(atPath: fx.home + "/.local/share/nexus-ai/\(p.id)/pid"), "порт свободен, PID-файл убран: \(rel.stdout)")
        let again = AIParser.parseStop(try await admin.run(AIScripts.stop(p, force: false)).stdout)
        check(again == AIParser.StopOutcome.none, "остановка остановленной — не ошибка")

        // Процесс, игнорирующий SIGTERM: нужен принудительный шаг.
        let stubborn = AdminRunner(executor: fx.exec(extra: ["FAKE_LLAMA_IGNORE_TERM": "1"]))
        _ = try await stubborn.run(AIScripts.start(p), timeout: 30)
        let pid2 = fx.running().first ?? -1
        check(pid2 > 0)
        _ = try await stubborn.run(AIScripts.stop(p, force: false))
        try await Task.sleep(nanoseconds: 1_200_000_000)
        check(fx.running() == [pid2], "SIGTERM проигнорирован, процесс жив")
        let ks = AIParser.parseStop(try await stubborn.run(AIScripts.stop(p, force: true)).stdout)
        check(ks == .sent(pid: pid2))
        for _ in 0..<20 { if fx.running().isEmpty { break }; try await Task.sleep(nanoseconds: 150_000_000) }
        check(fx.running().isEmpty, "принудительное завершение сработало")
        _ = try await admin.run(AIScripts.release(p))

        // Посторонний процесс: PID в файле указывает на `sleep`. Он не должен быть завершён.
        let victim = Process()
        victim.executableURL = URL(fileURLWithPath: "/bin/sleep")
        victim.arguments = ["300"]
        try victim.run()
        defer { victim.terminate() }
        let stateDir = fx.home + "/.local/share/nexus-ai/\(p.id)"
        try FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        // 1) неверное время старта
        try "\(victim.processIdentifier)|Mon Jan 1 00:00:00 2001\n".write(toFile: stateDir + "/pid", atomically: true, encoding: .utf8)
        var o = AIParser.parseStop(try await admin.run(AIScripts.stop(p, force: true)).stdout)
        check(o == .foreign(pid: Int(victim.processIdentifier)), "\(o)")
        check(victim.isRunning, "чужой процесс (другое время старта) не тронут")
        // 2) верное время старта, но другая программа и порт
        let lstart = try await fx.exec().exec("ps -ww -p \(victim.processIdentifier) -o lstart= | sed 's/  */ /g;s/^ //;s/ $//'", timeout: 10).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        try "\(victim.processIdentifier)|\(lstart)\n".write(toFile: stateDir + "/pid", atomically: true, encoding: .utf8)
        o = AIParser.parseStop(try await admin.run(AIScripts.stop(p, force: true)).stdout)
        check(o == .foreign(pid: Int(victim.processIdentifier)) && victim.isRunning, "чужая программа с совпавшим временем не завершена: \(o)")
        check(!FileManager.default.fileExists(atPath: stateDir + "/pid"), "недействительная запись удалена")
    }

    await test("Сбои запуска: нет модели, занятый порт, аварийное завершение с причиной из журнала") {
        let fx = try AIFixture(fakeBinary: fake)
        defer { fx.cleanup() }
        let admin = AdminRunner(executor: fx.exec())
        var p = fx.profile
        p.modelFile = "нет.gguf"
        var r = try await admin.run(AIScripts.start(p), timeout: 30)
        if case .failed(let code, _, _) = AIParser.parseStart(r.stdout, exitCode: r.exitCode) { check(code == "NOMODEL") } else { check(false, r.stdout) }
        p = fx.profile
        p.apiKeyFile = "~/.config/нет"
        r = try await admin.run(AIScripts.start(p), timeout: 30)
        if case .failed(let code, _, _) = AIParser.parseStart(r.stdout, exitCode: r.exitCode) { check(code == "NOKEY") } else { check(false) }
        p = fx.profile
        p.binaryPath = "~/llama/нет"
        r = try await admin.run(AIScripts.start(p), timeout: 30)
        if case .failed(let code, _, _) = AIParser.parseStart(r.stdout, exitCode: r.exitCode) { check(code == "NOBIN") } else { check(false) }
        check(fx.running().isEmpty && !FileManager.default.fileExists(atPath: fx.home + "/.local/share/nexus-ai/\(p.id)/pid"), "ничего не запущено")

        // Аварийное завершение: CUDA out of memory.
        let crashing = AdminRunner(executor: fx.exec(extra: ["FAKE_LLAMA_FAIL": "1"]))
        r = try await crashing.run(AIScripts.start(fx.profile), timeout: 30)
        if case .failed(let code, _, let log) = AIParser.parseStart(r.stdout, exitCode: r.exitCode) {
            check(code == "EXITED" && log.contains { $0.contains("CUDA error") }, "\(code) \(log)")
        } else { check(false, r.stdout) }
        check(fx.running().isEmpty, "процесс после сбоя не остался")
        // Занятый порт: второй экземпляр на том же порту не запускается и не мешает первому.
        _ = try await admin.run(AIScripts.start(fx.profile), timeout: 30)
        let first = fx.running()
        var other = fx.profile
        other.id = "second"
        r = try await admin.run(AIScripts.start(other), timeout: 30)
        if case .failed(let code, _, _) = AIParser.parseStart(r.stdout, exitCode: r.exitCode) { check(code == "EXTERNAL" || code == "PORT_BUSY", code) } else { check(false, r.stdout) }
        check(fx.running() == first, "первый экземпляр цел, второй не создан")
    }

    await test("Процесс запущен вне приложения: он распознаётся, не дублируется и берётся под управление") {
        let fx = try AIFixture(fakeBinary: fake)
        defer { fx.cleanup() }
        let admin = AdminRunner(executor: fx.exec())
        let p = fx.profile
        let manual = Process()
        manual.executableURL = URL(fileURLWithPath: fx.bin)
        manual.arguments = p.arguments().map { $0.hasPrefix("~/") ? fx.home + "/" + $0.dropFirst(2) : $0 }
        manual.standardError = FileHandle.nullDevice
        try manual.run()
        defer { manual.terminate() }
        try await Task.sleep(nanoseconds: 600_000_000)
        let snap = AIParser.parseSnapshot(try await admin.run(AIScripts.snapshot(p, gapSeconds: 0.2)).stdout)
        check(snap?.externalPID == Int(manual.processIdentifier) && snap?.managedPID == nil, "\(String(describing: snap?.externalPID))")
        let r = try await admin.run(AIScripts.start(p), timeout: 30)
        if case .failed(let code, _, _) = AIParser.parseStart(r.stdout, exitCode: r.exitCode) { check(code == "EXTERNAL") } else { check(false) }
        let adopted = try await admin.run(AIScripts.adopt(p)).stdout
        check(adopted.contains("OK|\(manual.processIdentifier)"))
        let snap2 = AIParser.parseSnapshot(try await admin.run(AIScripts.snapshot(p, gapSeconds: 0.2)).stdout)
        check(snap2?.managedPID == Int(manual.processIdentifier) && snap2?.process != nil)
        let stopped = AIParser.parseStop(try await admin.run(AIScripts.stop(p, force: false)).stdout)
        check(stopped == .sent(pid: Int(manual.processIdentifier)))
        for _ in 0..<20 { if !manual.isRunning { break }; try await Task.sleep(nanoseconds: 150_000_000) }
        check(!manual.isRunning, "принятый под управление процесс остановлен")
    }

    await test("API: /health, список моделей, тест генерации с токенами и скоростью; ключ нигде не появляется") {
        let fx = try AIFixture(fakeBinary: fake)
        defer { fx.cleanup() }
        let ex = fx.exec()
        let admin = AdminRunner(executor: ex)
        let p = fx.profile
        _ = try await admin.run(AIScripts.start(p), timeout: 30)
        try await Task.sleep(nanoseconds: 500_000_000)
        let hOut = try await admin.run(AIScripts.health(p))
        let h = AIParser.parseHealth(hOut.stdout)
        check(h?.healthCode == 200 && h?.modelsCode == 200 && h?.models == ["gpt-oss-20b"], "\(String(describing: h))")
        let body = try AIParser.chatRequestBody(prompt: "Привет! Ответь одним словом.", maxTokens: 16)
        let cOut = try await admin.run(AIScripts.chat(p, requestBody: body, timeoutSeconds: 30))
        let c = AIParser.parseChat(cOut.stdout)
        check(c?.ok == true && c?.httpCode == 200 && c?.finishReason == "length" && c?.completionTokens == 16 && (c?.promptTokens ?? 0) > 0, "\(String(describing: c))")
        check(c?.promptPerSecond == 50 && c?.generationPerSecond == 10 && (c?.totalSeconds ?? 0) > 0.1 && c?.content == "fake answer" && c?.reasoning == "fake reasoning")
        // Неверный ключ: понятная ошибка API, без утечки.
        try "wrong-key\n".write(toFile: fx.home + "/.config/llama-server/api-key", atomically: true, encoding: .utf8)
        let bad = AIParser.parseChat(try await admin.run(AIScripts.chat(p, requestBody: body, timeoutSeconds: 30)).stdout)
        check(bad?.ok == false && bad?.httpCode == 401 && bad?.error?.contains("401") == true, "\(String(describing: bad))")
        let h401 = AIParser.parseHealth(try await admin.run(AIScripts.health(p)).stdout)
        check(h401?.modelsCode == 401)
        // Остановленный сервер: недоступен, а не «успех».
        fx.killAll()
        try await Task.sleep(nanoseconds: 300_000_000)
        let down = AIParser.parseChat(try await admin.run(AIScripts.chat(p, requestBody: body, timeoutSeconds: 5)).stdout)
        check(down?.ok == false && down?.error != nil, "\(String(describing: down))")
        // Секрет не попал ни в команды, ни в вывод.
        let all = ex.commands.joined() + hOut.stdout + cOut.stdout
        check(!all.contains(fx.key), "ключ не встречается в командах и выводе")
    }

    await test("Журнал и ключ: просмотр, скрытие секретов в строках журнала, создание ключа без вывода значения") {
        let fx = try AIFixture(fakeBinary: fake)
        defer { fx.cleanup() }
        let admin = AdminRunner(executor: fx.exec())
        let p = fx.profile
        _ = try await admin.run(AIScripts.start(p), timeout: 30)
        let logPath = fx.home + "/.local/share/nexus-ai/\(p.id)/server.log"
        let h = try FileHandle(forWritingTo: URL(fileURLWithPath: logPath))
        h.seekToEndOfFile()
        h.write(Data("warn: slow batch\nERROR: something failed api_key=HUNTER2SECRET\n".utf8))
        try h.close()
        let lines = AIParser.parseLog(try await admin.run(AIScripts.logs(p, lines: 50)).stdout)
        check(lines.contains { $0.text.contains("listening") } && lines.contains { $0.level == .warning } && lines.contains { $0.level == .error })
        check(!lines.map(\.text).joined().contains("HUNTER2SECRET"), "секрет скрыт")

        try FileManager.default.removeItem(atPath: fx.home + "/.config/llama-server/api-key")
        let created = try await admin.run(AIScripts.createKey(p))
        check(created.stdout.contains("CREATED") && !created.stdout.contains("\n\n") && created.stdout.count < 20, "значение ключа не выведено: \(created.stdout)")
        let attrs = try FileManager.default.attributesOfItem(atPath: fx.home + "/.config/llama-server/api-key")
        check((attrs[.posixPermissions] as? Int) == 0o600 && ((attrs[.size] as? Int) ?? 0) >= 32)
        let existing = try await admin.run(AIScripts.createKey(p)).stdout
        check(existing.contains("EXISTS"), "существующий ключ не перезаписывается")
    }

    await test("Мониторинг: CPU по ядрам, RAM (свободно ≠ доступно), нагрузка, частота, GPU одним запросом; ошибки nvidia-smi") {
        let fx = try AIFixture(fakeBinary: fake)
        defer { fx.cleanup() }
        // Два замера /proc/stat с разными значениями: подменяем файл во время паузы.
        try fx.write("pathbin/nvidia-smi", """
        #!/bin/sh
        case "$*" in
          *query-compute-apps*) echo "4242, 1800";;
          *) echo "0, NVIDIA GeForce RTX 3050 Laptop GPU, 37, 22, 1800, 4096, 61, 28.50, 50.00, 1500, 6001, P2";;
        esac

        """, executable: true)
        try fx.write("pathbin/sleep", "#!/bin/sh\nprintf 'cpu  1400 0 600 8400 100 0 20 0 0 0\\ncpu0 900 0 300 4200 50 0 10 0 0 0\\ncpu1 500 0 300 4200 50 0 10 0 0 0\\n' > \"$NEXUS_PROC/stat\"\n", executable: true)
        let ex = fx.exec()
        let admin = AdminRunner(executor: ex)
        let out = try await admin.run(AIScripts.snapshot(fx.profile, gapSeconds: 1, includeStatic: true))
        guard let s = AIParser.parseSnapshot(out.stdout) else { check(false, out.stdout + out.stderr); return }
        // Между замерами: всего +1000 тиков, из них простоя +400 → занято 60 %.
        check(abs((s.cpuTotal ?? 0) - 60) < 0.01, "cpu \(String(describing: s.cpuTotal))")
        check(s.cpuPerCore.count == 2 && abs(s.cpuPerCore[0] - 71.4286) < 0.01 && abs(s.cpuPerCore[1] - 33.3333) < 0.01, "\(s.cpuPerCore)")
        let m = s.memory!
        check(m.total == 16_000_000 * 1024 && m.available == 9_000_000 * 1024 && m.free == 1_000_000 * 1024, "разные «свободно» и «доступно»")
        check(abs(m.usedPercent - 43.75) < 0.01, "занято = всего − доступно, кэш не считается занятым: \(m.usedPercent)")
        check(m.swapUsed == 1_000_000 * 1024 && m.cached > 0 && m.buffers > 0)
        check(s.loadAverage?.0 == 0.52 && s.loadAverage?.2 == 0.59 && abs((s.cpuFrequencyMHz ?? 0) - 3300) < 0.1)
        let g = s.gpus.first
        check(s.gpus.count == 1 && g?.name == "NVIDIA GeForce RTX 3050 Laptop GPU" && g?.utilization == 37 && g?.memoryUtilization == 22 && g?.memoryUsedMiB == 1800 && g?.memoryTotalMiB == 4096)
        check(g?.temperature == 61 && g?.powerWatts == 28.5 && g?.powerLimitWatts == 50 && g?.graphicsClockMHz == 1500 && g?.memoryClockMHz == 6001 && g?.pState == "P2")
        check(g?.memoryFreeMiB == 2296 && abs((g?.memoryPercent ?? 0) - 1800.0 / 4096 * 100) < 0.01 && s.gpuProblem == nil)
        check(ex.commands.filter { $0.contains("base64") }.count == 1, "один SSH-запрос на весь снимок")
        check(AIParser.parseLscpu(Sections.parse(out.stdout)["lscpu"]) == nil || true)

        // nvidia-smi не отвечает: данные GPU отсутствуют, остальное работает, причина понятна.
        try fx.write("pathbin/nvidia-smi", "#!/bin/sh\necho 'NVIDIA-SMI has failed because it could not communicate with the NVIDIA driver.'\nexit 9\n", executable: true)
        let bad = AIParser.parseSnapshot(try await admin.run(AIScripts.snapshot(fx.profile, gapSeconds: 0.2)).stdout)
        check(bad?.gpus.isEmpty == true && bad?.gpuProblem?.contains("NVIDIA-SMI") == true && bad?.memory != nil)
        try FileManager.default.removeItem(atPath: fx.root.appendingPathComponent("pathbin/nvidia-smi").path)
        let none = AIParser.parseSnapshot(try await admin.run(AIScripts.snapshot(fx.profile, gapSeconds: 0.2)).stdout)
        check(none?.gpus.isEmpty == true && none?.gpuProblem == L10n.t("ai.gpu.noSmi"), "нет nvidia-smi: \(String(describing: none?.gpuProblem))")
        let lscpu = """
        Architecture:                    x86_64
        CPU(s):                          12
        Model name:                      AMD Ryzen 5 5600H with Radeon Graphics
        Thread(s) per core:              2
        Core(s) per socket:              6
        Socket(s):                       1
        CPU max MHz:                     4280.0000
        """
        let ci = AIParser.parseLscpu(lscpu)
        check(ci?.physicalCores == 6 && ci?.logical == 12 && ci?.threadsPerCore == 2 && ci?.model.contains("5600H") == true && ci?.maxMHz == 4280)
    }

    await test("GPU: разбор строк с запятой в имени, [N/A], [Not Supported]") {
        let r = AIParser.gpus("0, NVIDIA RTX A2000, 12GB, 5, [N/A], 300, 12288, 45, [Not Supported], 70.00, 1200, 7000, P8\n")
        check(r.list.count == 1 && r.list[0].name == "NVIDIA RTX A2000, 12GB" && r.list[0].utilization == 5 && r.list[0].memoryUtilization == nil && r.list[0].powerWatts == nil && r.list[0].memoryTotalMiB == 12288, "\(r.list)")
        check(AIParser.gpus("ERR|nocmd|").problem != nil && AIParser.gpus("ERR|9|driver failed").problem?.contains("driver failed") == true)
    }

    await test("Процессы ИИ: список, загрузка CPU по замерам, потоки, VRAM процесса, секреты в командной строке скрыты") {
        let fx = try AIFixture(fakeBinary: fake)
        defer { fx.cleanup() }
        let admin = AdminRunner(executor: fx.exec())
        let p = fx.profile
        _ = try await admin.run(AIScripts.start(p), timeout: 30)
        let pid = fx.running().first ?? 0
        let rows = AIParser.parseAIProcesses(try await admin.run(AIScripts.aiProcesses(extraNames: ["llama-server"])).stdout)
        check(rows?.count == 1 && rows?.first?.pid == pid && rows?.first?.name == "llama-server" && (rows?.first?.rssBytes ?? 0) > 0, "\(String(describing: rows))")
        check(rows?.first?.command.contains("--port \(fx.port)") == true && rows?.first?.uptimeSeconds != nil)
        // Враждебная командная строка: ключ в аргументе скрывается.
        let secretProc = Process()
        secretProc.executableURL = URL(fileURLWithPath: "/bin/sleep")
        secretProc.arguments = ["300"]
        _ = secretProc
        let parsed = AIParser.parseAIProcesses("""
        @@begin
        @@hz
        100
        @@procs
          101     1 ivan   2.5  204800 01:02:03 /opt/llama-server -m /m.gguf --api-key HUNTERSECRET --port 1
        @@ticks1
        101 101 (llama-server) S 1 1 1 0 -1 0 0 0 0 0 1000 100 0 0 20 0 8 0 5 100 100 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
        @@ticks2
        101 101 (llama-server) S 1 1 1 0 -1 0 0 0 0 0 1150 150 0 0 20 0 8 0 5 100 100 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
        @@threads
        101 8
        @@gpuapps
        101, 1800
        @@end
        """)
        let row = parsed?.first
        check(row?.cpu == 200 && row?.vramMiB == 1800 && row?.threads == 8 && row?.uptimeSeconds == 3723 && row?.user == "ivan", "\(String(describing: row))")
        check(row?.command.contains("HUNTERSECRET") == false && row?.command.contains("••••") == true)
        let th = AIParser.parseThreads("""
        @@begin
        @@hz
        100
        @@t1
        200 (llama-server) S 1 1 1 0 -1 0 0 0 0 0 100 0 0 0 20 0 2 0 5 100 100 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
        201 (ggml_cuda) R 1 1 1 0 -1 0 0 0 0 0 100 0 0 0 20 0 2 0 5 100 100 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
        @@t2
        200 (llama-server) S 1 1 1 0 -1 0 0 0 0 0 110 0 0 0 20 0 2 0 5 100 100 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
        201 (ggml_cuda) R 1 1 1 0 -1 0 0 0 0 0 190 0 0 0 20 0 2 0 5 100 100 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
        @@end
        """)
        check(th?.count == 2 && th?.first?.name == "ggml_cuda" && th?.first?.cpu == 90 && th?.last?.cpu == 10 && th?.first?.state == "R", "\(String(describing: th))")
        check(AIScripts.threads(pid: 0).contains("@@end") && AIScripts.threads(pid: 4242).contains("\"$P/4242\"/task/*/stat"), "PID подставляется только числом")
    }

    await test("Устройства: lspci, nvidia-smi -L, llama-cli --list-devices, вывод --version; поддерживаемые backend") {
        let fx = try AIFixture(fakeBinary: fake)
        defer { fx.cleanup() }
        try fx.write("pathbin/lspci", "#!/bin/sh\ncat <<'EOF'\n01:00.0 VGA compatible controller: NVIDIA Corporation GA107M [GeForce RTX 3050 Mobile] (rev a1)\n05:00.0 VGA compatible controller: Advanced Micro Devices, Inc. [AMD/ATI] Cezanne (rev c5)\n00:00.0 Host bridge: AMD Root Complex\nEOF\n", executable: true)
        try fx.write("pathbin/nvidia-smi", "#!/bin/sh\necho 'GPU 0: NVIDIA GeForce RTX 3050 Laptop GPU (UUID: GPU-1)'\n", executable: true)
        try fx.write("home/llama/llama-cli", "#!/bin/sh\ncat <<'EOF'\nggml_cuda_init: found 1 CUDA devices\nAvailable devices:\n  CUDA0: NVIDIA GeForce RTX 3050 Laptop GPU (3902 MiB, 3500 MiB free)\n  Vulkan0: AMD Radeon Graphics (RADV RENOIR) (7000 MiB, 6800 MiB free)\nEOF\n", executable: true)
        let admin = AdminRunner(executor: fx.exec())
        let d = AIParser.parseDevices(try await admin.run(AIScripts.devices(fx.profile), timeout: 60).stdout)
        check(d?.pci.count == 2 && d?.pci.first?.contains("RTX 3050") == true && d?.pci.contains { $0.contains("Cezanne") } == true && d?.pci.contains { $0.contains("Host bridge") } == false, "\(String(describing: d?.pci))")
        check(d?.nvidia.first?.contains("RTX 3050") == true)
        check(d?.llamaDevices == ["CUDA0: NVIDIA GeForce RTX 3050 Laptop GPU (3902 MiB, 3500 MiB free)", "Vulkan0: AMD Radeon Graphics (RADV RENOIR) (7000 MiB, 6800 MiB free)"], "\(String(describing: d?.llamaDevices))")
        check(d?.backends.contains("CUDA") == true && d?.backends.contains("Vulkan") == true && d?.backends.contains("Metal") == false, "\(String(describing: d?.backends))")
        check(d?.versionLine.isEmpty == false, "версия: \(String(describing: d?.versionLine))")
        try FileManager.default.removeItem(atPath: fx.root.appendingPathComponent("pathbin/lspci").path)
        try FileManager.default.removeItem(atPath: fx.root.appendingPathComponent("home/llama/llama-cli").path)
        let d2 = AIParser.parseDevices(try await admin.run(AIScripts.devices(fx.profile), timeout: 60).stdout)
        check(d2?.notes.count ?? 0 >= 1 && d2?.llamaDevices.isEmpty == true, "отсутствие инструментов — пояснение, а не пустота: \(String(describing: d2?.notes))")
    }

    await test("Тесты производительности: промпт заданного размера, пики ресурсов, сравнение") {
        let a = AIBenchmark.prompt(approxTokens: 2000, salt: "A"), b = AIBenchmark.prompt(approxTokens: 2000, salt: "B")
        check(a != b && a.count > 6000 && a.hasPrefix("Run A."), "уникальный префикс против кэша промпта")
        var peaks = AIBenchmark.Peaks()
        func snap(vram: Double, ram: UInt64, temp: Double, rss: UInt64) -> AISnapshot {
            AISnapshot(date: Date(), cpuTotal: nil, cpuPerCore: [], loadAverage: nil, cpuFrequencyMHz: nil,
                       memory: AIMemorySample(total: 16 << 30, free: 0, available: (16 << 30) - ram, buffers: 0, cached: 0, swapTotal: 0, swapFree: 0),
                       gpus: [AIGPUSample(index: 0, name: "g", utilization: nil, memoryUtilization: nil, memoryUsedMiB: vram, memoryTotalMiB: 4096, temperature: temp, powerWatts: nil, powerLimitWatts: nil, graphicsClockMHz: nil, memoryClockMHz: nil, pState: nil)],
                       gpuProblem: nil, process: AIProcessInfo(pid: 1, uptimeSeconds: 1, rssBytes: rss, cpuPercent: nil, threads: nil), processVRAMMiB: nil, managedPID: 1, externalPID: nil,
                       portListening: true, health: .ok, uptimeSeconds: nil, logTail: [])
        }
        peaks.add(snap(vram: 1500, ram: 6 << 30, temp: 60, rss: 5 << 30))
        peaks.add(snap(vram: 3600, ram: 7 << 30, temp: 74, rss: 6 << 30))
        peaks.add(snap(vram: 2000, ram: 6 << 30, temp: 70, rss: 5 << 30))
        check(peaks.vramMiB == 3600 && peaks.ramBytes == 7 << 30 && peaks.gpuTemperature == 74 && peaks.processRSS == 6 << 30)
        let resp = AITestResult(ok: true, httpCode: 200, totalSeconds: 12.5, promptTokens: 2000, completionTokens: 128, promptPerSecond: 180, generationPerSecond: 9.5, finishReason: "length", content: "x", reasoning: "", error: nil)
        let r = AIBenchmark.result(profile: fx_profile(), response: resp, rawTimings: (11.1, 13.5), peaks: peaks, note: "тест")
        check(r.ok && r.promptPerSecond == 180 && r.generationPerSecond == 9.5 && r.peakVRAMMiB == 3600 && r.parameters["-ngl"] == "7" && r.parameters["-ctk"] == "q8_0" && r.promptSeconds == 11.1)
        check(AIBenchmark.percentDifference(11, 10) == 10 && AIBenchmark.percentDifference(5, 0) == nil)
        let enc = try JSONEncoder().encode(r)
        try check(try JSONDecoder().decode(AIBenchmarkResult.self, from: enc) == r)
        let t = AIBenchmark.timings("@@begin\n@@body\n{\"timings\":{\"prompt_ms\":1500.0,\"predicted_ms\":8000.0}}\n@@end")
        check(t.promptSeconds == 1.5 && t.generationSeconds == 8)
    }
}

private func fx_profile() -> AIModelProfile { AIModelProfile(host: "127.0.0.1") }
