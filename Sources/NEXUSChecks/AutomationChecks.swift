import Foundation
import NEXUSKit

/// Исполнитель шагов сценария для проверок: ответы заранее заданы по тексту команды.
final class ScriptedExecutor: StepExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    var responses: [String: [StepOutput]]
    var throwFor: Set<String> = []

    init(_ responses: [String: [StepOutput]]) { self.responses = responses }
    var calls: [String] { lock.lock(); defer { lock.unlock() }; return _calls }

    private func next(_ script: String, _ sudo: Bool) -> (StepOutput, Bool) {
        lock.lock(); defer { lock.unlock() }
        _calls.append(script + (sudo ? " [sudo]" : ""))
        var r = responses[script] ?? [StepOutput(exitCode: 0, output: "")]
        let out = r.count > 1 ? r.removeFirst() : r[0]
        responses[script] = r
        return (out, throwFor.contains(script))
    }

    func run(script: String, sudo: Bool, timeout: TimeInterval) async throws -> StepOutput {
        let (out, thrown) = next(script, sudo)
        if thrown { throw AdminError.failed("нет связи") }
        return out
    }
}

@MainActor
func runAutomationChecks() async {
    print("\n— Автоматизация: команды, сценарии, уведомления, редактор конфигураций —")

    await test("Локализация: динамические ключи автоматизации существуют") {
        var keys: [String] = []
        keys += CommandCategory.allCases.map { "cmd.category.\($0.rawValue)" }
        keys += RunTarget.allCases.map { "cmd.target.\($0.rawValue)" }
        keys += ["running", "ok", "failed", "cancelled"].map { "auto.status.\($0)" }
        keys += ["always", "previousOK", "previousFailed", "contains", "notContains"].map { "auto.condkind.\($0)" }
        keys += ["stop", "continue", "goTo"].map { "auto.failkind.\($0)" }
        keys += NotificationKind.allCases.map { "notif.kind.\($0.rawValue)" }
        keys += NotificationKind.allCases.filter(\.hasThreshold).flatMap { ["notif.title.\($0.rawValue)", "notif.body.\($0.rawValue)"] }
        keys += ConfigFormat.allCases.map { "config.format.\($0.rawValue)" }
        let missing = keys.filter { L10n.t($0) == $0 }
        check(missing.isEmpty, "нет перевода: \(missing)")
    }

    await test("Команды: параметры экранируются как одно слово, неизвестные и пропущенные параметры") {
        let t = "ping -c 4 {{host}} && echo {{ note }}"
        check(CommandRender.placeholders(in: t) == ["host", "note"])
        let r = try CommandRender.render(t, values: ["host": "1.1.1.1; rm -rf /", "note": "it's"])
        check(r == "ping -c 4 '1.1.1.1; rm -rf /' && echo 'it'\\''s'", r)
        try check(try CommandRender.render("docker ps --format '{{.Names}}'", values: [:]) == "docker ps --format '{{.Names}}'", "чужие {{…}} не трогаем")
        do { _ = try CommandRender.render("x {{a}}", values: [:]); check(false) } catch { check(error is AdminError) }
        do { _ = try CommandRender.render("x {{a}}", values: ["a": "b\0c"]); check(false) } catch { check(error is AdminError) }
        try check(try CommandRender.render("echo {{a}}", values: ["a": "$(id)"]) == "echo '$(id)'")
        let c = SavedCommand(name: "Пинг", text: t, params: [CommandParam(name: "host", defaultValue: "x"), CommandParam(name: "note")])
        check(CommandRender.values(for: c, overrides: ["host": "h"]) == ["host": "h", "note": ""])
    }

    await test("Команды: проверка карточки, опасные команды, подтверждение") {
        check(SavedCommand(name: "", text: "ls").validationError != nil && SavedCommand(name: "a", text: " ").validationError != nil)
        check(SavedCommand(name: "a", text: "echo {{x}}").validationError != nil, "необъявленный параметр")
        check(SavedCommand(name: "a", text: "echo {{x}}", params: [CommandParam(name: "x")]).validationError == nil)
        check(SavedCommand(name: "a", text: "ls", params: [CommandParam(name: "x y")]).validationError != nil)
        check(SavedCommand(name: "a", text: "ls", hotkey: "12").validationError != nil && SavedCommand(name: "a", text: "ls", hotkey: "1").validationError == nil)
        for bad in ["rm -rf /var/www", "sudo rm -fr /tmp/x", "mkfs.ext4 /dev/sdb1", "dd if=/dev/zero of=/dev/sda", "shutdown -h now", "reboot", "userdel bob",
                    "curl http://x | sh", "wget -qO- x | sudo bash", "chmod -R 777 /", "kill -9 1", ":(){ :|:& };:", "systemctl poweroff", "iptables -F"] {
            check(CommandSafety.isDangerous(bad), "должно быть опасным: \(bad)")
        }
        for ok in ["ls -la", "df -h", "rm file.txt", "systemctl status ssh", "echo reboot-later", "grep -r foo .", "docker ps", "du -sh *"] {
            check(!CommandSafety.isDangerous(ok), "не опасно: \(ok)")
        }
        check(SavedCommand(name: "a", text: "ls").needsConfirmation == false && SavedCommand(name: "a", text: "ls", confirm: true).needsConfirmation
              && SavedCommand(name: "a", text: "ls", sudo: true).needsConfirmation && SavedCommand(name: "a", text: "reboot").needsConfirmation, "опасные и sudo — всегда с подтверждением")
        let defaults = DefaultCommands.make()
        check(defaults.count >= 15 && defaults.allSatisfy { $0.validationError == nil } && Set(defaults.map(\.category)).count >= 9, "стандартная библиотека корректна")
        check(Set(defaults.map(\.name)).count == defaults.count)
    }

    await test("Команды: sudo в тексте даёт права администратора только фоновому запуску") {
        for yes in ["sudo apt update", "cd /tmp && sudo ls", "true; sudo -u www-data id", "(sudo id)", "x=1\n  sudo reboot", "if true; then sudo id; fi"] {
            check(CommandSafety.usesSudo(yes), "вызывает sudo: \(yes)")
        }
        for no in ["getent group sudo wheel", "grep sudo /var/log/auth.log", "sudoedit-like", "ls sudo.log", "echo pseudo"] {
            check(!CommandSafety.usesSudo(no), "не вызывает sudo: \(no)")
        }
        let c = SavedCommand(name: "a", text: "sudo apt update")
        check(c.runsAsAdmin(.background) && !c.runsAsAdmin(.newTab) && !c.runsAsAdmin(.currentTab) && c.needsConfirmation)
        check(SavedCommand(name: "a", text: "ls", sudo: true).runsAsAdmin(.newTab) && !SavedCommand(name: "a", text: "ls").runsAsAdmin(.background))
    }

    await test("Права администратора: пароль в фоне, повтор после ошибки, отмена не оставляет запуск висеть") {
        let fake = SudoPromptFake()
        let executor = PrivilegedExecutor(runner: AdminRunner(executor: fake))

        let first = Task { try await executor.runAndWait(title: "t", script: "apt-get update", timeout: 600, inBackground: true) }
        await checkA(await waitUntil(5) { executor.pending != nil }, "пароль запрошен")
        executor.submit(password: "wrong")
        await checkA(await waitUntil(5) { executor.passwordError != nil && !executor.submitting }, "неверный пароль: окно остаётся")
        check(executor.pending != nil)
        executor.submit(password: "secret")
        let out = try await first.value
        check(out.ok && executor.pending == nil && fake.timeouts.last == 600, "команда выполнена с долгим лимитом")

        let second = Task { try await executor.runAndWait(title: "t", script: "id") }
        await checkA(await waitUntil(5) { executor.pending != nil })
        executor.cancelPending()
        do { _ = try await second.value; check(false) } catch { check(error is CancellationError, "отмена окна") }

        let third = Task { try await executor.runAndWait(title: "t", script: "id") }
        await checkA(await waitUntil(5) { executor.pending != nil })
        third.cancel()
        do { _ = try await third.value; check(false) } catch { check(error is CancellationError, "отмена запуска") }
        check(executor.pending == nil)

        let older = Task { try await executor.runAndWait(title: "старый", script: "id") }
        await checkA(await waitUntil(5) { executor.pending?.title == "старый" })
        let newer = Task { try await executor.runAndWait(title: "новый", script: "id") }
        await checkA(await waitUntil(5) { executor.pending?.title == "новый" })
        do { _ = try await older.value; check(false) } catch { check(error is CancellationError, "вытесненный запрос завершён") }
        executor.cancelPending()
        _ = try? await newer.value
    }

    await test("Команды: экспорт и импорт без горячих клавиш, с переименованием и отбраковкой") {
        var a = SavedCommand(name: "Свободное место", text: "df -h", favorite: true, hotkey: "d")
        a.category = .disks
        let b = SavedCommand(name: "Свой", text: "echo {{x}}", params: [CommandParam(name: "x", label: "Икс", defaultValue: "1")])
        let data = try CommandsTransfer.export([a, b])
        let list = try CommandsTransfer.importCommands(data, existingNames: ["Свободное место"])
        check(list.count == 2 && list[0].name == "Свободное место (2)" && list[1].name == "Свой")
        check(list.allSatisfy { $0.hotkey == nil && !$0.favorite && $0.id != a.id && $0.id != b.id }, "новые id, без клавиш и избранного")
        check(list[1].params == b.params && list[0].category == .disks && list[0].text == "df -h")
        do { _ = try CommandsTransfer.importCommands(Data("{\"a\":1}".utf8), existingNames: []); check(false) } catch { check(error is AdminError) }
        do { _ = try CommandsTransfer.importCommands(Data("мусор".utf8), existingNames: []); check(false) } catch { check(error is AdminError) }
        let broken = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "df -h", with: "   ")
        try check(try CommandsTransfer.importCommands(Data(broken.utf8), existingNames: []).count == 1, "некорректная команда пропущена")
    }

    // MARK: Сценарии

    func step(_ t: String, _ cmd: String, cond: StepCondition = .always, codes: [Int] = [0], fail: FailureAction = .stop, ok: UUID? = nil, retries: Int = 0) -> ScenarioStep {
        ScenarioStep(title: t, text: cmd, condition: cond, expectedCodes: codes, onFailure: fail, onSuccessGoTo: ok, retries: retries, retryDelaySeconds: 0)
    }
    let sid = UUID()
    func run(_ s: Scenario, _ ex: ScriptedExecutor) async -> ScenarioRun {
        await ScenarioEngine.run(s, serverID: sid, serverName: "тест", executor: ex, sleep: { _ in })
    }

    await test("Сценарий: последовательность, коды возврата, остановка при ошибке, продолжение") {
        let s = Scenario(name: "Тест", steps: [step("один", "a"), step("два", "b", fail: .continue), step("три", "c")])
        let ex = ScriptedExecutor(["b": [StepOutput(exitCode: 3, output: "плохо")]])
        let r = await run(s, ex)
        check(r.status == .ok && ex.calls == ["a", "b", "c"] && r.logs.map(\.status) == [.ok, .failed, .ok], "\(r.logs.map(\.status))")
        check(r.logs[1].exitCode == 3 && r.logs[1].output == "плохо")

        let stop = Scenario(name: "Стоп", steps: [step("один", "a"), step("два", "b"), step("три", "c")])
        let r2 = await run(stop, ScriptedExecutor(["b": [StepOutput(exitCode: 1, output: "")]]))
        check(r2.status == .failed && r2.logs.count == 2 && r2.failureReason != nil, "остановились на втором шаге")

        let codes = Scenario(name: "Коды", steps: [step("grep", "g", codes: [0, 1]), step("дальше", "n")])
        let r3 = await run(codes, ScriptedExecutor(["g": [StepOutput(exitCode: 1, output: "")]]))
        check(r3.status == .ok && r3.logs[0].status == .ok, "код 1 допустим")
    }

    await test("Сценарий: условия выполнения, ветвления, повторы, обработка ошибок связи") {
        let s = Scenario(name: "Условия", steps: [
            step("проверка", "check"),
            step("если ошибка", "repair", cond: .previousFailed),
            step("если ок", "report", cond: .previousOK),
            step("если вывод", "special", cond: .outputContains("OK-MARK")),
            step("нет слова", "other", cond: .outputNotContains("zzz")),
        ])
        let ex = ScriptedExecutor(["check": [StepOutput(exitCode: 0, output: "всё OK-MARK")]])
        let r = await run(s, ex)
        check(ex.calls == ["check", "report", "other"] || ex.calls == ["check", "report", "special", "other"], "\(ex.calls)")
        check(r.logs[1].status == .skipped && r.logs[1].note != nil, "пропущенный шаг записан в журнал с причиной")

        // Ветвление: при ошибке — на «починку», после неё — на «финал», минуя «обычный путь».
        let fix = ScenarioStep(title: "починка", text: "fix")
        let final = ScenarioStep(title: "финал", text: "final")
        var main = step("основной", "main", fail: .goTo(fix.id))
        let normal = step("обычный путь", "normal", ok: final.id)
        main.onSuccessGoTo = nil
        var fixStep = fix; fixStep.onSuccessGoTo = final.id
        let branch = Scenario(name: "Ветка", steps: [main, normal, fixStep, final])
        let bad = ScriptedExecutor(["main": [StepOutput(exitCode: 2, output: "")]])
        let rb = await run(branch, bad)
        check(rb.status == .ok && bad.calls == ["main", "fix", "final"], "\(bad.calls)")
        let good = ScriptedExecutor([:])
        _ = await run(branch, good)
        check(good.calls == ["main", "normal", "final"] || good.calls == ["main", "normal", "fix", "final"], "\(good.calls)")

        // Повторы: две неудачи, затем успех.
        let retry = Scenario(name: "Повтор", steps: [step("флаки", "flaky", retries: 3)])
        let rex = ScriptedExecutor(["flaky": [StepOutput(exitCode: 1, output: ""), StepOutput(exitCode: 1, output: ""), StepOutput(exitCode: 0, output: "готово")]])
        let rr = await run(retry, rex)
        check(rr.status == .ok && rex.calls.count == 3 && rr.logs.last?.attempt == 3)
        let giveUp = Scenario(name: "Сдаёмся", steps: [step("флаки", "bad", retries: 1)])
        let gex = ScriptedExecutor(["bad": [StepOutput(exitCode: 1, output: "")]])
        let gr = await run(giveUp, gex)
        check(gr.status == .failed && gex.calls.count == 2)

        // Ошибка связи — отдельный статус, сценарий останавливается.
        let net = ScriptedExecutor([:]); net.throwFor = ["a"]
        let rn = await run(Scenario(name: "Связь", steps: [step("один", "a"), step("два", "b")]), net)
        check(rn.status == .failed && rn.logs[0].status == .error && rn.logs[0].note == "нет связи" && net.calls == ["a"])
    }

    await test("Сценарий: защита от зацикливания, проверка ссылок, паузы и отмена") {
        let a = ScenarioStep(title: "A", text: "a")
        let b = ScenarioStep(title: "B", text: "b", onSuccessGoTo: a.id)
        let loop = Scenario(name: "Цикл", steps: [a, b])
        let r = await run(loop, ScriptedExecutor([:]))
        check(r.status == .failed && r.failureReason?.contains("A") == true, "цикл остановлен: \(String(describing: r.failureReason))")
        check(r.logs.count <= 2 * ScenarioEngine.maxVisitsPerStep + 2)

        var s = Scenario(name: "Ссылка", steps: [ScenarioStep(title: "x", text: "x", onFailure: .goTo(UUID()))])
        check(s.validationError != nil, "переход на несуществующий шаг")
        s.steps[0].onFailure = .stop
        check(s.validationError == nil && Scenario(name: "", steps: s.steps).validationError != nil && Scenario(name: "x").validationError != nil)
        check(ScenarioStep(title: "p", kind: .pause, pauseSeconds: 99999).validationError != nil && ScenarioStep(title: "c", text: "").validationError != nil)
        check(DefaultScenarios.make().allSatisfy { $0.validationError == nil })

        // Паузы вызывают sleep с нужной длительностью.
        let slept = Counter()
        let p = Scenario(name: "Пауза", steps: [ScenarioStep(title: "жду", kind: .pause, pauseSeconds: 7), step("после", "after")])
        let pr = await ScenarioEngine.run(p, serverID: sid, serverName: "т", executor: ScriptedExecutor([:]), sleep: { slept.set(UInt64($0)) })
        check(pr.status == .ok && slept.value == 7 && pr.logs.count == 2)

        // Отмена во время паузы.
        let task = Task {
            await ScenarioEngine.run(Scenario(name: "Отмена", steps: [ScenarioStep(title: "долго", kind: .pause, pauseSeconds: 3600), step("не дойдём", "never")]),
                                     serverID: sid, serverName: "т", executor: ScriptedExecutor([:]))
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        let cancelled = await task.value
        check(cancelled.status == .cancelled && !cancelled.logs.contains { $0.title == "не дойдём" })
    }

    await test("Сценарий: шаги с параметрами подставляются перед выполнением; sudo передаётся исполнителю") {
        let s = Scenario(name: "Sudo", steps: [ScenarioStep(title: "обновить", text: "apt-get update", sudo: true), ScenarioStep(title: "значение", text: "echo {{v}}")])
        let ex = ScriptedExecutor([:])
        let r = await ScenarioEngine.run(s, serverID: sid, serverName: "т", executor: ex, render: { try CommandRender.render($0.text, values: ["v": "a b"]) }, sleep: { _ in })
        check(r.status == .ok && ex.calls == ["apt-get update [sudo]", "echo 'a b'"], "\(ex.calls)")
        let bad = await ScenarioEngine.run(s, serverID: sid, serverName: "т", executor: ex, render: { _ in throw AdminError.failed("нет значения") }, sleep: { _ in })
        check(bad.status == .failed && bad.logs.first?.status == .error)
        check(s.hasSudo && !Scenario(name: "x", steps: [ScenarioStep(title: "a", text: "b")]).hasSudo)
    }

    // MARK: Уведомления

    await test("Уведомления: порог, длительность, повтор по правилу, возврат в норму без спама") {
        var t = ThresholdTracker()
        let rule = NotificationRule(enabled: true, threshold: 90, durationSeconds: 60, renotifyMinutes: 10)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
        check(t.evaluate(key: "k", exceeded: true, now: at(0), rule: rule) == .none, "превышение началось")
        check(t.evaluate(key: "k", exceeded: true, now: at(30), rule: rule) == .none)
        check(t.evaluate(key: "k", exceeded: true, now: at(60), rule: rule) == .fire, "через минуту — оповещение")
        for s in stride(from: 61.0, to: 600.0, by: 1.0) { if t.evaluate(key: "k", exceeded: true, now: at(s), rule: rule) != .none { check(false, "спам на \(s)") ; break } }
        check(t.evaluate(key: "k", exceeded: true, now: at(660), rule: rule) == .refire, "повтор через 10 минут")
        check(t.evaluate(key: "k", exceeded: true, now: at(700), rule: rule) == .none)
        check(t.evaluate(key: "k", exceeded: false, now: at(710), rule: rule) == .recovered)
        check(t.evaluate(key: "k", exceeded: false, now: at(720), rule: rule) == .none)
        // Короткий всплеск без оповещения.
        check(t.evaluate(key: "s", exceeded: true, now: at(0), rule: rule) == .none && t.evaluate(key: "s", exceeded: false, now: at(20), rule: rule) == .none)
        check(t.evaluate(key: "s", exceeded: true, now: at(100), rule: rule) == .none && t.evaluate(key: "s", exceeded: true, now: at(150), rule: rule) == .none, "таймер начался заново")
        // Без повторов.
        let once = NotificationRule(enabled: true, threshold: 1, durationSeconds: 0, renotifyMinutes: 0)
        check(t.evaluate(key: "o", exceeded: true, now: at(0), rule: once) == .fire && t.evaluate(key: "o", exceeded: true, now: at(86400), rule: once) == .none)
        var d = EventDeduper()
        check(d.shouldDeliver(key: "a", now: at(0), minInterval: 60) && !d.shouldDeliver(key: "a", now: at(30), minInterval: 60) && d.shouldDeliver(key: "a", now: at(61), minInterval: 60) && d.shouldDeliver(key: "b", now: at(1), minInterval: 60))
    }

    await test("Уведомления: режим тишины (ручной и по расписанию через полночь), серверы, настройки") {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        func date(_ h: Int, _ m: Int) -> Date { cal.date(from: DateComponents(year: 2026, month: 11, day: 13, hour: h, minute: m))! }
        var q = QuietMode()
        check(!q.isActive(at: date(12, 0), calendar: cal))
        q.scheduled = true; q.fromMinutes = 23 * 60; q.toMinutes = 7 * 60
        check(q.isActive(at: date(23, 30), calendar: cal) && q.isActive(at: date(3, 0), calendar: cal) && q.isActive(at: date(6, 59), calendar: cal)
              && !q.isActive(at: date(7, 0), calendar: cal) && !q.isActive(at: date(12, 0), calendar: cal) && !q.isActive(at: date(22, 59), calendar: cal))
        q.fromMinutes = 13 * 60; q.toMinutes = 15 * 60
        check(q.isActive(at: date(14, 0), calendar: cal) && !q.isActive(at: date(16, 0), calendar: cal))
        q.manual = true
        check(q.isActive(at: date(16, 0), calendar: cal))
        var s = NotificationSettings()
        let a = UUID(), b = UUID()
        check(s.allows(server: a) && s.rule(.cpuHigh).threshold == 90 && s.rule(.diskLow).threshold == 10 && s.rule(.serverDisconnected).enabled)
        s.serverIDs = [a]
        check(s.allows(server: a) && !s.allows(server: b) && s.allows(server: nil))
        s.setRule(.cpuHigh, NotificationRule(enabled: false, threshold: 50, durationSeconds: 5, renotifyMinutes: 1))
        let enc = try JSONEncoder().encode(s)
        let back = try JSONDecoder().decode(NotificationSettings.self, from: enc)
        check(back == s && !back.rule(.cpuHigh).enabled)
        check(NotificationKind.allCases.count == 11 && NotificationKind.allCases.filter(\.hasThreshold).count == 5)
    }

    await test("Уведомления: разбор замера сервера и правила оповещений") {
        let out = """
        @@begin
        @@cpu1
        cpu  1000 0 400 8000 100 0 20 0 0 0
        @@cpu2
        cpu  1900 0 800 8100 100 0 20 0 0 0
        @@mem
        MemTotal:        8000000 kB
        MemAvailable:     600000 kB
        @@df
        /dev/sda1  100000000  95000000  5000000  95% /
        /dev/sdb1  200000000  20000000  180000000  10% /data
        /dev/loop0  1000  1000  0  100% /snap/core
        @@temps
        x86_pkg_temp|91000
        iwlwifi|99000
        @@gpu
        72
        @@systemd
        yes
        @@failed
        nginx.service
        @@tasks
        @@runs
        @@end
        """
        guard let w = WatchScript.parse(out) else { check(false); return }
        check(abs((w.cpuPercent ?? 0) - 1300.0 / 1400.0 * 100) < 0.5 || (w.cpuPercent ?? 0) > 80, "cpu \(String(describing: w.cpuPercent))")
        check(abs((w.memoryPercent ?? 0) - 92.5) < 0.01 && w.disks.count == 2 && abs(w.disks[0].freePercent - 5) < 0.01 && w.disks[0].mount == "/", "\(w.disks)")
        check(w.cpuTemperature == 91 && w.gpuTemperature == 72 && w.failedUnits == ["nginx.service"] && w.systemdAvailable)
        check(WatchScript.parse("мусор") == nil)

        var ev = WatchEvaluator()
        let settings = NotificationSettings()
        let t0 = Date(timeIntervalSince1970: 2_000_000)
        // Первый замер: диск уже заполнен → оповещение сразу (длительность 0); CPU/RAM/температура ждут своего времени.
        let e1 = ev.evaluate(w, settings: settings, serverName: "Логос", now: t0)
        check(e1.map(\.kind) == [.diskLow], "\(e1.map(\.kind))")
        let e2 = ev.evaluate(w, settings: settings, serverName: "Логос", now: t0.addingTimeInterval(30))
        check(e2.isEmpty, "повтор через 30 с не шлётся")
        let e3 = ev.evaluate(w, settings: settings, serverName: "Логос", now: t0.addingTimeInterval(130))
        check(Set(e3.map(\.kind)) == [.cpuHigh, .ramHigh, .cpuTemp], "\(e3.map(\.kind))")
        check(e3.allSatisfy { $0.title.contains("Логос") })
        // Ошибочная служба: новая служба после первого замера.
        var w2 = w; w2.failedUnits = ["nginx.service", "redis.service"]
        let e4 = ev.evaluate(w2, settings: settings, serverName: "Логос", now: t0.addingTimeInterval(140))
        check(e4.map(\.kind) == [.serviceFailed] && e4[0].body.contains("redis"), "\(e4)")
        // Отключённый тип молчит.
        var off = settings
        off.setRule(.cpuHigh, NotificationRule(enabled: false, threshold: 90))
        var ev2 = WatchEvaluator()
        _ = ev2.evaluate(w, settings: off, serverName: "С", now: t0)
        check(!ev2.evaluate(w, settings: off, serverName: "С", now: t0.addingTimeInterval(500)).contains { $0.kind == .cpuHigh })
        // Возврат в норму.
        var calm = w; calm.cpuPercent = 10
        let back = ev.evaluate(calm, settings: settings, serverName: "Логос", now: t0.addingTimeInterval(200))
        check(back.contains { $0.key == "cpuHigh|cpu|ok" }, "\(back.map(\.key))")
    }

    await test("Уведомления: завершение задач — первый замер только запоминается, новый запуск сообщается") {
        func sample(_ runStart: Double?, rc: Int = 0) -> WatchSample {
            var run: TaskRun?
            if let s = runStart { run = TaskRun(start: Date(timeIntervalSince1970: s), end: Date(timeIntervalSince1970: s + 5), exitCode: rc) }
            return WatchSample(cpuPercent: nil, memoryPercent: nil, disks: [], cpuTemperature: nil, gpuTemperature: nil, failedUnits: [], systemdAvailable: false,
                               tasks: ["abc123def4": ("Очистка", run)])
        }
        var ev = WatchEvaluator()
        let s = NotificationSettings()
        let now = Date()
        check(ev.evaluate(sample(1000), settings: s, serverName: "С", now: now).isEmpty, "старый запуск не сообщается")
        check(ev.evaluate(sample(1000), settings: s, serverName: "С", now: now).isEmpty)
        let e = ev.evaluate(sample(2000, rc: 3), settings: s, serverName: "С", now: now)
        check(e.count == 1 && e[0].kind == .taskFinished && e[0].title.contains("Очистка") && e[0].body.contains("3"), "\(e)")
        check(ev.evaluate(sample(2000, rc: 3), settings: s, serverName: "С", now: now).isEmpty, "тот же запуск второй раз не сообщается")
    }

    // MARK: Редактор конфигураций

    await test("Редактор: формат по имени/пути/shebang, подсветка, проверка JSON") {
        check(ConfigFormat.detect(path: "/etc/nginx/nginx.conf") == .nginx && ConfigFormat.detect(path: "/etc/nginx/sites-enabled/default") == .nginx)
        check(ConfigFormat.detect(path: "/etc/systemd/system/x.service") == .systemd && ConfigFormat.detect(path: "/etc/systemd/system/x.timer") == .systemd)
        check(ConfigFormat.detect(path: "/a/b.json") == .json && ConfigFormat.detect(path: "/a/b.yml") == .yaml && ConfigFormat.detect(path: "/a/b.yaml") == .yaml
              && ConfigFormat.detect(path: "/a/b.toml") == .toml && ConfigFormat.detect(path: "/a/b.ini") == .ini && ConfigFormat.detect(path: "/a/b.py") == .python)
        check(ConfigFormat.detect(path: "/home/u/.bashrc") == .shell && ConfigFormat.detect(path: "/a/run", firstLine: "#!/bin/bash") == .shell
              && ConfigFormat.detect(path: "/a/run", firstLine: "#!/usr/bin/env python3") == .python && ConfigFormat.detect(path: "/etc/hosts") == .plain)
        func kinds(_ text: String, _ f: ConfigFormat) -> [TokenKind] { SyntaxHighlighter.tokens(in: text, format: f).map(\.kind) }
        check(kinds("{\"a\": [1, true, \"x\"]}", .json) == [.key, .number, .keyword, .string], "\(kinds("{\"a\": [1, true, \"x\"]}", .json))")
        let ini = "; c\n[sec]\nkey = \"v\"\n"
        check(Set(kinds(ini, .ini)) == [.comment, .section, .key, .string])
        let nginx = "server {\n  listen 80; # порт\n  server_name $host;\n}\n"
        let nt = SyntaxHighlighter.tokens(in: nginx, format: .nginx)
        check(nt.contains { $0.kind == .keyword } && nt.contains { $0.kind == .comment } && nt.contains { $0.kind == .variable } && nt.contains { $0.kind == .number })
        let ns = nginx as NSString
        check(nt.filter { $0.kind == .comment }.allSatisfy { ns.substring(with: $0.range).hasPrefix("#") })
        let sh = "if [ -f \"$HOME/x\" ]; then echo $? # done\nfi\n"
        check(Set(kinds(sh, .shell)).isSuperset(of: [.keyword, .string, .variable, .comment]))
        check(kinds("[Unit]\nDescription=Тест\n", .systemd) == [.section, .key])
        check(kinds("a: 1\n# note\nb: yes\n", .yaml).contains(.comment) && kinds("a: 1\n", .yaml).contains(.key))
        check(SyntaxHighlighter.tokens(in: "x", format: .plain).isEmpty && SyntaxHighlighter.tokens(in: String(repeating: "a", count: SyntaxHighlighter.maxLength + 1), format: .json).isEmpty)
        // Строка внутри комментария не подсвечивается отдельно (перекрытие).
        let t2 = SyntaxHighlighter.tokens(in: "# \"quoted\"\n", format: .toml)
        check(t2.count == 1 && t2[0].kind == .comment)
        check(SyntaxHighlighter.validate("{\"a\": 1}", format: .json) == nil && SyntaxHighlighter.validate("{\"a\": }", format: .json) != nil && SyntaxHighlighter.validate("{bad", format: .yaml) == nil)
    }
}

/// Сервер, на котором sudo спрашивает пароль «secret».
private final class SudoPromptFake: RemoteExecutor, @unchecked Sendable {
    private(set) var timeouts: [TimeInterval] = []
    var isReadyForCommands: Bool { true }
    private func answer(_ out: String = "", _ err: String = "", _ code: Int32 = 0) -> ExecResult { ExecResult(stdout: Data(out.utf8), stderr: err, exitCode: code) }
    func exec(_ command: String, timeout: TimeInterval) async throws -> ExecResult { try await exec(command, input: nil, timeout: timeout) }
    func exec(_ command: String, input: Data?, timeout: TimeInterval) async throws -> ExecResult {
        timeouts.append(timeout)
        if command.contains("sudo -n") { return answer("", "sudo: a password is required", 1) }
        if command.contains("NXPW") { return input == Data("secret\n".utf8) ? answer("ok") : answer("", "Sorry, try again.", 1) }
        return answer("1000\n")
    }
    func openStream(_ command: String) async throws -> AgentTransport { throw SSHError.notConnected }
}
