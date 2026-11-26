import Foundation

public struct NetInterface: Identifiable, Equatable, Sendable {
    public var name: String
    public var state: String
    public var mac: String?
    public var speedMbps: Int?
    public var mtu: Int?
    public var ipv4: [String]
    public var ipv6: [String]
    public var rxBytes: UInt64
    public var txBytes: UInt64
    public var rxRate: Double?
    public var txRate: Double?
    public var rxErrors: UInt64
    public var txErrors: UInt64
    public var id: String { name }
    public var isUp: Bool { state.lowercased() == "up" || state.lowercased() == "unknown" && (rxBytes > 0 || txBytes > 0) }
}

public struct NetConnection: Identifiable, Equatable, Sendable {
    public enum Proto: String, Sendable, CaseIterable { case tcp = "TCP", udp = "UDP" }
    public var proto: Proto
    public var ipv6: Bool
    public var localAddress: String
    public var localPort: Int
    public var remoteAddress: String
    public var remotePort: Int
    public var state: String
    public var uid: Int
    public var inode: UInt64
    public var pid: Int?
    public var process: String?
    public var id: String { "\(proto.rawValue)\(ipv6 ? "6" : "")|\(localAddress):\(localPort)|\(remoteAddress):\(remotePort)|\(inode)" }
    public var isListening: Bool { state == "LISTEN" || (proto == .udp && state == "UNCONN") }
}

public struct NetworkSnapshot: Equatable, Sendable {
    public var interfaces: [NetInterface]
    public var connections: [NetConnection]
    /// Владельцы сокетов определены только для процессов, которые видны текущему пользователю.
    public var ownersAvailable: Bool
}

public enum NetworkScript {
    public static func snapshot(gapSeconds: Double = 1) -> String {
        let gap = String(format: "%.1f", max(0, gapSeconds))
        return #"""
        LC_ALL=C; export LC_ALL
        P="${NEXUS_PROC:-/proc}"; S="${NEXUS_SYS:-/sys}"
        echo "@@begin"
        echo "@@dev1"; cat "$P/net/dev" 2>/dev/null </dev/null
        sleep GAP
        echo "@@dev2"; cat "$P/net/dev" 2>/dev/null </dev/null
        echo "@@ifaces"
        for d in "$S"/class/net/*; do
          [ -e "$d" ] || continue
          n=${d##*/}
          printf "%s|%s|%s|%s|%s\n" "$n" "$(cat "$d/operstate" 2>/dev/null </dev/null)" "$(cat "$d/address" 2>/dev/null </dev/null)" "$(cat "$d/speed" 2>/dev/null </dev/null)" "$(cat "$d/mtu" 2>/dev/null </dev/null)"
        done
        echo "@@addr"; ip -o addr show 2>/dev/null </dev/null
        echo "@@tcp"; cat "$P/net/tcp" 2>/dev/null </dev/null
        echo "@@tcp6"; cat "$P/net/tcp6" 2>/dev/null </dev/null
        echo "@@udp"; cat "$P/net/udp" 2>/dev/null </dev/null
        echo "@@udp6"; cat "$P/net/udp6" 2>/dev/null </dev/null
        echo "@@sockets"; ls -l "$P"/[0-9]*/fd 2>/dev/null </dev/null | grep -E '^/|socket:'
        echo "@@comm"; grep -H '' "$P"/[0-9]*/comm 2>/dev/null </dev/null
        echo "@@end"

        """#.replacingOccurrences(of: "GAP", with: gap)
    }
}

public enum NetworkParser {
    static let tcpStates: [String: String] = [
        "01": "ESTABLISHED", "02": "SYN_SENT", "03": "SYN_RECV", "04": "FIN_WAIT1", "05": "FIN_WAIT2",
        "06": "TIME_WAIT", "07": "CLOSE", "08": "CLOSE_WAIT", "09": "LAST_ACK", "0A": "LISTEN", "0B": "CLOSING",
    ]

    /// «0100007F» → 127.0.0.1 (слово хранится в порядке байтов процессора, little-endian).
    public static func ipv4(hex: String) -> String? {
        guard hex.count == 8, let v = UInt32(hex, radix: 16) else { return nil }
        return "\(v & 0xFF).\((v >> 8) & 0xFF).\((v >> 16) & 0xFF).\((v >> 24) & 0xFF)"
    }

    /// Четыре little-endian слова → IPv6 с обычным сжатием нулей и записью v4-mapped.
    public static func ipv6(hex: String) -> String? {
        guard hex.count == 32 else { return nil }
        var bytes: [UInt8] = []
        let chars = Array(hex)
        for w in 0..<4 {
            let word = String(chars[(w * 8)..<(w * 8 + 8)])
            guard let v = UInt32(word, radix: 16) else { return nil }
            bytes += [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
        }
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
            return "::ffff:\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])"
        }
        var groups: [UInt16] = []
        for i in stride(from: 0, to: 16, by: 2) { groups.append(UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1])) }
        // Самая длинная серия нулевых групп (от двух) заменяется на «::».
        var bestStart = -1, bestLen = 0, i = 0
        while i < 8 {
            if groups[i] == 0 {
                var j = i
                while j < 8, groups[j] == 0 { j += 1 }
                if j - i > bestLen { bestStart = i; bestLen = j - i }
                i = j
            } else { i += 1 }
        }
        if bestLen < 2 { bestStart = -1 }
        var out = ""
        i = 0
        while i < 8 {
            if i == bestStart { out += "::"; i += bestLen; continue }
            if !out.isEmpty, !out.hasSuffix(":") { out += ":" }
            out += String(groups[i], radix: 16)
            i += 1
        }
        return out.isEmpty ? "::" : out
    }

    static func endpoint(_ s: Substring, v6: Bool) -> (String, Int)? {
        let p = s.split(separator: ":")
        guard p.count == 2, let port = Int(p[1], radix: 16) else { return nil }
        guard let addr = v6 ? ipv6(hex: String(p[0])) : ipv4(hex: String(p[0])) else { return nil }
        return (addr, port)
    }

    static func connections(_ text: String?, proto: NetConnection.Proto, v6: Bool) -> [NetConnection] {
        var out: [NetConnection] = []
        for l in (text ?? "").split(separator: "\n").dropFirst() {
            let f = l.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count >= 10, let local = endpoint(f[1], v6: v6), let remote = endpoint(f[2], v6: v6),
                  let uid = Int(f[7]), let inode = UInt64(f[9]) else { continue }
            let code = String(f[3]).uppercased()
            var state = tcpStates[code] ?? code
            if proto == .udp { state = code == "01" ? "ESTABLISHED" : (code == "07" ? "UNCONN" : state) }
            out.append(NetConnection(proto: proto, ipv6: v6, localAddress: local.0, localPort: local.1,
                                     remoteAddress: remote.0, remotePort: remote.1, state: state, uid: uid, inode: inode))
        }
        return out
    }

    struct Dev { var rx: UInt64; var tx: UInt64; var rxErr: UInt64; var txErr: UInt64 }

    static func dev(_ text: String?) -> [String: Dev] {
        var m: [String: Dev] = [:]
        for l in (text ?? "").split(separator: "\n") {
            guard let colon = l.firstIndex(of: ":") else { continue }
            let name = l[l.startIndex..<colon].trimmingCharacters(in: .whitespaces)
            let v = l[l.index(after: colon)...].split(separator: " ", omittingEmptySubsequences: true).compactMap { UInt64($0) }
            guard v.count >= 12, !name.isEmpty else { continue }
            m[name] = Dev(rx: v[0], tx: v[8], rxErr: v[2], txErr: v[10])
        }
        return m
    }

    /// Строки `ip -o addr`: «2: eth0    inet 192.168.0.5/24 brd … scope global eth0».
    static func addresses(_ text: String?) -> [String: (v4: [String], v6: [String])] {
        var m: [String: (v4: [String], v6: [String])] = [:]
        for l in (text ?? "").split(separator: "\n") {
            let f = l.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count >= 4, let fi = f.firstIndex(where: { $0 == "inet" || $0 == "inet6" }), fi >= 2, fi + 1 < f.count else { continue }
            var name = String(f[1]); if name.hasSuffix(":") { name.removeLast() }
            if let at = name.firstIndex(of: "@") { name = String(name[..<at]) }
            let addr = String(f[fi + 1])
            var cur = m[name] ?? ([], [])
            if f[fi] == "inet" { cur.v4.append(addr) } else { cur.v6.append(addr) }
            m[name] = cur
        }
        return m
    }

    /// inode сокета → pid. Каталоги в выводе `ls -l`: «/proc/123/fd:».
    static func socketOwners(_ text: String?) -> [UInt64: Int] {
        var m: [UInt64: Int] = [:]
        var pid: Int?
        for l in (text ?? "").split(separator: "\n") {
            if l.hasPrefix("/"), l.hasSuffix(":") {
                let comps = l.dropLast().split(separator: "/")
                pid = comps.count >= 2 ? Int(comps[comps.count - 2]) : nil
            } else if let r = l.range(of: "socket:["), let end = l[r.upperBound...].firstIndex(of: "]"),
                      let inode = UInt64(l[r.upperBound..<end]), let pid, m[inode] == nil {
                m[inode] = pid
            }
        }
        return m
    }

    static func comms(_ text: String?) -> [Int: String] {
        var m: [Int: String] = [:]
        for l in (text ?? "").split(separator: "\n") {
            let parts = l.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let comps = parts[0].split(separator: "/")
            if comps.count >= 2, let pid = Int(comps[comps.count - 2]) { m[pid] = Sanitize.text(String(parts[1]), maxLength: 64) }
        }
        return m
    }

    public static func parse(_ output: String, gapSeconds: Double = 1) -> NetworkSnapshot? {
        let s = Sections.parse(output)
        guard s["begin"] != nil, s["end"] != nil else { return nil }
        let d1 = dev(s["dev1"]), d2 = dev(s["dev2"])
        let addrs = addresses(s["addr"])
        var ifaces: [NetInterface] = []
        for l in (s["ifaces"] ?? "").split(separator: "\n") {
            let f = l.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 5, !f[0].isEmpty else { continue }
            let c = d2[f[0]] ?? d1[f[0]]
            var rxRate: Double?, txRate: Double?
            if let a = d1[f[0]], let b = d2[f[0]], gapSeconds > 0, b.rx >= a.rx, b.tx >= a.tx {
                rxRate = Double(b.rx - a.rx) / gapSeconds
                txRate = Double(b.tx - a.tx) / gapSeconds
            }
            let speed = Int(f[3].trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? $0 : nil }
            ifaces.append(NetInterface(name: f[0], state: f[1].isEmpty ? "unknown" : f[1], mac: f[2].isEmpty || f[2] == "00:00:00:00:00:00" ? nil : f[2],
                                       speedMbps: speed, mtu: Int(f[4]), ipv4: addrs[f[0]]?.v4 ?? [], ipv6: addrs[f[0]]?.v6 ?? [],
                                       rxBytes: c?.rx ?? 0, txBytes: c?.tx ?? 0, rxRate: rxRate, txRate: txRate,
                                       rxErrors: c?.rxErr ?? 0, txErrors: c?.txErr ?? 0))
        }
        var conns = connections(s["tcp"], proto: .tcp, v6: false) + connections(s["tcp6"], proto: .tcp, v6: true)
            + connections(s["udp"], proto: .udp, v6: false) + connections(s["udp6"], proto: .udp, v6: true)
        let owners = socketOwners(s["sockets"])
        let names = comms(s["comm"])
        for i in conns.indices {
            if let pid = owners[conns[i].inode] { conns[i].pid = pid; conns[i].process = names[pid] }
        }
        return NetworkSnapshot(interfaces: ifaces.sorted { $0.name == "lo" ? false : ($1.name == "lo" ? true : $0.name < $1.name) },
                               connections: conns, ownersAvailable: !owners.isEmpty)
    }
}
