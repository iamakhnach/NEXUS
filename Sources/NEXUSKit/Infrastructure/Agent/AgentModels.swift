import Foundation

// Модели протокола агента (JSON Lines). Соответствуют agent/serve.go.

public struct AgentHello: Codable, Equatable, Sendable {
    public var name: String
    public var version: String
    public var protocolVersion: Int
    public var schema: Int
    public var serverId: String
    public var os: String
    public var arch: String

    enum CodingKeys: String, CodingKey {
        case name, version, schema, serverId, os, arch
        case protocolVersion = "protocol"
    }
}

public struct AgentConfig: Codable, Equatable, Sendable {
    public var intervalSec: Int
    public var retentionDays: Int
    public var rawRetentionHours: Int
    public var maxDbMb: Int

    public static let `default` = AgentConfig(intervalSec: 2, retentionDays: 30, rawRetentionHours: 6, maxDbMb: 256)

    public init(intervalSec: Int, retentionDays: Int, rawRetentionHours: Int, maxDbMb: Int) {
        self.intervalSec = intervalSec; self.retentionDays = retentionDays
        self.rawRetentionHours = rawRetentionHours; self.maxDbMb = maxDbMb
    }

    /// Допустимые значения (те же границы проверяет агент).
    public static let intervalChoices = [1, 2, 5, 10, 30, 60]
    public static let retentionChoices = [1, 7, 14, 30, 90, 180, 365]
    public static let rawChoices = [1, 3, 6, 12, 24, 48]
    public static let sizeChoices = [32, 64, 128, 256, 512, 1024, 2048]

    public var isValid: Bool {
        (1...300).contains(intervalSec) && (1...365).contains(retentionDays)
            && (1...48).contains(rawRetentionHours) && (16...4096).contains(maxDbMb)
    }
}

public struct AgentStatus: Codable, Equatable, Sendable {
    public struct Daemon: Codable, Equatable, Sendable {
        public var running: Bool
        public var mode: String?
        public var startedMs: Int64?
        public var pid: Int?
        public var lastSampleMs: Int64?
    }
    public struct DB: Codable, Equatable, Sendable {
        public var sizeBytes: Int64
        public var rawRows: Int64
        public var aggRows: Int64
        public var metrics: Int64
        public var oldestMs: Int64?
        public var newestMs: Int64?
        public var schemaVersion: Int
    }
    public var version: String
    public var serverId: String
    public var daemon: Daemon
    public var db: DB
    public var config: AgentConfig
    public var nowMs: Int64
    public var home: String
}

public struct AgentSampleEvent: Sendable {
    public var ts: Int64
    public var snapshot: MetricSnapshot
}

public struct AgentHistoryPoint: Codable, Equatable, Sendable {
    public var t: Int64
    public var v: Double
    public var min: Double
    public var max: Double
    public var n: Int64

    public init(t: Int64, v: Double, min: Double, max: Double, n: Int64) {
        self.t = t; self.v = v; self.min = min; self.max = max; self.n = n
    }
}

public struct AgentHistory: Codable, Equatable, Sendable {
    public var tier: String
    public var bucketMs: Int64
    public var points: [AgentHistoryPoint]
}

public struct AgentMetricInfo: Codable, Equatable, Sendable {
    public var id: Int64
    public var name: String
    public var label: String

    public init(id: Int64, name: String, label: String) { self.id = id; self.name = name; self.label = label }
}

public struct AgentCursor: Codable, Equatable, Sendable {
    public var ts: Int64
    public var metricId: Int64
    public init(ts: Int64 = 0, metricId: Int64 = 0) { self.ts = ts; self.metricId = metricId }
}

public struct AgentBatch: Codable, Equatable, Sendable {
    public var tier: String
    /// [metricId, ts, значение, min, max, n]
    public var rows: [[Double]]
    public var metrics: [String: AgentMetricInfo]
    public var next: AgentCursor
    public var done: Bool
}

public struct AgentExportResult: Codable, Equatable, Sendable { public var chunks: Int; public var bytes: Int }

public struct AgentEvent: Sendable {
    public var name: String
    public var data: Data
}

public enum AgentError: LocalizedError, Equatable {
    case notInstalled
    case unsupportedPlatform(String)
    case incompatible(String)
    case remote(code: String, message: String)
    case timeout
    case connectionLost
    case badResponse(String)
    case uploadFailed(String)
    case checksumMismatch
    case noHashTool
    case activationFailed(String)
    case serviceFailed(String)
    case invalidDirectory(String)
    case invalidConfig

    public var errorDescription: String? {
        switch self {
        case .notInstalled: return L10n.t("agent.error.notInstalled")
        case .unsupportedPlatform(let p): return L10n.t("agent.error.unsupportedPlatform", p)
        case .incompatible(let d): return L10n.t("agent.error.incompatible", d)
        case .remote(_, let m): return L10n.t("agent.error.remote", m)
        case .timeout: return L10n.t("agent.error.timeout")
        case .connectionLost: return L10n.t("agent.error.connectionLost")
        case .badResponse(let d): return L10n.t("agent.error.badResponse", d)
        case .uploadFailed(let d): return L10n.t("agent.error.uploadFailed", d)
        case .checksumMismatch: return L10n.t("agent.error.checksumMismatch")
        case .noHashTool: return L10n.t("agent.error.noHashTool")
        case .activationFailed(let d): return L10n.t("agent.error.activationFailed", d)
        case .serviceFailed(let d): return L10n.t("agent.error.serviceFailed", d)
        case .invalidDirectory(let d): return L10n.t("agent.error.invalidDirectory", d)
        case .invalidConfig: return L10n.t("agent.error.invalidConfig")
        }
    }
}
