import Foundation
import AppKit
import NEXUSKit

/// Терминал на настоящем SSH-сервере (sshd на 127.0.0.1:2222): настоящий pty, настоящие оболочка и tput/stty.
@MainActor
func runTerminalIntegration(fixtureDir dir: String, graphicsOnly: Bool = false) async {
    print("\n— Терминал на настоящем SSH (127.0.0.1:2222) —")
    let me = NSUserName()
    let work = tempURL("w").deletingLastPathComponent()
    let runDir = FileManager.default.temporaryDirectory.appendingPathComponent("nxt", isDirectory: true)
    let paths = SSHPaths(appKnownHosts: work.appendingPathComponent("known_hosts"), systemKnownHosts: nil, runDirectory: runDir)
    let verifier = HostKeyVerifier(paths: paths)
    guard let keys = try? await verifier.scan(host: "127.0.0.1", port: 2222), !keys.isEmpty else {
        print("  ✗ sshd на 2222 недоступен"); failures += 1; total += 1; return
    }
    try? verifier.trust(keys, host: "127.0.0.1", port: 2222)

    let store = ServerStore(store: JSONFileStore(url: tempURL("servers.json")))
    let profile = ServerProfile(name: "локальный", host: "127.0.0.1", port: 2222, username: me, authMethod: .key, keyPath: "\(dir)/key_plain")
    store.add(profile)
    let manager = ConnectionManager(servers: store, secrets: InMemorySecretStore(), paths: paths, askpassPath: nil,
                                    keychainService: "app.nexus.NEXUS.checks")
    let conn = manager.connection(for: profile.id)!
    conn.connect()
    await checkA(await waitUntil(20) { conn.state == .connected }, "\(conn.state)")
    defer { conn.disconnect() }
    let palette = BuiltInThemes.graphite.terminalPalette
    let scratch = tempURL("t").deletingLastPathComponent()

    func makePane(_ command: String? = nil) -> TerminalPane {
        let p = TerminalPane(id: UUID(), host: conn, autoReconnect: true) { command }
        p.apply(palette: palette, prefs: TerminalPrefs())
        return p
    }
    func running(_ p: TerminalPane, _ secs: Double = 15) async -> Bool {
        p.start()
        return await waitUntil(secs) { p.state == .running }
    }
    func waitText(_ p: TerminalPane, _ needle: String, _ secs: Double = 12) async -> Bool {
        await waitUntil(secs) { p.allText().contains(needle) }
    }

    await checkTerminalGraphics(makePane(), label: "ssh",
                                outputDirectory: ProcessInfo.processInfo.environment["NEXUS_TEST_GRAPHICS_DIR"])

    if graphicsOnly { return }

    await test("Терминал: настоящий pty — оболочка запускается, кириллица, UTF-8 и 256 цветов") {
        let p = makePane()
        let ok = await running(p)
        check(ok, "\(p.state)")
        let prompt = await waitUntil(8) { !p.allText().isEmpty }
        check(prompt, "приглашение оболочки получено")
        p.send(text: "echo $((6*7))привет-мир\n")
        await checkA(await waitText(p, "42привет-мир"), "кириллица туда и обратно")
        p.send(text: "tput colors; echo TERM=$TERM\n")
        await checkA(await waitText(p, "TERM=xterm-256color"), "TERM передан")
        check(p.allText().contains("256"), "терминал сообщает 256 цветов")
        p.send(text: "printf '\\033[31mкрасный\\033[0m|\\xe2\\x9c\\x93|\\xf0\\x9f\\x98\\x80\\n'\n")
        await checkA(await waitText(p, "красный|✓|😀"), "ANSI-цвет, символы Unicode и эмодзи отображаются как текст")
        p.close()
    }

    await test("Терминал: размер окна передаётся на сервер (SIGWINCH), Ctrl-C, большой вывод") {
        let p = makePane()
        p.view.frame = CGRect(x: 0, y: 0, width: 800, height: 500)
        _ = await running(p)
        _ = await waitUntil(8) { !p.allText().isEmpty }
        p.send(text: "stty size\n")
        try await Task.sleep(nanoseconds: 800_000_000)
        let w1 = p.view.getWindowSize()
        check(p.allText().contains("\(w1.ws_row) \(w1.ws_col)"), "stty size = \(w1.ws_row) \(w1.ws_col): \(p.allText().suffix(80))")
        p.view.setFrameSize(NSSize(width: 1100, height: 700))
        try await Task.sleep(nanoseconds: 800_000_000)
        let w2 = p.view.getWindowSize()
        check(w2.ws_col > w1.ws_col && w2.ws_row > w1.ws_row, "размер увеличился")
        p.send(text: "stty size\n")
        await checkA(await waitText(p, "\(w2.ws_row) \(w2.ws_col)"), "после изменения окна сервер знает новый размер \(w2.ws_row) \(w2.ws_col)")

        p.send(text: "sleep 100\n")
        try await Task.sleep(nanoseconds: 500_000_000)
        p.send(text: "\u{03}")
        try await Task.sleep(nanoseconds: 300_000_000)
        p.send(text: "echo после-$((1+1))\n")
        await checkA(await waitText(p, "после-2", 5), "Ctrl-C прервал sleep, оболочка отвечает")

        p.send(text: "seq 1 30000; echo КОНЕЦ-$((1+2))\n")
        await checkA(await waitText(p, "КОНЕЦ-3", 25), "30 000 строк вывода не вешают терминал")
        check(p.allText().contains("30000"))
        p.close()
    }

    await test("Терминал: код выхода — штатный выход не вызывает переподключения") {
        let p = makePane()
        _ = await running(p)
        _ = await waitUntil(8) { !p.allText().isEmpty }
        p.send(text: "exit 7\n")
        await checkA(await waitUntil(10) { if case .ended = p.state { return true } else { return false } }, "\(p.state)")
        if case .ended(let reason) = p.state { check(reason.contains("7"), reason) }
        try await Task.sleep(nanoseconds: 3_500_000_000)
        if case .ended = p.state {} else { check(false, "после exit сеанс не должен перезапускаться: \(p.state)") }
        check(p.allText().contains("[NEXUS]"), "причина показана в терминале")
        // Ручное переподключение возвращает рабочую оболочку.
        p.reconnect()
        await checkA(await waitUntil(15) { p.state == .running }, "\(p.state)")
        _ = await waitUntil(8) { p.allText().components(separatedBy: "Подключение…").count > 1 }
        p.send(text: "echo вернулся-$((3+3))\n")
        await checkA(await waitText(p, "вернулся-6"))
        p.close()
    }

    await test("Терминал: панели независимы — отдельные оболочки, закрытие одной не трогает другую") {
        let a = makePane(), b = makePane()
        let ra = await running(a), rb = await running(b)
        check(ra && rb)
        _ = await waitUntil(8) { !a.allText().isEmpty && !b.allText().isEmpty }
        a.send(text: "echo PID=$$\n"); b.send(text: "echo PID=$$\n")
        await checkA(await waitUntil(8) { a.allText().contains("PID=") && b.allText().components(separatedBy: "PID=").count > 2 || b.allText().contains("PID=") })
        @MainActor func pid(_ p: TerminalPane) -> String? {
            p.allText().components(separatedBy: "\n").compactMap { l -> String? in
                guard let r = l.range(of: "PID=") else { return nil }
                let v = l[r.upperBound...].trimmingCharacters(in: .whitespaces)
                return Int(v) != nil ? v : nil
            }.last
        }
        check(pid(a) != nil && pid(b) != nil && pid(a) != pid(b), "разные процессы оболочки: \(pid(a) ?? "-") и \(pid(b) ?? "-")")
        a.close()
        try await Task.sleep(nanoseconds: 500_000_000)
        b.send(text: "echo живая-$((5+5))\n")
        await checkA(await waitText(b, "живая-10"), "вторая панель продолжает работать")
        b.close()
    }

    await test("Терминал: удалённая команда при открытии вкладки (для «открыть терминал с PID»)") {
        let ws = TerminalWorkspace(store: JSONFileStore(url: tempURL("terminal.json")),
                                   hostProvider: { _ in conn }, palette: { palette })
        let t = ws.openTab(server: profile.id, title: "команда", command: "echo cmd-$((4*5)); exit 3")
        let pane = ws.pane(ws.tab(t)!.focusedPane, tab: t)!
        await checkA(await waitUntil(15) { if case .ended = pane.state { return true } else { return false } }, "\(pane.state)")
        check(pane.allText().contains("cmd-20") && ws.tab(t)?.customTitle == true)
        check(ws.runningCount(server: profile.id) == 0)
        // Обычная вкладка: сеанс запускается сам и считается живым.
        let t2 = ws.openTab(server: profile.id)
        await checkA(await waitUntil(15) { ws.runningCount(server: profile.id) == 1 })
        // Разделение запускает второй независимый сеанс.
        _ = ws.split(tab: t2, axis: .horizontal)
        await checkA(await waitUntil(15) { ws.runningCount(server: profile.id) == 2 }, "два сеанса")
        ws.closePane(tab: t2, pane: ws.tab(t2)!.focusedPane)
        check(ws.runningCount(server: profile.id) == 1 && ws.tab(t2)?.layout.count == 1)
        ws.shutdown()
        check(ws.runningCount(server: profile.id) == 0, "выход из приложения завершает все сеансы")
    }

    await test("Терминал: обрыв главного соединения — переподключение без потери истории и без повторной отправки команд") {
        let marker = scratch.appendingPathComponent("marker-\(UUID().uuidString)").path
        let p = makePane()
        _ = await running(p)
        _ = await waitUntil(8) { !p.allText().isEmpty }
        p.send(text: "echo до-обрыва-$((8*8)); echo once >> \(marker)\n")
        await checkA(await waitText(p, "до-обрыва-64"))
        let before = p.allText().count

        // Обрыв: убиваем главное соединение (как падение сети).
        _ = try await ProcessRunner.run(executable: "/usr/bin/pkill", arguments: ["-f", "ControlPath=\(paths.controlPath(for: profile.id))"], timeout: 5)
        await checkA(await waitUntil(10) { if case .reconnecting = p.state { return true } else { return false } }, "ожидали переподключение: \(p.state)")
        check(p.allText().contains("Соединение потеряно"), "причина показана в терминале, старый вывод на месте")
        check(p.allText().contains("до-обрыва-64"), "история не удалена")
        await checkA(await waitUntil(40) { p.state == .running }, "после обрыва: \(p.state), соединение: \(conn.state)")
        _ = await waitUntil(10) { p.allText().components(separatedBy: "Подключение…").count > 1 }
        p.send(text: "echo после-обрыва-$((9*9))\n")
        await checkA(await waitText(p, "после-обрыва-81", 15), "новая оболочка работает")
        check(p.allText().contains("до-обрыва-64") && p.allText().count > before, "прежнее содержимое сохранено")
        let lines = (try? String(contentsOfFile: marker, encoding: .utf8))?.split(separator: "\n").count ?? -1
        check(lines == 1, "команда из прошлой сессии не повторялась: строк в файле \(lines)")
        try? FileManager.default.removeItem(atPath: marker)
        p.close()
    }

    await test("Терминал: пока соединение недоступно, панель ждёт, а не падает; отмена закрывает без процессов") {
        conn.disconnect()
        check(conn.state == .disconnected)
        let p = makePane()
        p.start()
        await checkA(await waitUntil(5) { p.state == .waiting }, "\(p.state)")
        conn.connect()
        await checkA(await waitUntil(25) { conn.state == .connected && p.state == .running }, "соединение \(conn.state), панель \(p.state)")
        p.close()
        if case .ended = p.state {} else { check(false, "\(p.state)") }

        let q = makePane()
        conn.disconnect()
        q.start()
        _ = await waitUntil(5) { q.state == .waiting }
        q.close()
        conn.connect()
        await checkA(await waitUntil(25) { conn.state == .connected })
        try await Task.sleep(nanoseconds: 1_500_000_000)
        if case .ended = q.state {} else { check(false, "закрытая в ожидании панель не должна запуститься: \(q.state)") }
    }

    let tmux = (try? await ProcessRunner.run(executable: "/bin/sh", arguments: ["-c", "command -v tmux"], timeout: 5))?.exitCode == 0
    if tmux {
        await test("Терминал: устойчивый сеанс tmux — после переподключения тот же сеанс") {
            let id = UUID()
            let cmd = TmuxSession.command(for: id)
            let p = TerminalPane(id: id, host: conn, autoReconnect: true) { cmd }
            p.apply(palette: palette, prefs: TerminalPrefs())
            _ = await running(p)
            _ = await waitUntil(8) { !p.allText().isEmpty }
            p.send(text: "echo tmux-$((7*7)); sleep 300 &\n")
            await checkA(await waitText(p, "tmux-49"))
            p.close()
            let again = TerminalPane(id: id, host: conn, autoReconnect: true) { cmd }
            again.apply(palette: palette, prefs: TerminalPrefs())
            _ = await running(again)
            await checkA(await waitText(again, "tmux-49", 10), "прежний вывод на месте: сеанс сохранился")
            _ = try? await ProcessRunner.run(executable: "/bin/sh", arguments: ["-c", "tmux kill-session -t \(TmuxSession.name(for: id))"], timeout: 5)
            again.close()
        }
    } else {
        print("  (tmux на этой машине нет: проверка устойчивого сеанса пропущена; формат команды проверен отдельно)")
    }

    conn.disconnect()
    try? await Task.sleep(nanoseconds: 1_500_000_000)
}
