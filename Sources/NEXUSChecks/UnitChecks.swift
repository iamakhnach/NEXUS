import Foundation
import SwiftUI
import NEXUSKit

@MainActor
func runUnitChecks() async {
    // MARK: Локализация и навигация

    await test("Локализация: все разделы и группы переведены") {
        for s in AppSection.allCases {
            check(s.title != "section.\(s.rawValue)" && !s.title.isEmpty, "нет перевода для \(s.rawValue)")
        }
        for g in NavGroup.allCases { check(g.title != "group.\(g.rawValue)") }
        for st in [ConnectionState.disconnected, .connecting, .connected, .failed("x")] {
            check(!st.title.hasPrefix("state."))
        }
        check(L10n.t("placeholder.planned", 3).contains("3"))
    }

    await test("Навигация: каждый раздел достижим") {
        let grouped = NavGroup.allCases.flatMap { $0.sections }
        check(Set(grouped + [.servers, .settings]) == Set(AppSection.allCases))
    }

    // MARK: Хранилище

    await test("JSONFileStore: запись, чтение, восстановление после повреждения") {
        let url = tempURL("x.json")
        let store = JSONFileStore<[Int]>(url: url)
        let first = try store.load()
        check(first == nil)
        try store.save([1, 2, 3])
        let second = try store.load()
        check(second == [1, 2, 3])
        try "не json".write(to: url, atomically: true, encoding: .utf8)
        check(store.loadOrNil() == nil)
        check(FileManager.default.fileExists(atPath: url.appendingPathExtension("corrupt").path))
    }

    await test("Askpass: выбор записи Keychain по тексту запроса ssh") {
        let id = UUID()
        check(Askpass.account(forPrompt: "Enter passphrase for key '/Users/x/.ssh/id_ed25519': ", serverID: id) == SecretAccount.passphrase(id))
        check(Askpass.account(forPrompt: "user@host's password: ", serverID: id) == SecretAccount.password(id))
        check(Askpass.account(forPrompt: "ENTER PASSPHRASE", serverID: id) == SecretAccount.passphrase(id))
    }

    // MARK: Состояние приложения

    await test("AppState: состояние переживает перезапуск") {
        let url = tempURL("state.json")
        let a = AppState(store: JSONFileStore(url: url))
        let id = UUID()
        a.selectedSection = .terminal
        a.sidebarWidth = 260
        a.sidebarCollapsed = true
        a.selectedServerID = id
        a.saveNow()
        let b = AppState(store: JSONFileStore(url: url))
        check(b.selectedSection == .terminal)
        check(b.sidebarWidth == 260)
        check(b.sidebarCollapsed)
        check(b.selectedServerID == id)
    }

    await test("AppState: ширина панели ограничена") {
        let a = AppState(store: JSONFileStore(url: tempURL()))
        a.sidebarWidth = 5000
        check(a.sidebarWidth == AppState.sidebarWidthRange.upperBound)
        a.sidebarWidth = 1
        check(a.sidebarWidth == AppState.sidebarWidthRange.lowerBound)
    }

    await test("AppState: старый файл с недостающими ключами читается") {
        let url = tempURL("state.json")
        try #"{"selectedSection":"files"}"#.write(to: url, atomically: true, encoding: .utf8)
        let a = AppState(store: JSONFileStore(url: url))
        check(a.selectedSection == .files)
        check(a.sidebarWidth == AppState.defaultSidebarWidth)
    }

    await test("AppState: сброс расположения") {
        let a = AppState(store: JSONFileStore(url: tempURL()))
        a.sidebarWidth = 300
        a.sidebarCollapsed = true
        a.resetLayout()
        check(a.sidebarWidth == AppState.defaultSidebarWidth && !a.sidebarCollapsed)
    }

    // MARK: Темы

    func makeThemes(_ url: URL? = nil) -> ThemeStore {
        ThemeStore(store: JSONFileStore(url: url ?? tempURL("themes.json")))
    }

    await test("Темы: семь корректных встроенных тем") {
        check(BuiltInThemes.all.count == 8)
        check(Set(BuiltInThemes.all.map { $0.id }).count == 8)
        for t in BuiltInThemes.all { check(!throwsError { try t.validate() }, t.name) }
    }

    await test("Темы: дублирование, правка, удаление, сохранение") {
        let url = tempURL("themes.json")
        let s = makeThemes(url)
        check(s.current.id == BuiltInThemes.graphite.id)
        var copy = s.duplicate(BuiltInThemes.cyberpunk)
        check(!copy.isBuiltIn && s.selectedID == copy.id)
        copy.accent = "#112233"
        s.update(copy)
        let reloaded = makeThemes(url)
        check(reloaded.current.accent == "#112233")
        reloaded.delete(id: copy.id)
        check(reloaded.selectedID == BuiltInThemes.graphite.id && reloaded.custom.isEmpty)
    }

    await test("Темы: встроенные нельзя изменить или удалить") {
        let s = makeThemes()
        var t = BuiltInThemes.light
        t.accent = "#000000"
        s.update(t)
        s.delete(id: t.id)
        check(s.all.first { $0.id == t.id }?.accent == BuiltInThemes.light.accent)
    }

    await test("Темы: экспорт и импорт") {
        let s = makeThemes()
        let file = tempURL("t.json")
        try s.export(id: BuiltInThemes.emerald.id, to: file)
        let imported = try s.importTheme(from: file)
        check(!imported.isBuiltIn && imported.id != BuiltInThemes.emerald.id)
        check(imported.accent == BuiltInThemes.emerald.accent)
    }

    await test("Темы: импорт отклоняет некорректные файлы") {
        let s = makeThemes()
        let file = tempURL("bad.json")
        var bad = BuiltInThemes.light
        bad.accent = "красный"
        try JSONEncoder().encode(bad).write(to: file)
        check(throwsError { try s.importTheme(from: file) })
        try "{}".write(to: file, atomically: true, encoding: .utf8)
        check(throwsError { try s.importTheme(from: file) })
        check(s.custom.isEmpty)
    }

    await test("Темы: HEX-преобразование") {
        check(Color(hex: "#5B8DEF").hexString == "#5B8DEF")
        check(Theme.isValidHex("#00ff7f"))
        check(!Theme.isValidHex("00ff7f"))
        check(!Theme.isValidHex("#GGGGGG"))
    }

    // MARK: Серверы

    await test("ServerStore: CRUD и сохранение") {
        let url = tempURL("servers.json")
        let s = ServerStore(store: JSONFileStore(url: url))
        var srv = ServerProfile(name: "logos", host: "10.0.0.5", username: "root")
        s.add(srv)
        srv.name = "logos-2"
        s.update(srv)
        let again = ServerStore(store: JSONFileStore(url: url))
        check(again.servers.map { $0.name } == ["logos-2"])
        check(again.server(id: srv.id) != nil)
        again.remove(id: srv.id)
        check(again.servers.isEmpty)
    }
}

