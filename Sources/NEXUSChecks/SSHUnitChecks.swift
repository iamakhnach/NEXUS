import Foundation
import NEXUSKit

@MainActor
func runSSHUnitChecks() async {
    let id = UUID()
    let paths = SSHPaths(appKnownHosts: URL(fileURLWithPath: "/tmp/x y/known_hosts"),
                         systemKnownHosts: nil, runDirectory: URL(fileURLWithPath: "/tmp/nxc"))

    await test("Профиль: валидация полей") {
        check(ServerValidator.issues(host: "logos.example.com", port: 22, username: "root").isEmpty)
        check(ServerValidator.issues(host: "10.0.0.5", port: 2222, username: "dev_user-1").isEmpty)
        check(ServerValidator.issues(host: "[::1]", port: 22, username: "u").isEmpty)
        check(!ServerValidator.issues(host: "", port: 22, username: "root").isEmpty)
        check(!ServerValidator.issues(host: "-oProxyCommand=evil", port: 22, username: "root").isEmpty)
        check(!ServerValidator.issues(host: "a b", port: 22, username: "root").isEmpty)
        check(!ServerValidator.issues(host: "h", port: 0, username: "root").isEmpty)
        check(!ServerValidator.issues(host: "h", port: 70000, username: "root").isEmpty)
        check(!ServerValidator.issues(host: "h", port: 22, username: "-x").isEmpty)
        check(!ServerValidator.issues(host: "h", port: 22, username: "a;b").isEmpty)
    }

    await test("Профиль: старый JSON без новых полей читается") {
        let json = #"[{"id":"\#(id.uuidString)","name":"a","host":"h","username":"u"}]"#
        let url = tempURL("s.json")
        try json.write(to: url, atomically: true, encoding: .utf8)
        let list = try JSONFileStore<[ServerProfile]>(url: url).load()
        check(list?.first?.port == 22 && list?.first?.authMethod == .key && list?.first?.extraOptions == "")
    }

    await test("Профиль: даты сохраняются и читаются") {
        let url = tempURL("s.json")
        let store = JSONFileStore<[ServerProfile]>(url: url)
        let d = Date(timeIntervalSince1970: 1_700_000_000)
        try store.save([ServerProfile(name: "a", host: "h", username: "u", lastConnectedAt: d)])
        let back = try store.load()
        check(back?.first?.lastConnectedAt == d)
    }

    await test("SSH: допустимые и запрещённые дополнительные параметры") {
        check(!throwsError { try SSHArguments.validateExtraOptions(["ProxyJump=bastion.example.com", "Compression=yes"]) })
        check(throwsError { try SSHArguments.validateExtraOptions(["ProxyCommand=nc evil 1"]) })
        check(throwsError { try SSHArguments.validateExtraOptions(["LocalCommand=rm -rf ~"]) })
        check(throwsError { try SSHArguments.validateExtraOptions(["StrictHostKeyChecking=no"]) })
        check(throwsError { try SSHArguments.validateExtraOptions(["UserKnownHostsFile=/dev/null"]) })
        check(throwsError { try SSHArguments.validateExtraOptions(["ProxyJump=-oProxyCommand=x"]) })
        check(throwsError { try SSHArguments.validateExtraOptions(["Compression"]) })
    }

    await test("SSH: аргументы master — строгая проверка ключей и изоляция от ~/.ssh/config") {
        let e = SSHEndpoint(serverID: id, host: "h.example", port: 2200, username: "root",
                            authMethod: .key, keyPath: "/k/id", extraOptions: ["Compression=yes"])
        let a = SSHArguments.master(e, paths: paths, controlPath: "/tmp/c.sock")
        check(a.starts(with: ["-F", "/dev/null"]))
        check(a.contains("StrictHostKeyChecking=yes"))
        check(a.contains("ControlMaster=yes"))
        check(a.contains("IdentitiesOnly=yes") && a.contains("-i"))
        check(!a.contains { $0.lowercased().contains("stricthostkeychecking=no") })
        check(a.contains("UserKnownHostsFile=\"/tmp/x y/known_hosts\""), "путь с пробелом должен быть в кавычках")
        check(Array(a.suffix(5)) == ["-p", "2200", "-l", "root", "h.example"])
        // Пользовательские параметры идут раньше стандартных.
        check((a.firstIndex(of: "Compression=yes") ?? 999) < (a.firstIndex(of: "ControlMaster=yes") ?? 0))
    }

    await test("SSH: способы авторизации") {
        var e = SSHEndpoint(serverID: id, host: "h", username: "u", authMethod: .password)
        var a = SSHArguments.master(e, paths: paths, controlPath: "c")
        check(a.contains("PubkeyAuthentication=no") && a.contains("PreferredAuthentications=password,keyboard-interactive"))
        check(!a.contains("-i"))
        e.authMethod = .agent
        a = SSHArguments.master(e, paths: paths, controlPath: "c")
        check(!a.contains("IdentityAgent=none") && !a.contains("-i"))
    }

    await test("SSH: клиент поверх мастера не может открыть новое прямое соединение") {
        let e = SSHEndpoint(serverID: id, host: "h", username: "u")
        let a = SSHArguments.client(e, controlPath: "/c.sock", command: "uptime")
        check(a.contains("ProxyCommand=false") && a.contains("ControlMaster=no") && a.contains("BatchMode=yes"))
        check(a.last == "uptime")
    }

    await test("Host key: разбор строк, отпечаток и решение") {
        let text = """
        # 127.0.0.1:22 SSH-2.0-OpenSSH
        [h]:22 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        @revoked h ssh-rsa AAAA
        h ssh-rsa QUJD
        """
        let keys = HostKeyVerifier.parseKeyLines(text)
        check(keys.count == 2 && keys[0].type == "ssh-ed25519" && keys[1].type == "ssh-rsa")
        // SHA256 от «ABC» в формате OpenSSH
        check(HostKeyInfo(type: "ssh-rsa", base64: "QUJD").fingerprint == "SHA256:tdQEXD9Gb6kf4sxqvnkjKhpXzfEE96JucW4KHieJ33g")

        let a = HostKeyInfo(type: "ssh-ed25519", base64: "AAAA")
        let b = HostKeyInfo(type: "ssh-ed25519", base64: "BBBB")
        let r = HostKeyInfo(type: "ssh-rsa", base64: "CCCC")
        check(HostKeyVerifier.decide(scanned: [a], known: []) == .unknown([a]))
        check(HostKeyVerifier.decide(scanned: [a], known: [a]) == .trusted)
        check(HostKeyVerifier.decide(scanned: [a, r], known: [a]) == .trusted)
        check(HostKeyVerifier.decide(scanned: [b], known: [a]) == .changed(known: [a], scanned: [b]))
        check(HostKeyVerifier.decide(scanned: [b], known: [r]) == .unknown([b]), "другой тип ключа — не подмена")
        check(HostKeyVerifier.hostPattern(host: "h", port: 22) == "h")
        check(HostKeyVerifier.hostPattern(host: "h", port: 2222) == "[h]:2222")
    }

    await test("Keychain: запись, чтение, обновление, удаление") {
        let store = KeychainSecretStore(service: "app.nexus.NEXUS.checks")
        let acc = SecretAccount.password(UUID())
        let none = try store.get(account: acc)
        check(none == nil)
        try store.set("п@ssw0rd пробел", account: acc)
        let first = try store.get(account: acc)
        check(first == "п@ssw0rd пробел")
        try store.set("new", account: acc)
        let second = try store.get(account: acc)
        check(second == "new")
        try store.delete(account: acc)
        let gone = try store.get(account: acc)
        check(gone == nil)
        try store.delete(account: acc) // повторное удаление не ошибка
    }

    await test("Локализованы названия способов входа и цветовых меток") {
        for m in AuthMethod.allCases { check(!m.title.hasPrefix("auth."), m.rawValue) }
        for t in ColorTag.allCases { check(!t.title.hasPrefix("colortag."), t.rawValue) }
    }

    await test("Ошибки SSH локализованы") {
        let all: [SSHError] = [.timeout, .connectionRefused, .hostUnreachable, .dnsFailure, .authFailed,
            .passphraseWrong, .keyFileMissing("/k"), .keyFileInsecure("/k"), .hostKeyChanged, .hostKeyRejected,
            .hostKeyUnavailable, .tooManyAttempts, .notConnected, .commandTimeout, .connectionLost("x"),
            .failed("x"), .invalidProfile("x"), .launchFailed("x")]
        for e in all {
            let d = e.errorDescription ?? ""
            check(!d.isEmpty && !d.hasPrefix("ssh.error."), "\(e)")
        }
    }
}
