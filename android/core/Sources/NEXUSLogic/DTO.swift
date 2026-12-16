import Foundation

// Модели для моста: плоский JSON, который читает Kotlin.

struct ProcessRowDTO: Encodable {
    var pid: Int, ppid: Int, name: String, uid: Int, user: String, cpu: Double, rssBytes: UInt64, threads: Int
    var elapsed: Double?, state: String
}

struct ProcessListDTO: Encodable {
    var rows: [ProcessRowDTO]
    var memTotalBytes: UInt64
    var cpuCount: Int
    var uptime: Double?
    var sessionPIDs: [Int]
    init(_ s: ProcessSnapshot) {
        rows = s.rows.map {
            ProcessRowDTO(pid: $0.pid, ppid: $0.ppid, name: $0.name, uid: $0.uid, user: $0.user, cpu: $0.cpu,
                          rssBytes: $0.rssBytes, threads: $0.threads, elapsed: $0.elapsed, state: String($0.state))
        }
        memTotalBytes = s.memTotalBytes; cpuCount = s.cpuCount; uptime = s.uptime
        sessionPIDs = Array(s.sessionPIDs).sorted()
    }
}

struct ProcessDetailsDTO: Encodable {
    var pid: Int, commandLine: String
    var executable: String?, workingDirectory: String?
    var status: [String: String]
    var openFiles: Int?, service: String?, userService: String?, cgroup: String?
    init(_ d: ProcessDetails) {
        pid = d.pid; commandLine = d.commandLine; executable = d.executable; workingDirectory = d.workingDirectory
        status = d.status; openFiles = d.openFiles; service = d.service; userService = d.userService; cgroup = d.cgroup
    }
}

struct ServiceUnitDTO: Encodable {
    var name: String, shortName: String, description: String, load: String, active: String, sub: String
    var unitFileState: String?, isActive: Bool, isFailed: Bool, autostart: Bool?, isMasked: Bool
}

struct ServiceListDTO: Encodable {
    var systemd: Bool
    var units: [ServiceUnitDTO]
    init(_ l: ServicesParser.Listing) {
        systemd = l.systemd
        units = l.units.map {
            ServiceUnitDTO(name: $0.name, shortName: $0.shortName, description: $0.description, load: $0.load, active: $0.active,
                           sub: $0.sub, unitFileState: $0.unitFileState, isActive: $0.isActive, isFailed: $0.isFailed,
                           autostart: $0.autostart, isMasked: $0.isMasked)
        }
    }
}

struct ServiceDetailsDTO: Encodable { var properties: [String: String]; var config: String }
struct ServiceActionDTO: Encodable { var script: String; var needsConfirmation: Bool }
struct SafetyDTO: Encodable { var dangerous: Bool; var sudo: Bool }
