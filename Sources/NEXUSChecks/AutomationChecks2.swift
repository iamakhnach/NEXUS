import AppKit
import Foundation
import NEXUSKit

final class FakeNotifier: SystemNotifier, @unchecked Sendable {
    private let lock = NSLock()
    private var _delivered: [(String, Bool)] = []
    var delivered: [(String, Bool)] { lock.lock(); defer { lock.unlock() }; return _delivered }
    func requestAuthorization() {}
    func deliver(id: UUID, title: String, body: String, sound: Bool) { lock.lock(); _delivered.append((title, sound)); lock.unlock() }
}

@MainActor
func runAutomationChecks2() async {
    print("\n— Автоматизация: хранилища и безопасное сохранение конфигураций —")

    await test("Библиотека команд: сохранение, горячие клавиши, копия, импорт/экспорт, перезапуск приложения") {
        let dir = tempURL("lib").deletingLastPathComponent()
        let cs = JSONFileStore<[SavedCommand]>(url: dir.appendingPathComponent("c.json")), rs = JSONFileStore<[CommandRun]>(url: dir.appendingPathComponent("r.json"))
        let lib = CommandLibrary(commandsStore: cs, runsStore: rs)
        check(lib.commands.count >= 15, "стандартная библиотека создана")
        let n = lib.commands.count
        check(lib.save(SavedCommand(name: "Мой", text: "echo 1", hotkey: "m")) == nil && lib.commands.count == n + 1)
        check(lib.save(SavedCommand(name: "Другой", text: "echo 2", hotkey: "M")) != nil, "клавиша занята")
        check(lib.save(SavedCommand(name: "", text: "x")) != nil)
        let mine = lib.commands.first { $0.name == "Мой" }!
        let copy = lib.duplicate(mine.id)!
        check(copy.name == "Мой (копия)" && copy.hotkey == nil && lib.commands.count == n + 2)
        lib.toggleFavorite(mine.id)
        check(lib.command(mine.id)?.favorite == true)
        let data = try lib.exportData(ids: [mine.id])
        let imported = try lib.importData(data)
        check(imported == 1 && lib.commands.contains { $0.name == "Мой (2)" })
        let lib2 = CommandLibrary(commandsStore: cs, runsStore: rs)
        check(lib2.commands.count == lib.commands.count && lib2.command(mine.id)?.favorite == true, "после перезапуска данные на месте")
        lib.delete(mine.id)
        check(lib.command(mine.id) == nil)
        let prepared = try lib.prepared(SavedCommand(name: "p", text: "ping {{h}}", params: [CommandParam(name: "h", defaultValue: "a b")]), values: [:])
        check(prepared == "ping 'a b'")
        check(CommandLibrary.terminalText("ls", sudo: false) == "ls")
        let wrapped = CommandLibrary.terminalText("echo $HOME", sudo: true)
        check(wrapped == "sudo sh -c 'echo $HOME'", wrapped)
        do { _ = try lib.run(SavedCommand(name: "x", text: "ls"), serverID: UUID(), values: [:]); check(false) } catch { check(error is AdminError) }
    }

    await test("Центр уведомлений: режим тишины, сервер, дедупликация, журнал, непрочитанные") {
        let dir = tempURL("nc").deletingLastPathComponent()
        let notifier = FakeNotifier()
        @MainActor func make() -> NotificationCenterStore {
            NotificationCenterStore(notifier: notifier, settingsStore: JSONFileStore(url: dir.appendingPathComponent("s.json")), logStore: JSONFileStore(url: dir.appendingPathComponent("l.json")))
        }
        let store = make()
        let a = UUID(), b = UUID()
        check(store.post(.serviceFailed, serverID: a, serverName: "А", title: "Ошибка", body: "nginx"))
        check(notifier.delivered.count == 1 && notifier.delivered[0].1 == false && store.unreadCount == 1, "окно macOS без своего звука: играет приложение")
        let dupFirst = store.post(.serverDisconnected, serverID: a, serverName: "А", title: "D", body: "", dedupeKey: "d", minInterval: 60)
        let dupSecond = store.post(.serverDisconnected, serverID: a, serverName: "А", title: "D", body: "", dedupeKey: "d", minInterval: 60)
        check(dupFirst && !dupSecond, "повтор в течение минуты подавлен")
        store.settings.setRule(.serviceFailed, NotificationRule(enabled: false))
        check(!store.post(.serviceFailed, serverID: a, serverName: "А", title: "x", body: "x"), "отключённый тип")
        store.settings.serverIDs = [b]
        check(!store.post(.transferFinished, serverID: a, serverName: "А", title: "x", body: "x"), "сервер не выбран")
        store.settings.serverIDs = nil
        store.settings.quiet.manual = true
        let before = notifier.delivered.count
        check(store.post(.transferFinished, serverID: a, serverName: "А", title: "тихо", body: "x"))
        check(notifier.delivered.count == before && store.log.last?.silent == true, "режим тишины: в журнале, без окна")
        store.settings.quiet.manual = false
        store.settings.systemNotifications = false
        check(store.post(.transferFinished, serverID: a, serverName: "А", title: "без системных", body: "x"))
        check(notifier.delivered.count == before && store.log.last?.silent == true)
        store.settings.systemNotifications = true
        store.markAllRead()
        check(store.unreadCount == 0)
        let again = make()
        check(again.log.count == store.log.count && !again.settings.rule(.serviceFailed).enabled, "после перезапуска данные на месте")
        again.settings.setRule(.serviceFailed, NotificationRule())
        let w = WatchSample(cpuPercent: nil, memoryPercent: nil, disks: [.init(mount: "/", freePercent: 3)], cpuTemperature: nil, gpuTemperature: nil, failedUnits: [], systemdAvailable: false, tasks: [:])
        let n0 = again.log.count
        again.ingest(w, serverID: a, serverName: "А")
        again.ingest(w, serverID: a, serverName: "А")
        check(again.log.count == n0 + 1 && again.log.last?.kind == .diskLow, "диск: одно уведомление при непрерывном превышении")
        again.clear()
        check(again.log.isEmpty)
    }

    await test("Редактор: сохранение на настоящем sftp-server — конфликт, резервная копия, права и inode сохраняются") {
        let server = "/usr/libexec/sftp-server"
        guard FileManager.default.isExecutableFile(atPath: server) else { return }
        let fm = FileManager.default
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let raw = tempURL("cfg").deletingLastPathComponent()
        let root = realpath(raw.path, &buf) != nil ? String(cString: buf) : raw.path
        defer { try? fm.removeItem(atPath: root) }
        let home = root + "/home"
        try fm.createDirectory(atPath: home, withIntermediateDirectories: true)
        let file = root + "/конфиг сервера.conf"
        try "worker_processes 1;\n# привет\n".write(toFile: file, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file)
        let inode0 = (try fm.attributesOfItem(atPath: file))[.systemFileNumber] as? Int
        let holder = ClientHolder()
        let svc = ConfigFileService(client: {
            if let c = holder.client, c.isConnected { return c }
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = home
            let c = try await SFTPClient.connect(executable: server, arguments: [], environment: env)
            holder.client = c
            return c
        }, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        defer { holder.client?.close() }

        let snap = try await svc.load(path: file)
        check(snap.text == "worker_processes 1;\n# привет\n" && snap.mode == 0o640 && !snap.elevated)
        let res = try await svc.save(snap, newText: "worker_processes 4;\n# привет\nновые строки\n")
        try check(try String(contentsOfFile: file, encoding: .utf8) == "worker_processes 4;\n# привет\nновые строки\n", "новая версия записана")
        let a = try fm.attributesOfItem(atPath: file)
        check((a[.posixPermissions] as? Int) == 0o640 && (a[.systemFileNumber] as? Int) == inode0, "права и inode сохранены (запись на месте)")
        let backup = res.backupPath ?? ""
        let backupText = try? String(contentsOfFile: backup, encoding: .utf8)
        check(backup.contains("/.local/share/nexus-config-backups/") && backupText == "worker_processes 1;\n# привет\n", "резервная копия — прежняя версия: \(backup)")
        try check(res.snapshot.sha256 == ConfigHash.sha256(try Data(contentsOf: URL(fileURLWithPath: file))))

        try "изменено другим\n".write(toFile: file, atomically: false, encoding: .utf8)
        do { _ = try await svc.save(res.snapshot, newText: "моя версия\n"); check(false, "ожидался конфликт") } catch { check((error as? ConfigError) == .conflict, "\(error)") }
        try check(try String(contentsOfFile: file, encoding: .utf8) == "изменено другим\n", "чужие правки не затёрты")
        let forced = try await svc.save(res.snapshot, newText: "моя версия\n", force: true)
        let forcedBackup = try? String(contentsOfFile: forced.backupPath ?? "", encoding: .utf8)
        try check(try String(contentsOfFile: file, encoding: .utf8) == "моя версия\n" && forcedBackup == "изменено другим\n", "принудительная запись сохраняет чужую версию в копии")

        let locked = root + "/закрытый.conf"
        try "секрет".write(toFile: locked, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: locked)
        defer { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked) }
        if getuid() != 0 {
            do { _ = try await svc.load(path: locked); check(false) } catch { check((error as? ConfigError) == .needsElevation(locked), "\(error)") }
        }
        let bin = root + "/bin.dat"
        try Data([1, 2, 0, 3]).write(to: URL(fileURLWithPath: bin))
        do { _ = try await svc.load(path: bin); check(false) } catch { check((error as? ConfigError) == .binary) }
        do { _ = try await svc.load(path: root); check(false) } catch { check((error as? ConfigError) == .notRegular) }
        let big = root + "/big.txt"
        fm.createFile(atPath: big, contents: Data(repeating: 65, count: Int(ConfigFileService.maxSize) + 1))
        do { _ = try await svc.load(path: big); check(false) } catch { if case ConfigError.tooLarge = error { check(true) } else { check(false, "\(error)") } }
    }

    await test("Редактор: режим sudo — чтение и сохранение с проверкой версии и резервной копией") {
        let fx = try AdminFixture()
        defer { fx.cleanup() }
        try fx.installTools()
        let target = fx.root.appendingPathComponent("etc/защищённый файл.conf").path
        try fx.write("etc/защищённый файл.conf", "порт = 22\n")
        let admin = AdminRunner(executor: LocalShellExecutor(env: fx.env))
        let read = try await admin.runPrivileged(ConfigFileService.elevatedReadScript(path: target)!)
        let snap = try ConfigFileService.parseElevatedRead(stdout: read.stdout, path: target)
        check(snap.text == "порт = 22\n" && snap.elevated && snap.sha256 == ConfigHash.sha256("порт = 22\n"), "\(read.stderr)")
        let newText = "порт = 2222\n# 'кавычки' и $(не выполняется) `тоже`\n"
        let script = ConfigFileService.elevatedSaveScript(base: snap, newText: newText, force: false, stamp: "20260101-000000")!
        let out = try await admin.runPrivileged(script)
        check(out.ok && out.stdout.contains("BACKUP="), "\(out)")
        try check(try String(contentsOfFile: target, encoding: .utf8) == newText)
        try check(try String(contentsOfFile: target + ".nexus-bak-20260101-000000", encoding: .utf8) == "порт = 22\n", "резервная копия рядом с файлом")
        try "чужое\n".write(toFile: target, atomically: false, encoding: .utf8)
        let stale = try await admin.runPrivileged(script)
        check(stale.exitCode == 3 && stale.stderr.contains("NEXUS_CONFLICT"), "\(stale)")
        try check(try String(contentsOfFile: target, encoding: .utf8) == "чужое\n", "при конфликте файл не тронут")
        let forced = ConfigFileService.elevatedSaveScript(base: snap, newText: "насильно\n", force: true, stamp: "20260101-000001")!
        let fo = try await admin.runPrivileged(forced)
        try check(fo.ok && (try String(contentsOfFile: target + ".nexus-bak-20260101-000001", encoding: .utf8)) == "чужое\n")
        check(ConfigFileService.elevatedSaveScript(base: snap, newText: String(repeating: "a", count: Int(ConfigFileService.maxElevatedSize) + 1), force: false, stamp: "x") == nil, "слишком большой файл не отправляется через sudo")
        let rel = ConfigSnapshot(path: "relative", text: "", sha256: "", size: 0, modified: nil, mode: nil, elevated: true)
        check(ConfigFileService.elevatedSaveScript(base: rel, newText: "", force: false, stamp: "x") == nil)
        let oddName = "it's a \"file\".conf"
        try fx.write("etc/\(oddName)", "x\n")
        let odd = fx.root.appendingPathComponent("etc/\(oddName)").path
        let r2 = try await admin.runPrivileged(ConfigFileService.elevatedReadScript(path: odd)!)
        try check(try ConfigFileService.parseElevatedRead(stdout: r2.stdout, path: odd).text == "x\n", "путь с кавычками")
        do { _ = try ConfigFileService.parseElevatedRead(stdout: "мусор", path: odd); check(false) } catch { check(error is ConfigError) }
    }

    await test("GPU: загрузка берётся из подробного отчёта, если табличный запрос дал [N/A]") {
        let nv = """
        @@begin
        @@nvidia
        0, NVIDIA GeForce RTX 4090, [N/A], 1024, 24564, 41, 55.20, 450.00, 1800, 10501
        1, Tesla T4, 63, 2048, 15360, 52, 30.00, 70.00, 900, 5001
        @@nvidia_rc 0
        @@nvidia_q
        0|    Gpu                               : 37 %
        @@end
        """
        let r = MetricsParser.parseSample(nv)
        let gpus = r.gpus ?? []
        check(gpus.count == 2 && gpus[0].utilization == 37 && gpus[1].utilization == 63, "\(gpus.map(\.utilization))")
        // Недоступная загрузка остаётся nil (интерфейс покажет пояснение), а не 0.
        let none = nv.replacingOccurrences(of: "0|    Gpu                               : 37 %", with: "0|    Gpu                               : N/A")
        check(MetricsParser.parseSample(none).gpus?.first?.utilization == nil)
        check(MetricsScript.sampleScript().contains("nvidia-smi -q -d UTILIZATION"), "скрипт содержит запасной запрос")
        // Запасной запрос выполняется настоящим скриптом: поддельный nvidia-smi отдаёт [N/A] в таблице и 41 % в отчёте.
        let fx = try AdminFixture()
        defer { fx.cleanup() }
        try fx.write("bin/nvidia-smi", """
        #!/bin/sh
        case "$*" in
          *--query-gpu=index,name*) echo "0, Fake GPU, [N/A], 100, 1000, 40, 10.00, 100.00, 500, 500";;
          *--query-gpu=index*) echo 0;;
          *"-q -d UTILIZATION"*) printf "GPU 0000\\n    Utilization\\n        Gpu                    : 41 %%\\n";;
        esac

        """, executable: true)
        let out = try await AdminRunner(executor: LocalShellExecutor(env: fx.env)).run(MetricsScript.sampleScript(), timeout: 20)
        check(MetricsParser.parseSample(out.stdout).gpus?.first?.utilization == 41, "\(out.stdout) \(out.stderr)")
    }

    await test("Питание сервера: перезагрузка и выключение с отсрочкой и немедленно, отмена, запасные команды") {
        let fx = try AdminFixture()
        defer { fx.cleanup() }
        try fx.write("bin/shutdown", "#!/bin/sh\necho \"shutdown $*\" >> \"$FAKE_STATE/power.log\"\n", executable: true)
        let admin = AdminRunner(executor: LocalShellExecutor(env: fx.env), assumeRoot: true)
        _ = try await admin.runPrivileged(PowerScript.run(.reboot, immediate: false))
        _ = try await admin.runPrivileged(PowerScript.run(.shutdown, immediate: false))
        _ = try await admin.runPrivileged(PowerScript.run(.reboot, immediate: true))
        _ = try await admin.runPrivileged(PowerScript.run(.shutdown, immediate: true))
        _ = try await admin.runPrivileged(PowerScript.cancel)
        let log = fx.read("state/power.log").split(separator: "\n").map(String.init)
        check(log == ["shutdown -r +1 NEXUS", "shutdown -P +1 NEXUS", "shutdown -r now NEXUS", "shutdown -P now NEXUS", "shutdown -c NEXUS: отмена"], "\(log)")
        // Без shutdown используется systemctl, затем reboot/poweroff.
        try FileManager.default.removeItem(atPath: fx.root.appendingPathComponent("bin/shutdown").path)
        try fx.write("bin/systemctl", "#!/bin/sh\necho \"systemctl $*\" >> \"$FAKE_STATE/power.log\"\n", executable: true)
        // PATH без /sbin: настоящий /sbin/shutdown этого Mac не должен подхватиться.
        var env2 = fx.env
        env2["PATH"] = "\(fx.bin):/usr/bin:/bin"
        let admin2 = AdminRunner(executor: LocalShellExecutor(env: env2), assumeRoot: true)
        _ = try await admin2.runPrivileged(PowerScript.run(.shutdown, immediate: true))
        check(fx.read("state/power.log").contains("systemctl poweroff"))
        check(PowerAction.allCases.count == 2 && PowerScript.delayMinutes >= 1)
    }

    await test("Питание: ожидаемая потеря связи не вызывает уведомление «сервер отключился»") {
        let dir = tempURL("pw").deletingLastPathComponent()
        let n = FakeNotifier()
        let store = NotificationCenterStore(notifier: n, settingsStore: JSONFileStore(url: dir.appendingPathComponent("s.json")), logStore: JSONFileStore(url: dir.appendingPathComponent("l.json")))
        let servers = ServerStore(store: JSONFileStore(url: dir.appendingPathComponent("srv.json")))
        let prof = ServerProfile(name: "Логос", host: "127.0.0.1", username: "u")
        servers.add(prof)
        let mgr = ConnectionManager(servers: servers, secrets: InMemorySecretStore(), paths: SSHPaths(appKnownHosts: dir.appendingPathComponent("kh"), systemKnownHosts: nil, runDirectory: dir), askpassPath: nil, keychainService: "app.nexus.NEXUS.checks")
        let c = mgr.connection(for: prof.id)!
        store.expectLoss(serverID: prof.id, seconds: 600)
        store.connectionTransition(c, from: .connected, to: .failed("обрыв"))
        check(store.log.isEmpty, "при перезагрузке по команде тревоги нет")
        store.expectLoss(serverID: prof.id, seconds: 0)
        store.connectionTransition(c, from: .connected, to: .failed("обрыв"))
        check(store.log.last?.kind == .serverDisconnected, "неожиданный обрыв по-прежнему сообщается")
    }

    await test("Звуки: сигнал формируется, события выбирают свой звук, выключатель и тишина соблюдаются") {
        for s in AppSound.allCases {
            let pcm = s.samples()
            let peak = pcm.map { abs($0) }.max() ?? 0
            check(peak > 0.02 && peak < 1, "\(s): пик \(peak)")
            check(abs(pcm.last ?? 1) < 0.001, "\(s): без щелчка в конце")
            let wav = s.wav()
            check(wav.count == 44 + pcm.count * 2 && wav.starts(with: Array("RIFF".utf8)), "\(s): WAV")
            check(NSSound(data: wav) != nil, "\(s): macOS читает WAV")
        }
        let dir = tempURL("snd").deletingLastPathComponent()
        let store = NotificationCenterStore(notifier: FakeNotifier(), settingsStore: JSONFileStore(url: dir.appendingPathComponent("s.json")), logStore: JSONFileStore(url: dir.appendingPathComponent("l.json")))
        var played: [AppSound] = []
        store.playSound = { played.append($0) }
        var run = CommandRun(commandID: UUID(), commandName: "c", serverID: UUID(), serverName: "s", target: .background, command: "true")
        run.exitCode = 0; store.commandFinished(run)
        run.exitCode = 1; store.commandFinished(run)
        run.error = L10n.t("cmd.run.cancelled"); store.commandFinished(run)
        check(played == [.success, .error], "команда: \(played)")
        played = []
        store.post(.diskLow, serverID: nil, serverName: "s", title: "t", body: "b")
        check(played == [.alert], "уведомление: \(played)")
        played = []
        store.settings.quiet.manual = true
        store.chime(.success); store.post(.scenarioError, serverID: nil, serverName: "s", title: "t", body: "b")
        check(played.isEmpty, "режим тишины молчит")
        store.settings.quiet.manual = false
        check(store.clicksAllowed, "щелчки включены по умолчанию")
        store.settings.clicks = false
        check(!store.clicksAllowed, "щелчки выключаются отдельно")
        store.settings.clicks = nil; store.settings.sound = false
        check(!store.clicksAllowed, "общий выключатель глушит и щелчки")
        let old = try JSONDecoder().decode(NotificationSettings.self, from: Data(String(decoding: JSONEncoder().encode(NotificationSettings()), as: UTF8.self).utf8))
        check(old.clicks == nil, "настройки без поля читаются")
        store.chime(.success); store.post(.cpuHigh, serverID: nil, serverName: "s", title: "t", body: "b")
        check(played.isEmpty, "выключатель молчит")
    }

    await test("Стандартная библиотека: ~90 команд, корректные карточки, безопасные настройки, обновление без возврата удалённых") {
        let defaults = DefaultCommands.make()
        check(defaults.count >= 80, "команд: \(defaults.count)")
        let bad = defaults.filter { $0.validationError != nil }.map(\.name)
        check(bad.isEmpty, "некорректные карточки: \(bad)")
        check(Set(defaults.map(\.name)).count == defaults.count, "имена уникальны")
        check(Set(defaults.map(\.category)) == Set(CommandCategory.allCases).subtracting([.custom]), "все категории, кроме «Пользовательские», заполнены")
        check(DefaultCommands.legacyNames.allSatisfy { n in defaults.contains { $0.name == n } }, "команды первой версии сохранены")
        // Потенциально разрушительное требует подтверждения или sudo.
        for c in defaults where CommandSafety.isDangerous(c.text) { check(c.needsConfirmation) }
        for name in ["Обновить пакеты (apt)", "Очистка Docker", "Перезапустить контейнер", "Архив каталога в домашнюю папку"] {
            check(defaults.first { $0.name == name }?.needsConfirmation == true, name)
        }
        // Каждый параметр подставляется как одно слово: враждебное значение не размножает команду.
        for c in defaults where !c.params.isEmpty {
            let evil = Dictionary(uniqueKeysWithValues: c.params.map { ($0.name, "x'; touch /tmp/pwn; '") })
            let r = try CommandRender.render(c.text, values: evil)
            check(!r.contains("x'; touch"), "\(c.name): значение не экранировано")
        }
        // Синтаксис каждой команды разбирается оболочкой (sh -n) после подстановки значений по умолчанию.
        for c in defaults {
            let text = try CommandRender.render(c.text, values: CommandRender.values(for: c, overrides: [:]))
            let r = try await ProcessRunner.run(executable: "/bin/sh", arguments: ["-n", "-c", text], environment: ["PATH": "/usr/bin:/bin"], timeout: 10)
            check(r.exitCode == 0, "\(c.name): синтаксическая ошибка: \(r.stderr)")
        }
    }

    await test("Обновление библиотеки: новые стандартные команды добавляются один раз, удалённые не возвращаются") {
        let dir = tempURL("upg").deletingLastPathComponent()
        let cs = JSONFileStore<[SavedCommand]>(url: dir.appendingPathComponent("c.json")), rs = JSONFileStore<[CommandRun]>(url: dir.appendingPathComponent("r.json"))
        // Пользователь версии 1: старый набор, одну команду удалил, одну свою добавил.
        var old = DefaultCommands.make().filter { DefaultCommands.legacyNames.contains($0.name) && $0.name != "Память" }
        old.append(SavedCommand(name: "Моя команда", text: "echo мой"))
        try cs.save(old)
        let lib = CommandLibrary(commandsStore: cs, runsStore: rs)
        check(lib.commands.contains { $0.name == "Моя команда" } && !lib.commands.contains { $0.name == "Память" }, "удалённая команда не вернулась")
        check(lib.commands.count == DefaultCommands.make().count - 1 + 1, "добавлены новые стандартные: \(lib.commands.count)")
        check(lib.commands.contains { $0.name == "Состояние службы" })
        // Пользователь удалил новую команду — после перезапуска она не возвращается.
        let victim = lib.commands.first { $0.name == "Состояние службы" }!
        lib.delete(victim.id)
        let again = CommandLibrary(commandsStore: cs, runsStore: rs)
        check(!again.commands.contains { $0.name == "Состояние службы" } && again.commands.count == lib.commands.count)
        // Явное восстановление возвращает недостающие стандартные.
        again.restoreDefaults()
        check(again.commands.contains { $0.name == "Состояние службы" } && again.commands.contains { $0.name == "Память" })
    }
}
