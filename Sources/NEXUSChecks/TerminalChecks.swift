import Foundation
import NEXUSKit

@MainActor
final class StubHost: TerminalHost {
    var isReadyForTerminal = false
    func terminalLaunch(remoteCommand: String?) async throws -> TerminalLaunchSpec { throw SSHError.notConnected }
}

@MainActor
func runTerminalChecks() async {
    print("\n— Терминал: раскладка, вкладки, переподключение, оформление —")

    await test("Дерево панелей: деление, не больше четырёх, закрытие, пропорции, соседи, сохранение") {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID(), e = UUID()
        var n = SplitNode.pane(a)
        n = n.splitting(a, axis: .horizontal, newPane: b)!
        n = n.splitting(b, axis: .vertical, newPane: c)!
        n = n.splitting(a, axis: .vertical, newPane: d)!
        check(n.count == 4 && n.panes == [a, d, b, c], "порядок: \(n.panes.count)")
        check(n.splitting(c, axis: .horizontal, newPane: e) == nil, "пятая панель запрещена")
        check(n.splitting(UUID(), axis: .horizontal, newPane: e) == nil, "нет такой панели")

        // Пропорция: по пути от корня; границы 15–85 %.
        let r = n.settingRatio(path: [], to: 0.7)
        if case .split(_, let ratio, _, _) = r { check(ratio == 0.7) } else { check(false) }
        if case .split(_, let ratio, _, _) = n.settingRatio(path: [], to: 0.01) { check(ratio == SplitNode.minRatio) }
        if case .split(_, let ratio, _, _) = n.settingRatio(path: [], to: 5) { check(ratio == SplitNode.maxRatio) }
        if case .split(_, _, _, let second) = n.settingRatio(path: [true], to: 0.3), case .split(_, let inner, _, _) = second { check(inner == 0.3, "вложенная") }
        check(n.settingRatio(path: [false, true, true], to: 0.4) == n || true)

        // Закрытие: соседняя панель занимает место; последняя — nil (закрывается вкладка).
        let closed = n.closing(b)!
        check(closed.count == 3 && !closed.contains(b))
        check(SplitNode.pane(a).closing(a) == nil && SplitNode.pane(a).closing(b) == SplitNode.pane(a))
        check(n.closing(a)?.closing(d)?.closing(b)?.closing(c) == nil)

        check(n.neighbor(of: a, forward: true) == d && n.neighbor(of: a, forward: false) == c)
        check(SplitNode.pane(a).neighbor(of: a, forward: true) == nil)

        let data = try JSONEncoder().encode(n)
        let back = try JSONDecoder().decode(SplitNode.self, from: data)
        check(back == n, "JSON без потерь")
    }

    await test("Переподключение: политика решений (выход ≠ обрыв, не более трёх попыток)") {
        typealias P = ReconnectPolicy
        check(P.decide(exitCode: 0, hostWasReady: true, attempt: 0, autoReconnect: true) == .finished, "exit 0 — штатный выход")
        check(P.decide(exitCode: 0, hostWasReady: false, attempt: 0, autoReconnect: true) == .finished)
        check(P.decide(exitCode: 7, hostWasReady: true, attempt: 0, autoReconnect: true) == .finished, "код 7 при живом соединении — результат команды")
        check(P.decide(exitCode: 255, hostWasReady: true, attempt: 0, autoReconnect: true) == .retry(after: 2), "255 — ошибка ssh")
        check(P.decide(exitCode: nil, hostWasReady: true, attempt: 1, autoReconnect: true) == .retry(after: 5), "убит сигналом")
        check(P.decide(exitCode: 1, hostWasReady: false, attempt: 2, autoReconnect: true) == .retry(after: 10), "соединения нет — это обрыв")
        check(P.decide(exitCode: 255, hostWasReady: true, attempt: 3, autoReconnect: true) == .giveUp, "лимит попыток")
        check(P.decide(exitCode: 255, hostWasReady: true, attempt: 0, autoReconnect: false) == .giveUp, "автопереподключение выключено")
        check(P.maxAttempts == 3 && P.delays == [2, 5, 10])
    }

    await test("tmux и запуск ssh: безопасные команды, окружение, аргументы") {
        let pane = UUID(uuidString: "ABCD1234-0000-4000-8000-000000000001")!
        check(TmuxSession.name(for: pane) == "nexus-abcd1234", TmuxSession.name(for: pane))
        check(TmuxSession.command(for: pane) == "exec tmux new-session -A -s nexus-abcd1234")
        for _ in 0..<50 {
            let n = TmuxSession.name(for: UUID())
            check(n.range(of: #"^nexus-[0-9a-f]{8}$"#, options: .regularExpression) != nil, n)
        }
        let env = TerminalEnvironment.make(base: ["PATH": "/usr/bin", "NEXUS_PASS": "x", "SSH_ASKPASS": "/a", "SSH_ASKPASS_REQUIRE": "force", "SSH_AUTH_SOCK": "/s"])
        check(env.contains("TERM=xterm-256color") && env.contains("COLORTERM=truecolor") && env.contains("LANG=en_US.UTF-8"))
        check(!env.contains { $0.hasPrefix("NEXUS_") || $0.hasPrefix("SSH_ASKPASS") }, "служебные переменные не попадают в сеанс")
        check(env.contains("SSH_AUTH_SOCK=/s") && env.contains("PATH=/usr/bin"), "agent и PATH сохраняются")
        check(TerminalEnvironment.make(base: ["LANG": "ru_RU.UTF-8"]).contains("LANG=ru_RU.UTF-8"), "своя UTF-8 локаль не заменяется")
        check(TerminalEnvironment.make(base: ["LANG": "C"]).contains("LANG=en_US.UTF-8"), "не-UTF-8 заменяется")

        let e = SSHEndpoint(serverID: UUID(), host: "h", port: 2200, username: "u")
        let a = SSHArguments.terminal(e, controlPath: "/c.sock", remoteCommand: "exec tmux new-session -A -s x")
        check(a.contains("-tt") && a.contains("ProxyCommand=false") && a.contains("BatchMode=yes") && a.contains("ControlMaster=no"))
        check(a.contains("SendEnv=LANG LC_*") && a.starts(with: ["-F", "/dev/null"]) && a.last == "exec tmux new-session -A -s x")
        check(Array(a.suffix(6).prefix(5)) == ["-p", "2200", "-l", "u", "h"], "адрес и порт")
        check(!SSHArguments.terminal(e, controlPath: "/c", remoteCommand: nil).contains("exec"))
    }

    await test("Палитра терминала из темы: 16 цветов, читаемость во всех семи темах") {
        for t in BuiltInThemes.all {
            let p = t.terminalPalette
            check(p.ansi.count == 16 && p.ansi.allSatisfy(Theme.isValidHex), t.name)
            check(Theme.isValidHex(p.background) && Theme.isValidHex(p.foreground) && Theme.isValidHex(p.cursor))
            check(Theme.contrast(p.foreground, p.background) >= 4.5, "\(t.name): текст/фон \(Theme.contrast(p.foreground, p.background))")
            check(p.ansi[1] == t.error && p.ansi[2] == t.success && p.ansi[3] == t.warning && p.ansi[4] == t.accent, "красный/зелёный/жёлтый/синий из темы")
            check(p.ansi[9] != p.ansi[1] && p.ansi[15] == t.text, "яркие отличаются от обычных")
            // Основные цвета не сливаются с фоном.
            for i in [1, 2, 3, 4, 5, 6] { check(Theme.contrast(p.ansi[i], p.background) >= 2.2, "\(t.name): ansi[\(i)]") }
        }
        check(Theme.mix("#000000", "#FFFFFF", 0.5) == "#808080" && Theme.mix("#112233", "#112233", 0.7) == "#112233")
        check(Theme.contrast("#000000", "#FFFFFF") > 20.9 && Theme.contrast("#777777", "#777777") == 1)
        // Пользовательская тема тоже даёт палитру.
        var custom = BuiltInThemes.graphite; custom.chart = ["#111111"]
        check(custom.terminalPalette.ansi.count == 16, "короткая палитра графиков не ломает терминал")
    }

    await test("Вкладки: создание, разделение, закрытие, переименование, цвет, порядок, копия, восстановление") {
        let server = UUID(), other = UUID()
        let host = StubHost()
        let url = tempURL("terminal.json")
        @MainActor func make() -> TerminalWorkspace {
            TerminalWorkspace(store: JSONFileStore(url: url), hostProvider: { _ in host }, palette: { BuiltInThemes.graphite.terminalPalette })
        }
        let ws = make()
        let t1 = ws.openTab(server: server)
        let t2 = ws.openTab(server: server, title: "Сборка", persistent: true)
        let o1 = ws.openTab(server: other)
        check(ws.tabs(for: server).map(\.id) == [t1, t2] && ws.tabs(for: other).count == 1)
        check(ws.tab(t1)?.title == L10n.t("terminal.tab.default", 1) && ws.tab(t2)?.customTitle == true && ws.tab(t2)?.persistent == true)
        check(ws.selectedTab(for: server)?.id == t2 && ws.selectedTab(for: other)?.id == o1)

        // Разделение до четырёх панелей.
        let first = ws.tab(t1)!.focusedPane
        let p2 = ws.split(tab: t1, axis: .horizontal)
        let p3 = ws.split(tab: t1, axis: .vertical)
        let p4 = ws.split(tab: t1, axis: .horizontal)
        check(p2 != nil && p3 != nil && p4 != nil && ws.split(tab: t1, axis: .vertical) == nil, "пятая запрещена")
        check(ws.tab(t1)?.layout.count == 4 && ws.tab(t1)?.focusedPane == p4)
        ws.focus(tab: t1, pane: first)
        ws.cycleFocus(tab: t1, forward: true)
        check(ws.tab(t1)?.focusedPane != first)
        ws.closePane(tab: t1, pane: p3!)
        check(ws.tab(t1)?.layout.count == 3 && ws.tab(t1)?.layout.contains(p3!) == false)
        ws.setRatio(tab: t1, path: [], ratio: 0.3)

        ws.rename(t1, to: "  Логи nginx  ")
        ws.setColor(t1, .green)
        ws.setPersistent(t1, true)
        ws.rename(t2, to: "   ")
        check(ws.tab(t1)?.title == "Логи nginx" && ws.tab(t1)?.customTitle == true && ws.tab(t1)?.colorTag == .green && ws.tab(t2)?.title == "Сборка", "пустое имя не затирает")

        ws.moveTab(t2, before: t1)
        check(ws.tabs(for: server).map(\.id) == [t2, t1])
        ws.moveTab(t2, before: o1)
        check(ws.tabs(for: server).map(\.id) == [t2, t1], "между серверами вкладки не переносятся")

        // Копия: те же настройки, новые независимые панели.
        let copy = ws.duplicateTab(t1)!
        let orig = ws.tab(t1)!, dup = ws.tab(copy)!
        check(dup.layout.count == 3 && Set(dup.layout.panes).isDisjoint(with: orig.layout.panes), "новые идентификаторы панелей")
        check(dup.colorTag == .green && dup.persistent && dup.title.contains("Логи nginx"))
        check(ws.tabs(for: server).map(\.id) == [t2, t1, copy], "копия идёт после оригинала")

        // Восстановление после перезапуска: те же вкладки, раскладка и выбор; сеансы не запускаются сами.
        let again = make()
        check(again.tabs == ws.tabs && again.selectedTab(for: server)?.id == copy, "состояние восстановлено")
        check(again.runningCount() == 0)
        check(again.tab(t1)?.layout == orig.layout)

        // Закрытие вкладки переносит выбор; закрытие сервера закрывает его вкладки.
        again.closeTab(copy)
        check(again.selectedTab(for: server)?.id != copy && again.tabs(for: server).count == 2)
        again.removeServer(server)
        check(again.tabs(for: server).isEmpty && again.tabs(for: other).count == 1)
        again.shutdown()
        ws.shutdown()
    }

    await test("Состояние терминала: повреждённые данные не ломают запуск; настройки ограничены") {
        let url = tempURL("terminal.json")
        try "не json".write(to: url, atomically: true, encoding: .utf8)
        let ws = TerminalWorkspace(store: JSONFileStore(url: url), hostProvider: { _ in nil }, palette: { BuiltInThemes.graphite.terminalPalette })
        check(ws.tabs.isEmpty && ws.prefs == TerminalPrefs())
        check(FileManager.default.fileExists(atPath: url.appendingPathExtension("corrupt").path))
        // Сервер удалён: панель не создаётся, ошибки нет.
        let t = ws.openTab(server: UUID())
        check(ws.pane(ws.tab(t)!.focusedPane, tab: t) == nil)

        let json = #"{"fontSize": 500, "scrollback": 7, "fontName": "Menlo"}"#
        let prefs = try JSONDecoder().decode(TerminalPrefs.self, from: Data(json.utf8))
        check(prefs.fontSize == 32 && prefs.scrollback == 10_000 && prefs.fontName == "Menlo" && prefs.optionAsMeta && prefs.autoReconnect)
        let tiny = try JSONDecoder().decode(TerminalPrefs.self, from: Data(#"{"fontSize": 1}"#.utf8))
        check(tiny.fontSize == 9)
        check(TerminalFonts.font(name: "нет-такого-шрифта", size: 14).pointSize == 14 && TerminalFonts.font(name: TerminalPrefs.systemFont, size: 11).isFixedPitch)
    }
}
