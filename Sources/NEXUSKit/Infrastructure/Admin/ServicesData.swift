import Foundation

public struct ServiceUnit: Identifiable, Equatable, Sendable {
    public var name: String
    public var description: String
    public var load: String
    public var active: String
    public var sub: String
    /// enabled / disabled / static / masked / indirect / generated … (из list-unit-files)
    public var unitFileState: String?
    public var id: String { name }

    public var isActive: Bool { active == "active" || active == "reloading" || active == "activating" }
    public var isFailed: Bool { active == "failed" }
    public var autostart: Bool? {
        switch unitFileState {
        case "enabled", "enabled-runtime", "alias": return true
        case "disabled": return false
        default: return nil
        }
    }
    public var isMasked: Bool { load == "masked" || unitFileState == "masked" }
    public var shortName: String { name.hasSuffix(".service") ? String(name.dropLast(8)) : name }
}

public enum ServiceFilter: String, CaseIterable, Identifiable {
    case all, active, inactive, failed
    public var id: String { rawValue }
    public var title: String { L10n.t("services.filter.\(rawValue)") }

    public func matches(_ u: ServiceUnit) -> Bool {
        switch self {
        case .all: return true
        case .active: return u.isActive
        case .inactive: return !u.isActive && !u.isFailed
        case .failed: return u.isFailed
        }
    }
}

public enum ServiceAction: String, CaseIterable, Sendable {
    case start, stop, restart, enable, disable
    public var title: String { L10n.t("services.action.\(rawValue)") }
    public var needsConfirmation: Bool { self == .stop || self == .restart || self == .disable }
}

public struct ServiceDetails: Equatable, Sendable {
    public var properties: [String: String]
    public var config: String
    public func value(_ key: String) -> String? {
        let v = properties[key]?.trimmingCharacters(in: .whitespaces)
        return (v?.isEmpty ?? true) || v == "n/a" || v == "[not set]" ? nil : v
    }
}

public enum ServicesScript {
    /// Список: systemd должен быть запущен как init (/run/systemd/system), иначе systemctl бесполезен.
    public static func list() -> String {
        #"""
        LC_ALL=C; export LC_ALL
        SC="${NEXUS_SYSTEMCTL:-systemctl}"
        echo "@@begin"
        echo "@@systemd"
        if [ -d "${NEXUS_RUN_SYSTEMD:-/run/systemd/system}" ] && command -v "$SC" >/dev/null 2>&1; then echo yes; else echo no; fi
        echo "@@units"; "$SC" list-units --type=service --all --no-legend --no-pager --plain 2>/dev/null </dev/null
        echo "@@files"; "$SC" list-unit-files --type=service --no-legend --no-pager --plain 2>/dev/null </dev/null
        echo "@@end"

        """#
    }

    public static func details(unit: String) -> String {
        let u = ShellQuote.quote(unit)
        return """
        LC_ALL=C; export LC_ALL
        SC="${NEXUS_SYSTEMCTL:-systemctl}"
        echo "@@begin"
        echo "@@show"; "$SC" show \(u) --no-pager -p Id,Description,LoadState,ActiveState,SubState,UnitFileState,FragmentPath,MainPID,ExecMainStatus,Result,StateChangeTimestamp,ActiveEnterTimestamp,MemoryCurrent,NRestarts 2>/dev/null </dev/null
        echo "@@cat"; "$SC" cat \(u) --no-pager 2>&1 </dev/null
        echo "@@end"

        """
    }

    public static func journal(unit: String, lines: Int) -> String {
        let u = ShellQuote.quote(unit)
        return """
        LC_ALL=C; export LC_ALL
        JC="${NEXUS_JOURNALCTL:-journalctl}"
        "$JC" -u \(u) -n \(max(1, min(lines, 2000))) --no-pager -o short-iso 2>&1 </dev/null
        """
    }

    public static func action(_ a: ServiceAction, unit: String) -> String {
        "${NEXUS_SYSTEMCTL:-systemctl} \(a.rawValue) \(ShellQuote.quote(unit))"
    }
}

public enum ServicesParser {
    public struct Listing: Equatable, Sendable {
        public var systemd: Bool
        public var units: [ServiceUnit]
    }

    public static func parseList(_ output: String) -> Listing? {
        let s = Sections.parse(output)
        guard s["begin"] != nil, s["end"] != nil else { return nil }
        let hasSystemd = (s["systemd"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == "yes"
        guard hasSystemd else { return Listing(systemd: false, units: []) }

        var files: [String: String] = [:]
        for l in (s["files"] ?? "").split(separator: "\n") {
            let f = l.split(separator: " ", omittingEmptySubsequences: true)
            if f.count >= 2 { files[String(f[0])] = String(f[1]) }
        }
        var units: [String: ServiceUnit] = [:]
        for l in (s["units"] ?? "").split(separator: "\n") {
            var f = l.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
            if let first = f.first, first == "●" || first == "*" || first == "×" { f.removeFirst(); if f.count < 4 { continue } }
            guard f.count >= 4, f[0].hasSuffix(".service") else { continue }
            let name = String(f[0])
            units[name] = ServiceUnit(name: name, description: Sanitize.text(f.count > 4 ? String(f[4]) : "", maxLength: 200),
                                      load: String(f[1]), active: String(f[2]), sub: String(f[3]), unitFileState: files[name])
        }
        // Установленные, но не загруженные службы (ни разу не запускались) — тоже показываем.
        for (name, state) in files where units[name] == nil && !name.contains("@.") {
            units[name] = ServiceUnit(name: name, description: "", load: state == "masked" ? "masked" : "not-loaded",
                                      active: "inactive", sub: "dead", unitFileState: state)
        }
        return Listing(systemd: true, units: units.values.sorted { $0.name < $1.name })
    }

    public static func parseDetails(_ output: String) -> ServiceDetails? {
        let s = Sections.parse(output)
        guard s["begin"] != nil, s["end"] != nil else { return nil }
        var props: [String: String] = [:]
        for l in (s["show"] ?? "").split(separator: "\n") {
            let p = l.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if p.count == 2 { props[String(p[0])] = String(p[1]) }
        }
        return ServiceDetails(properties: props, config: s["cat"] ?? "")
    }
}
