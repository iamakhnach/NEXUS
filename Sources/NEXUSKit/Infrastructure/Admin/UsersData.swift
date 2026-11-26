import Foundation

public struct UserAccount: Identifiable, Equatable, Sendable {
    public enum Status: String, Sendable { case active, locked, noPassword, unknown }
    public var name: String
    public var uid: Int
    public var gid: Int
    public var primaryGroup: String
    public var groups: [String]
    public var comment: String
    public var home: String
    public var shell: String
    public var status: Status
    public var id: String { name }

    /// Служебная запись: системный UID или оболочка, не допускающая вход.
    public var isSystem: Bool { uid < 1000 && uid != 0 || uid == 65534 }
    public var canLogin: Bool {
        let s = shell.split(separator: "/").last.map(String.init) ?? shell
        return !(s == "nologin" || s == "false" || s == "sync" || s == "shutdown" || s == "halt" || shell.isEmpty)
    }
}

public struct GroupInfo: Identifiable, Equatable, Sendable {
    public var name: String
    public var gid: Int
    public var members: [String]
    public var id: String { name }
}

public struct UsersListing: Equatable, Sendable {
    public var users: [UserAccount]
    public var groups: [GroupInfo]
    public var shells: [String]
    public var statusKnown: Bool
}

/// Приложение читает только /etc/passwd, /etc/group и /etc/shells. Файлы с паролями (/etc/shadow) не открываются никогда.
public enum UsersScript {
    public static func list() -> String {
        #"""
        LC_ALL=C; export LC_ALL
        E="${NEXUS_ETC:-/etc}"
        echo "@@begin"
        echo "@@passwd"; cat "$E/passwd" 2>/dev/null </dev/null
        echo "@@group"; cat "$E/group" 2>/dev/null </dev/null
        echo "@@shells"; grep -v '^#' "$E/shells" 2>/dev/null </dev/null
        echo "@@end"

        """#
    }

    /// Состояние учётных записей: `passwd -S -a` печатает только статус (L/P/NP), хэши не показывает. Нужны права root.
    public static func status() -> String { "${NEXUS_PASSWD:-passwd} -S -a" }

    public static func create(name: String, shell: String, groups: [String], home: Bool, comment: String) -> String? {
        guard ShellQuote.isAccountName(name), ShellQuote.isSafePath(shell), groups.allSatisfy(ShellQuote.isAccountName) else { return nil }
        var cmd = "useradd"
        cmd += home ? " -m" : " -M"
        cmd += " -s \(ShellQuote.quote(shell))"
        if !groups.isEmpty { cmd += " -G \(ShellQuote.quote(groups.joined(separator: ",")))" }
        let c = Sanitize.text(comment, maxLength: 100).replacingOccurrences(of: ":", with: " ").split(separator: " ").joined(separator: " ")
        if !c.isEmpty { cmd += " -c \(ShellQuote.quote(c))" }
        return cmd + " \(ShellQuote.quote(name))"
    }

    public static func setGroups(name: String, groups: [String]) -> String? {
        guard ShellQuote.isAccountName(name), groups.allSatisfy(ShellQuote.isAccountName) else { return nil }
        return "usermod -G \(ShellQuote.quote(groups.joined(separator: ","))) \(ShellQuote.quote(name))"
    }

    public static func setShell(name: String, shell: String) -> String? {
        guard ShellQuote.isAccountName(name), ShellQuote.isSafePath(shell) else { return nil }
        return "usermod -s \(ShellQuote.quote(shell)) \(ShellQuote.quote(name))"
    }

    /// Блокировка закрывает вход по паролю (-L) и по ключам (срок действия записи истёк: -e 1).
    public static func lock(name: String) -> String? {
        guard ShellQuote.isAccountName(name) else { return nil }
        return "usermod -L -e 1 \(ShellQuote.quote(name))"
    }

    public static func unlock(name: String) -> String? {
        guard ShellQuote.isAccountName(name) else { return nil }
        return "usermod -U -e '' \(ShellQuote.quote(name))"
    }

    public static func delete(name: String, removeHome: Bool) -> String? {
        guard ShellQuote.isAccountName(name), name != "root" else { return nil }
        return "userdel\(removeHome ? " -r" : "") \(ShellQuote.quote(name))"
    }
}

public enum UsersParser {
    public static func parse(_ output: String, statusOutput: String? = nil) -> UsersListing? {
        let s = Sections.parse(output)
        guard s["begin"] != nil, s["end"] != nil else { return nil }
        var groups: [GroupInfo] = []
        var gidName: [Int: String] = [:]
        for l in (s["group"] ?? "").split(separator: "\n") {
            let f = l.split(separator: ":", omittingEmptySubsequences: false)
            guard f.count >= 3, let gid = Int(f[2]) else { continue }
            let members = f.count > 3 ? f[3].split(separator: ",").map(String.init) : []
            groups.append(GroupInfo(name: String(f[0]), gid: gid, members: members))
            if gidName[gid] == nil { gidName[gid] = String(f[0]) }
        }
        let statuses = parseStatus(statusOutput)
        var users: [UserAccount] = []
        for l in (s["passwd"] ?? "").split(separator: "\n") {
            let f = l.split(separator: ":", omittingEmptySubsequences: false)
            guard f.count >= 7, let uid = Int(f[2]), let gid = Int(f[3]) else { continue }
            let name = String(f[0])
            let supplementary = groups.filter { $0.members.contains(name) }.map(\.name).sorted()
            users.append(UserAccount(name: name, uid: uid, gid: gid, primaryGroup: gidName[gid] ?? String(gid), groups: supplementary,
                                     comment: Sanitize.text(String(f[4]).split(separator: ",").first.map(String.init) ?? "", maxLength: 100),
                                     home: String(f[5]), shell: String(f[6]), status: statuses[name] ?? .unknown))
        }
        let shells = (s["shells"] ?? "").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("/") }
        return UsersListing(users: users.sorted { $0.uid < $1.uid }, groups: groups.sorted { $0.gid < $1.gid }, shells: shells,
                            statusKnown: !statuses.isEmpty)
    }

    /// «alice P 2024-05-01 0 99999 7 -1»: L/LK — заблокирована, NP — без пароля, P — пароль задан.
    public static func parseStatus(_ text: String?) -> [String: UserAccount.Status] {
        var m: [String: UserAccount.Status] = [:]
        for l in (text ?? "").split(separator: "\n") {
            let f = l.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count >= 2 else { continue }
            switch f[1] {
            case "L", "LK": m[String(f[0])] = .locked
            case "NP": m[String(f[0])] = .noPassword
            case "P", "PS": m[String(f[0])] = .active
            default: break
            }
        }
        return m
    }
}
