import Foundation
import NEXUSKit

/// Файловый менеджер на настоящем SSH: канал `ssh -s sftp` поверх главного соединения.
@MainActor
func runFilesIntegration(fixtureDir dir: String) async {
    print("\n— Файлы на настоящем SSH (127.0.0.1:2222, подсистема sftp) —")
    let me = NSUserName()
    let work = tempURL("w").deletingLastPathComponent()
    let runDir = FileManager.default.temporaryDirectory.appendingPathComponent("nxf", isDirectory: true)
    let paths = SSHPaths(appKnownHosts: work.appendingPathComponent("known_hosts"), systemKnownHosts: nil, runDirectory: runDir)
    let verifier = HostKeyVerifier(paths: paths)
    guard let keys = try? await verifier.scan(host: "127.0.0.1", port: 2222), !keys.isEmpty else {
        print("  ✗ sshd на 2222 недоступен"); failures += 1; total += 1; return
    }
    try? verifier.trust(keys, host: "127.0.0.1", port: 2222)
    let servers = ServerStore(store: JSONFileStore(url: tempURL("servers.json")))
    let profile = ServerProfile(name: "локальный", host: "127.0.0.1", port: 2222, username: me, authMethod: .key, keyPath: "\(dir)/key_plain")
    servers.add(profile)
    let manager = ConnectionManager(servers: servers, secrets: InMemorySecretStore(), paths: paths, askpassPath: nil,
                                    keychainService: "app.nexus.NEXUS.checks")
    let conn = manager.connection(for: profile.id)!
    conn.connect()
    await checkA(await waitUntil(20) { conn.state == .connected }, "\(conn.state)")

    let fm = FileManager.default
    var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
    let raw = tempURL("f").deletingLastPathComponent()
    let root = realpath(raw.path, &buf) != nil ? String(cString: buf) : raw.path
    try? fm.createDirectory(atPath: root + "/Сервер", withIntermediateDirectories: true)

    await test("Файлы поверх ssh: домашняя папка, навигация, история, создание, переименование, удаление") {
        let s = FilesStore(connection: conn)
        defer { s.shutdown() }
        await s.start()
        check(s.path == NSHomeDirectory() || !s.path.isEmpty, "домашняя папка: \(s.path)")
        check(s.error == nil, "\(String(describing: s.error))")
        s.navigate(to: root + "/Сервер")
        await checkA(await waitUntil(8) { s.path == root + "/Сервер" })
        s.createFolder(named: "Новая папка 1")
        await checkA(await waitUntil(8) { s.entries.contains { $0.name == "Новая папка 1" } })
        let e = s.entries.first { $0.name == "Новая папка 1" }!
        s.rename(e, to: "Переименована ё")
        await checkA(await waitUntil(8) { s.entries.map(\.name) == ["Переименована ё"] })
        check(s.canGoBack && !s.canGoForward)
        s.goBack()
        await checkA(await waitUntil(8) { s.path != root + "/Сервер" })
        check(s.canGoForward)
        s.goForward()
        await checkA(await waitUntil(8) { s.path == root + "/Сервер" })
        s.requestDelete(s.entries)
        check(s.deleteRequest?.count == 1)
        s.confirmDelete(s.deleteRequest!)
        await checkA(await waitUntil(8) { s.entries.isEmpty })
        check(!fm.fileExists(atPath: root + "/Сервер/Переименована ё"))
        s.navigate(to: root + "/нет-такой-папки")
        await checkA(await waitUntil(8) { s.error != nil })
        check(s.error?.contains("не найден") == true, "\(String(describing: s.error))")
    }

    await test("Файлы поверх ssh: загрузка, скачивание, копирование, перемещение, поиск, скрытые") {
        let s = FilesStore(connection: conn)
        defer { s.shutdown() }
        s.navigate(to: root + "/Сервер")
        await checkA(await waitUntil(8) { s.path == root + "/Сервер" })
        let local = tempURL("Мой файл №1.bin")
        let blob = Data((0..<2_500_000).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        try blob.write(to: local)
        s.upload([local])
        await checkA(await waitUntil(15) { s.queue.items.first?.state == .done }, "\(String(describing: s.queue.items.first?.state))")
        await checkA(await waitUntil(8) { s.entries.contains { $0.name == "Мой файл №1.bin" } })
        try check(try Data(contentsOf: URL(fileURLWithPath: root + "/Сервер/Мой файл №1.bin")) == blob, "данные дошли через ssh")

        // Повторная загрузка → конфликт, «оставить оба».
        s.upload([local])
        await checkA(await waitUntil(8) { s.conflict != nil })
        s.conflict?.apply(.keepBoth)
        await checkA(await waitUntil(15) { s.entries.contains { $0.name == "Мой файл №1 копия.bin" } })

        let dl = tempURL("d").deletingLastPathComponent()
        let item = s.entries.first { $0.name == "Мой файл №1.bin" }!
        s.download([item], to: dl)
        await checkA(await waitUntil(15) { s.queue.items.last?.state == .done })
        try check(try Data(contentsOf: dl.appendingPathComponent("Мой файл №1.bin")) == blob, "скачанное совпало")

        // Копировать / вставить в подпапку, вырезать / вставить, перемещение.
        s.createFolder(named: "Куда")
        await checkA(await waitUntil(8) { s.entries.contains { $0.name == "Куда" } })
        let dest = root + "/Сервер/Куда"
        s.selection = [item.path]
        s.copySelection(cut: false)
        s.paste(into: dest)
        await checkA(await waitUntil(15) { fm.fileExists(atPath: dest + "/Мой файл №1.bin") })
        check(fm.fileExists(atPath: item.path), "после копирования оригинал на месте")
        let other = s.entries.first { $0.name == "Мой файл №1 копия.bin" }!
        s.selection = [other.path]
        s.copySelection(cut: true)
        s.paste(into: dest)
        await checkA(await waitUntil(8) { fm.fileExists(atPath: dest + "/Мой файл №1 копия.bin") })
        check(!fm.fileExists(atPath: other.path), "после вырезания оригинала нет")
        check(s.clipboard == nil, "буфер очищен после вырезания")

        // Поиск во вложенных и скрытые.
        try Data("x".utf8).write(to: URL(fileURLWithPath: dest + "/.секрет"))
        s.refresh()
        await checkA(await waitUntil(8) { s.entries.contains { $0.name == "Куда" } })
        s.search("файл")
        await checkA(await waitUntil(10) { !s.searching && (s.searchResults?.count ?? 0) >= 3 })
        check(s.searchResults?.contains { $0.path == dest + "/Мой файл №1.bin" } == true, "нашлось во вложенной папке")
        s.clearSearch()
        s.navigate(to: dest)
        await checkA(await waitUntil(8) { s.path == dest })
        check(!s.visibleEntries.contains { $0.name == ".секрет" }, "скрытый файл не показан")
        s.showHidden = true
        check(s.visibleEntries.contains { $0.name == ".секрет" }, "скрытый файл показан")
        s.filter = "копия"
        check(s.visibleEntries.map(\.name) == ["Мой файл №1 копия.bin"], "фильтр по имени")
    }

    await test("Файлы поверх ssh: права и свойства, отмена главного соединения") {
        let s = FilesStore(connection: conn)
        defer { s.shutdown() }
        s.navigate(to: root + "/Сервер/Куда")
        await checkA(await waitUntil(8) { s.path == root + "/Сервер/Куда" })
        let e = s.entries.first { $0.name == "Мой файл №1.bin" }!
        s.applyPermissions(e, mode: 0o640)
        await checkA(await waitUntil(8) { ((try? fm.attributesOfItem(atPath: e.path))?[.posixPermissions] as? Int) == 0o640 })
        await checkA(await waitUntil(8) { s.entries.first { $0.name == e.name }?.attributes.mode == 0o640 })
        check(FileFormatProbe.permissions(0o100640) == "-rw-r-----")
        s.shutdown()
        check(!fm.fileExists(atPath: fm.temporaryDirectory.appendingPathComponent("nexus-files-\(conn.id.uuidString)").path))
    }

    conn.disconnect()
    _ = await waitUntil(5) { conn.state == .disconnected }
    try? fm.removeItem(atPath: root)
}

enum FileFormatProbe {
    static func permissions(_ p: UInt32) -> String { NEXUSKit.filePermissionString(SFTPAttributes(permissions: p)) }
}
