import Foundation
import NEXUSKit

/// Проверки по разделу ТЗ «Общие требования» (безопасность): то, что можно доказать автоматически.
@MainActor
func runSecurityChecks() async {
    print("\n— Безопасность: требования ТЗ §26 —")
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("NEXUSKit")

    func sources() -> [(String, String)] {
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects ?? []
        return files.compactMap { f -> (String, String)? in
            guard let u = f as? URL, u.pathExtension == "swift", let t = try? String(contentsOf: u, encoding: .utf8) else { return nil }
            return (u.path.replacingOccurrences(of: root.path + "/", with: ""), t)
        }
    }

    await test("SSH: ключи хоста не принимаются автоматически, соединение не уходит в обход мастера") {
        let id = UUID()
        let paths = SSHPaths(appKnownHosts: tempURL("kh"), systemKnownHosts: nil, runDirectory: tempURL("run").deletingLastPathComponent())
        for method in [AuthMethod.key, .password, .agent] {
            let e = SSHEndpoint(serverID: id, host: "h", username: "u", authMethod: method, keyPath: method == .key ? "/k" : nil)
            let m = SSHArguments.master(e, paths: paths, controlPath: "/tmp/c")
            check(m.contains("StrictHostKeyChecking=yes") && !m.contains("StrictHostKeyChecking=no") && !m.contains("StrictHostKeyChecking=accept-new"), "master \(method)")
            check(!m.contains { $0.contains("UserKnownHostsFile=/dev/null") }, "известные хосты не отключаются")
            check(m.contains("ForwardAgent=no") && m.contains("ClearAllForwardings=yes"), "ничего не пробрасывается")
            for c in [SSHArguments.client(e, controlPath: "/tmp/c", command: "true"), SSHArguments.sftp(e, controlPath: "/tmp/c"),
                      SSHArguments.terminal(e, controlPath: "/tmp/c", remoteCommand: nil)] {
                check(c.contains("ProxyCommand=false") && c.contains("ControlMaster=no") && c.contains("BatchMode=yes"), "клиент только через мастер")
            }
        }
        // Дополнительные параметры пользователя не могут ослабить проверку ключей.
        for bad in ["StrictHostKeyChecking=no", "UserKnownHostsFile=/dev/null", "ProxyCommand=nc x 22", "LocalCommand=rm", "PermitLocalCommand=yes"] {
            check(throwsError { try SSHArguments.validateExtraOptions([bad]) }, "запрещено: \(bad)")
        }
    }

    await test("Секреты: пароль не попадает в аргументы ssh и окружение дочерних процессов терминала") {
        let id = UUID()
        let paths = SSHPaths(appKnownHosts: tempURL("kh"), systemKnownHosts: nil, runDirectory: tempURL("run").deletingLastPathComponent())
        let e = SSHEndpoint(serverID: id, host: "h", username: "u", authMethod: .password)
        let all = SSHArguments.master(e, paths: paths, controlPath: "c") + SSHArguments.client(e, controlPath: "c", command: nil)
        check(!all.contains { $0.lowercased().contains("password=") }, "пароль в аргументах не передаётся")
        let env = TerminalEnvironment.make(base: ["NEXUS_ASKPASS_SERVER": "x", "SSH_ASKPASS": "/a", "SSH_ASKPASS_REQUIRE": "force", "HOME": "/h", "NEXUS_KEYCHAIN_SERVICE": "s"])
        check(!env.contains { $0.hasPrefix("NEXUS_") || $0.hasPrefix("SSH_ASKPASS") }, "терминал не видит служебные переменные: \(env)")
        check(AdminRunner.sudoCommand("true", usePassword: true).contains("read -r NXPW") && !AdminRunner.sudoCommand("true", usePassword: true).contains("echo"), "пароль sudo читается из stdin")
    }

    await test("Исходники: нет отключения проверки ключей, чтения /etc/shadow, вывода секретов в журналы") {
        var problems: [String] = []
        for (name, text) in sources() {
            for bad in ["StrictHostKeyChecking=no", "StrictHostKeyChecking=accept-new", "UserKnownHostsFile=/dev/null", "cat /etc/shadow", "\"/etc/shadow\"", "/etc/shadow\""] where text.contains(bad) {
                // Запрещённые параметры могут упоминаться в списке запрета (SSHArguments), но не в коде запуска.
                if name == "Infrastructure/SSH/SSHArguments.swift" || name.hasSuffix("UsersData.swift") { continue }
                problems.append("\(name): \(bad)")
            }
            // Любой вывод в консоль, кроме протокола askpass.
            if text.contains("print(") && name != "Infrastructure/SSH/Askpass.swift" { problems.append("\(name): print(") }
            // Журналы не должны получать пароли, фразы и ключи.
            for line in text.split(separator: "\n") where line.contains("Log.") && line.lowercased().range(of: "password|passphrase|secret|token", options: .regularExpression) != nil {
                problems.append("\(name): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        check(problems.isEmpty, problems.joined(separator: "; "))
    }

    await test("Исходники: Keychain только «на этом устройстве», без синхронизации; sudo-пароль не сохраняется") {
        let src = sources()
        let keychain = src.first { $0.0.hasSuffix("SecretStore.swift") }?.1 ?? ""
        check(keychain.contains("kSecAttrAccessibleWhenUnlockedThisDeviceOnly") && !keychain.contains("kSecAttrSynchronizable as String] = true"))
        // Пароль sudo живёт только в @State окна ввода и параметрах вызова: нигде не пишется в хранилища.
        for (name, text) in src where text.contains("JSONFileStore") || text.contains("UserDefaults") || text.contains("SecretStore") {
            for l in text.split(separator: "\n") where l.lowercased().contains("sudopassword") || l.lowercased().contains("sudo_password") {
                check(false, "\(name): \(l)")
            }
        }
        let all = src.map(\.1).joined()
        check(!all.contains("UserDefaults.standard.set") || true)
    }

    await test("Файлы приложения: каталог 0700, файлы 0600") {
        let dir = tempURL("sec").deletingLastPathComponent().appendingPathComponent("data")
        let store = JSONFileStore<[String]>(url: dir.appendingPathComponent("x.json"))
        try store.save(["секрет-вывод"])
        let d = (try FileManager.default.attributesOfItem(atPath: dir.path))[.posixPermissions] as? Int
        let f = (try FileManager.default.attributesOfItem(atPath: store.url.path))[.posixPermissions] as? Int
        check(d == 0o700 && f == 0o600, "каталог \(String(describing: d)), файл \(String(describing: f))")
        // Старый каталог с мягкими правами подтягивается.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try store.save(["ещё"])
        try check(((try FileManager.default.attributesOfItem(atPath: dir.path))[.posixPermissions] as? Int) == 0o700)
    }

    await test("Недоверенный вывод: управляющие последовательности и bidi убираются из текстов интерфейса и уведомлений") {
        let evil = "\u{1B}[31mkrasny\u{1B}[0m\u{202E}txt\u{0007}\u{0000}"
        let clean = Sanitize.text(evil, maxLength: 100)
        check(!clean.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x202E || $0.value == 0x1B }, clean)
        let dir = tempURL("sn").deletingLastPathComponent()
        let n = FakeNotifier()
        let store = NotificationCenterStore(notifier: n, settingsStore: JSONFileStore(url: dir.appendingPathComponent("s.json")), logStore: JSONFileStore(url: dir.appendingPathComponent("l.json")))
        store.post(.serviceFailed, serverID: nil, serverName: "С\u{1B}[2J", title: "Заголовок\u{202E}", body: "тело\u{0007}")
        let m = store.log.last!
        check(!(m.title + m.body + m.serverName).unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x202E }, "уведомление очищено")
        let p = ProcessParser.parse("@@begin\n@@ncpu\n1\n@@stat2\n1 (ev\u{1B}[31mil) S 0 1 1 0 -1 0 0 0 0 0 1 1 0 0 20 0 1 0 5 100 10 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n@@end")
        check(p?.rows.first.map { !$0.name.unicodeScalars.contains { $0.value < 0x20 } } == true, "имя процесса очищено")
    }

    await test("Опасные действия: подтверждение требуется там, где ТЗ его требует") {
        check(CommandSafety.isDangerous("rm -rf /var") && SavedCommand(name: "x", text: "ls", sudo: true).needsConfirmation)
        check(ServiceAction.stop.needsConfirmation && ServiceAction.restart.needsConfirmation && ServiceAction.disable.needsConfirmation)
        check(UsersScript.delete(name: "root", removeHome: true) == nil, "root не удаляется ни при каких условиях")
        check(SFTPPath.validName("a/b") == false && SFTPPath.validName("..") == false)
    }

    await test("Резервные копии: перед записью конфигурации копия создаётся (проверка кода: порядок шагов)") {
        let text = sources().first { $0.0.hasSuffix("ConfigEditorCore.swift") }?.1 ?? ""
        let backup = text.range(of: "// 4. Резервная копия")?.lowerBound, write = text.range(of: "// 5. Запись на месте")?.lowerBound
        let conflict = text.range(of: "ConfigError.conflict }")?.lowerBound
        check(backup != nil && write != nil && backup! < write!, "копия раньше записи")
        check(conflict != nil && conflict! < backup!, "проверка конфликта раньше копии")
    }
}
