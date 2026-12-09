import Foundation
import NEXUSKit

/// Канал в памяти: «сервер» управляется из проверки.
final class MemoryTransport: AgentTransport, @unchecked Sendable {
    let lines: AsyncStream<String>
    private let cont: AsyncStream<String>.Continuation
    private let lock = NSLock()
    private var _sent: [String] = []
    private(set) var closed = false
    var failSend = false

    init() {
        var c: AsyncStream<String>.Continuation!
        lines = AsyncStream { c = $0 }
        cont = c
    }
    var sent: [String] { lock.lock(); defer { lock.unlock() }; return _sent }
    func send(_ line: String) throws {
        if failSend { throw SSHError.notConnected }
        lock.lock(); _sent.append(line); lock.unlock()
    }
    func close() { closed = true; cont.finish() }
    func serverSays(_ line: String) { cont.yield(line) }
    func serverHangsUp() { cont.finish() }
    func requestID(_ index: Int) -> Int? {
        guard index < sent.count, let o = try? JSONSerialization.jsonObject(with: Data(sent[index].utf8)) as? [String: Any] else { return nil }
        return (o["id"] as? NSNumber)?.intValue
    }
}

private func repoRoot() -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
}

func devAgentBinary() -> URL { repoRoot().appendingPathComponent("build/agent-dev/nexus-agent-darwin-arm64") }

/// Страховка для проверок с потоками событий: по истечении срока закрывает клиента,
/// поток завершается и проверка падает с ошибкой, а не висит.
private func closeLater(_ client: AgentClient, after seconds: Double = 5) -> Task<Void, Never> {
    Task {
        do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) } catch { return }
        await client.close()
    }
}

@MainActor
func runAgentChecks() async {
    print("\n— Агент: протокол, установщик, контракт Go↔Swift —")

    await test("Клиент: приветствие, ответы по id в любом порядке, ошибки агента") {
        let t = MemoryTransport()
        let client = AgentClient(transport: t)
        // Приветствие пришло до вызова waitForHello — не теряется.
        t.serverSays(#"{"event":"hello","data":{"name":"nexus-agent","version":"1.0.0","protocol":1,"schema":1,"serverId":"abc","os":"linux","arch":"amd64"}}"#)
        let hello = try await client.waitForHello(timeout: 2)
        check(hello.version == "1.0.0" && hello.protocolVersion == 1 && hello.serverId == "abc")

        // Два запроса одновременно; ответы приходят в обратном порядке.
        async let a: AgentConfig = client.getConfig()
        async let b: SystemInfo = client.info()
        await checkA(await waitUntil(2) { t.sent.count == 2 })
        let ids = [t.requestID(0)!, t.requestID(1)!]
        let methods = t.sent.map { s -> String in
            ((try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any])?["method"] as? String) ?? "" }
        let infoID = ids[methods.firstIndex(of: "info")!], cfgID = ids[methods.firstIndex(of: "config.get")!]
        t.serverSays(#"{"id":\#(infoID),"result":{"os":"Linux","addresses":[],"hasSystemd":true,"tools":[],"interfaces":[]}}"#)
        t.serverSays(#"{"id":\#(cfgID),"result":{"intervalSec":5,"retentionDays":7,"rawRetentionHours":3,"maxDbMb":64}}"#)
        let (cfg, info) = try await (a, b)
        check(cfg.intervalSec == 5 && cfg.maxDbMb == 64 && info.os == "Linux" && info.hasSystemd, "ответы не перепутались")

        // Ошибка агента
        async let bad: AgentConfig = client.getConfig()
        await checkA(await waitUntil(2) { t.sent.count == 3 })
        t.serverSays(#"{"id":\#(t.requestID(2)!),"error":{"code":"invalid_params","message":"плохо"}}"#)
        do { _ = try await bad; check(false) } catch let e as AgentError { check(e == .remote(code: "invalid_params", message: "плохо")) }

        // Мусор, чужие id и пустые строки не ломают разбор.
        for junk in ["", "не json", "[1,2]", #"{"id":999,"result":{}}"#, #"{"event":5}"#] { t.serverSays(junk) }
        async let ok: AgentConfig = client.getConfig()
        await checkA(await waitUntil(2) { t.sent.count == 4 })
        t.serverSays(#"{"id":\#(t.requestID(3)!),"result":{"intervalSec":2,"retentionDays":30,"rawRetentionHours":6,"maxDbMb":256}}"#)
        let okValue = try await ok
        check(okValue == AgentConfig.default, "после мусора клиент работает")
        await client.close()
    }

    await test("Клиент: таймаут, обрыв канала, недоступная запись") {
        let t = MemoryTransport()
        let client = AgentClient(transport: t)
        do { _ = try await client.raw("ping", nil, timeout: 0.3); check(false) }
        catch let e as AgentError { check(e == .timeout) }
        // Запоздавший ответ после таймаута игнорируется.
        t.serverSays(#"{"id":1,"result":{"ts":1}}"#)

        async let pend: Data = client.raw("status", nil, timeout: 10)
        await checkA(await waitUntil(2) { t.sent.count == 2 })
        t.serverHangsUp()
        do { _ = try await pend; check(false) } catch let e as AgentError { check(e == .connectionLost, "обрыв будит ожидающих") }
        await checkA(!(await client.isOpen))
        do { _ = try await client.raw("ping"); check(false) } catch let e as AgentError { check(e == .connectionLost) }
        do { _ = try await client.waitForHello(timeout: 1); check(false) } catch let e as AgentError { check(e == .connectionLost) }

        let t2 = MemoryTransport(); t2.failSend = true
        let c2 = AgentClient(transport: t2)
        do { _ = try await c2.raw("ping"); check(false) } catch let e as AgentError { check(e == .connectionLost) }
        // Приветствия нет вообще → таймаут, а не вечное ожидание.
        let c3 = AgentClient(transport: MemoryTransport())
        do { _ = try await c3.waitForHello(timeout: 0.3); check(false) } catch let e as AgentError { check(e == .timeout) }
    }

    await test("Клиент: подписка присылает типизированные снимки; чужие события не мешают") {
        let t = MemoryTransport()
        let client = AgentClient(transport: t)
        let watchdog = closeLater(client)
        defer { watchdog.cancel() }
        let streamTask = Task { () -> [AgentSampleEvent] in
            let s = try await client.subscribe(intervalMs: 500)
            var got: [AgentSampleEvent] = []
            for await e in s { got.append(e); if got.count == 2 { break } }
            return got
        }
        await checkA(await waitUntil(2) { t.sent.count == 1 })
        t.serverSays(#"{"id":\#(t.requestID(0)!),"result":{"subscribed":true}}"#)
        t.serverSays(#"{"event":"other","data":{}}"#)
        t.serverSays(#"{"event":"sample","data":{"ts":1000,"snapshot":{"timestamp":"2026-11-13T10:00:00Z","cpu":{"perCore":[],"load1":0.5},"gpus":[]}}}"#)
        t.serverSays(#"{"event":"sample","data":{"ts":2000,"snapshot":{"timestamp":"2026-11-13T10:00:02Z","cpu":{"usage":42.5,"perCore":[40,45]}}}}"#)
        let got = try await streamTask.value
        guard got.count == 2 else { check(false, "получено снимков: \(got.count)"); return }
        check(got.count == 2 && got[0].snapshot.cpu?.usage == nil && got[0].snapshot.gpus?.isEmpty == true, "usage отсутствует = nil, gpus [] = «нет видеокарт»")
        check(got[1].snapshot.cpu?.usage == 42.5 && got[1].snapshot.cpu?.perCore == [40, 45] && got[1].snapshot.gpus == nil)
        await client.close()
    }

    await test("Клиент: снимки, пришедшие вплотную за ответом на подписку, не теряются") {
        var lost = 0
        for _ in 0..<50 {
            let t = MemoryTransport()
            let client = AgentClient(transport: t)
            let watchdog = closeLater(client, after: 1)
            let live = Task { () -> Int in
                let s = try await client.subscribe(intervalMs: 500)
                var n = 0
                for await _ in s { n += 1; if n == 2 { break } }
                return n
            }
            while t.sent.isEmpty { await Task.yield() }
            // Ответ и оба снимка уже лежат в канале, пока подписчик ещё не проснулся.
            t.serverSays(#"{"id":\#(t.requestID(0)!),"result":{"subscribed":true}}"#)
            t.serverSays(#"{"event":"sample","data":{"ts":1,"snapshot":{"timestamp":"2026-11-13T10:00:00Z"}}}"#)
            t.serverSays(#"{"event":"sample","data":{"ts":2,"snapshot":{"timestamp":"2026-11-13T10:00:02Z"}}}"#)
            let n = (try? await live.value) ?? 0
            watchdog.cancel()
            await client.close()
            if n != 2 { lost += 1; if lost == 3 { break } }
        }
        check(lost == 0, "подписок с потерянными снимками: \(lost)")
    }

    await test("Клиент: параллельные экспорты и живая подписка не отбирают события друг у друга") {
        let t = MemoryTransport()
        let client = AgentClient(transport: t)
        let watchdog = closeLater(client)
        defer { watchdog.cancel() }
        let live = Task { () -> Int in
            let s = try await client.subscribe(intervalMs: 500)
            var n = 0
            for await _ in s { n += 1; if n == 2 { break } }
            return n
        }
        await checkA(await waitUntil(2) { t.sent.count == 1 })
        t.serverSays(#"{"id":\#(t.requestID(0)!),"result":{"subscribed":true}}"#)

        let from = Date(timeIntervalSince1970: 0), to = Date(timeIntervalSince1970: 100)
        async let exportA = client.export(format: "csv", metric: "a", from: from, to: to)
        async let exportB = client.export(format: "csv", metric: "b", from: from, to: to)
        await checkA(await waitUntil(2) { t.sent.count == 3 })
        let methods = (1...2).map { i -> (Int, String) in
            let o = try! JSONSerialization.jsonObject(with: Data(t.sent[i].utf8)) as! [String: Any]
            return ((o["id"] as! NSNumber).intValue, (o["params"] as! [String: Any])["metric"] as! String)
        }
        let idA = methods.first { $0.1 == "a" }!.0, idB = methods.first { $0.1 == "b" }!.0
        // Порции двух выгрузок перемешаны и имеют одинаковые номера; между ними приходят снимки.
        t.serverSays(#"{"event":"export.chunk","data":{"id":\#(idB),"seq":1,"data":"B1"}}"#)
        t.serverSays(#"{"event":"export.chunk","data":{"id":\#(idA),"seq":1,"data":"A1"}}"#)
        t.serverSays(#"{"event":"sample","data":{"ts":1,"snapshot":{"timestamp":"2026-11-13T10:00:00Z"}}}"#)
        t.serverSays(#"{"event":"export.chunk","data":{"id":\#(idA),"seq":2,"data":"A2"}}"#)
        t.serverSays(#"{"event":"sample","data":{"ts":2,"snapshot":{"timestamp":"2026-11-13T10:00:02Z"}}}"#)
        t.serverSays(#"{"id":\#(idB),"result":{"chunks":1,"bytes":2}}"#)
        t.serverSays(#"{"id":\#(idA),"result":{"chunks":2,"bytes":4}}"#)
        let (a, b) = try await (exportA, exportB)
        check(a == "A1A2" && b == "B1", "A=\(a) B=\(b)")
        let n = try await live.value
        check(n == 2, "подписка получила оба снимка")
        await client.close()
    }

    await test("Установщик: платформы, безопасность каталога и команд") {
        let inst = AgentInstaller(provider: nil)
        check((try? inst.platformKey(os: "Linux", arch: "x86_64")) == "linux-amd64")
        check((try? inst.platformKey(os: "Linux", arch: "aarch64")) == "linux-arm64")
        check(throwsError { _ = try inst.platformKey(os: "Linux", arch: "armv7l") }, "32-бит ARM не поддерживается")
        check(throwsError { _ = try inst.platformKey(os: "Darwin", arch: "arm64") }, "macOS не поддерживается по умолчанию")
        check(throwsError { _ = try inst.platformKey(os: "FreeBSD", arch: "amd64") })
        for bad in ["/tmp/a b", "/tmp/a;rm -rf ~", "$(reboot)", "/tmp/../etc", "", "a'b", "/x\ny", "`id`"] {
            var i = AgentInstaller(provider: nil); i.directory = bad
            check(throwsError { _ = try i.serveCommand() }, "каталог «\(bad)» должен быть отклонён")
        }
        let cmd = try inst.serveCommand()
        check(cmd == #"sh -c 'D=$HOME/.local/share/nexus-agent; NEXUS_AGENT_HOME="$D" exec "$D/nexus-agent" serve'"#, cmd)
        check(!cmd.contains("!") && !cmd.contains("\n"), "команда безопасна для csh/fish")
        check(AgentInstaller.sha256Hex(Data("ABC".utf8)) == "b5d4045c3f466fa91fe2cc6abe79232a1a57cdf104f7a26e716e0a1e2789df78")
    }

    await test("Версии и параметры агента") {
        check(AgentManager.isOlder("1.0.0", than: "1.0.1") && AgentManager.isOlder("1.9", than: "1.10") && AgentManager.isOlder("0.9.9", than: "1.0"))
        check(!AgentManager.isOlder("1.0.0", than: "1.0.0") && !AgentManager.isOlder("2.0", than: "1.9.9"))
        check(AgentConfig.default.isValid && !AgentConfig(intervalSec: 0, retentionDays: 30, rawRetentionHours: 6, maxDbMb: 256).isValid)
        check(!AgentConfig(intervalSec: 2, retentionDays: 400, rawRetentionHours: 6, maxDbMb: 256).isValid)
        for s in AgentInstallStep.allCases { check(!s.title.hasPrefix("agent.step."), s.rawValue) }
        for mode in ["systemd-user", "process", "none"] { check(L10n.t("agent.mode.\(mode)") != "agent.mode.\(mode)", mode) }
        let errs: [AgentError] = [.notInstalled, .unsupportedPlatform("x"), .incompatible("x"), .remote(code: "c", message: "m"), .timeout,
            .connectionLost, .badResponse("x"), .uploadFailed("x"), .checksumMismatch, .noHashTool, .activationFailed("x"),
            .serviceFailed("x"), .invalidDirectory("x"), .invalidConfig]
        for e in errs { check(!(e.errorDescription ?? "").hasPrefix("agent.error."), "\(e)") }
    }

    await test("Встроенные бинарники агента: манифест и контрольные суммы") {
        guard let provider = BundledAgentBinaries() else { check(false, "в приложении нет Agent/manifest.json"); return }
        check(provider.release.protocolVersion == AgentManager.supportedProtocol)
        for platform in ["linux-amd64", "linux-arm64"] {
            let data = try provider.binary(for: platform)
            check(data.count > 1_000_000 && data.prefix(4) == Data([0x7F, 0x45, 0x4C, 0x46]), "\(platform): ELF-файл")
            check(AgentInstaller.sha256Hex(data) == provider.release.binaries[platform])
        }
        check(throwsError { _ = try provider.binary(for: "windows-amd64") })
    }

    await test("Контракт Go↔Swift: реальный вывод агента декодируется в MetricSnapshot и SystemInfo") {
        let bin = devAgentBinary()
        guard FileManager.default.isExecutableFile(atPath: bin.path) else {
            print("  (пропущено: нет \(bin.path); выполните scripts/build-agent.sh --dev)"); return
        }
        let fx = try LinuxFixture(step: 0)
        defer { fx.cleanup() }
        var env = ProcessInfo.processInfo.environment
        env["NEXUS_PROC"] = fx.proc; env["NEXUS_SYS"] = fx.sys; env["NEXUS_ETC"] = fx.etc
        env["PATH"] = "\(fx.bin):/usr/bin:/bin"
        // Второй замер агента (через ~1 с) увидит файлы шага 1: появятся скорости.
        Task.detached {
            try? await Task.sleep(nanoseconds: 500_000_000)
            _ = try? LinuxFixture(step: 1, root: URL(fileURLWithPath: fx.root.path))
        }
        let once = try await ProcessRunner.run(executable: bin.path, arguments: ["once"], environment: env, timeout: 20)
        check(once.exitCode == 0, once.stderr)
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let snap = try dec.decode(MetricSnapshot.self, from: once.stdout)
        // Фикстура шага 1 считана агентом из файлов тем же форматом, что и скриптом: значения те же.
        check(snap.cpu?.usage != nil && snap.memory?.total == 16_384_000 * 1024, "CPU/память: \(String(describing: snap.cpu?.usage))")
        check(snap.gpus?.count == 2 && snap.gpus?[1].temperature == nil && snap.gpus?.first?.name == "NVIDIA GeForce RTX 3090", "GPU и N/A")
        check(snap.network?.interfaces.map(\.name).contains("eth0") == true && snap.disk?.filesystems.isEmpty == false)
        check(snap.temperatures?.contains { $0.group == .cpu } == true && snap.cpuTemperature == 57)
        check(snap.topCPU == nil || snap.topCPU?.isEmpty == false)

        let info = try await ProcessRunner.run(executable: bin.path, arguments: ["info"], environment: env, timeout: 20)
        let si = try dec.decode(SystemInfo.self, from: info.stdout)
        check(si.cpuModel == "Intel(R) Core(TM) i7-8700 CPU @ 3.20GHz" && si.logicalCPUs == 8 && si.physicalCores == 4)
        check(si.interfaces.first { $0.name == "eth0" }?.speedMbps == 1000)

        let ver = try await ProcessRunner.run(executable: bin.path, arguments: ["version"], timeout: 10)
        let vi = try dec.decode(AgentVersionInfo.self, from: ver.stdout)
        check(vi.version == BundledAgentBinaries()?.release.version && vi.protocolVersion == AgentManager.supportedProtocol && vi.name == "nexus-agent")
    }
}
