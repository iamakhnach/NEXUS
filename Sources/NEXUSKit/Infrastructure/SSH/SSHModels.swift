import Foundation
import CryptoKit

/// Ошибки SSH-слоя. Тексты локализованы и не содержат секретов.
public enum SSHError: LocalizedError, Equatable {
    case invalidProfile(String)
    case launchFailed(String)
    case timeout
    case connectionRefused
    case hostUnreachable
    case dnsFailure
    case authFailed
    case passphraseWrong
    case keyFileMissing(String)
    case keyFileInsecure(String)
    case hostKeyChanged
    case hostKeyRejected
    case hostKeyUnavailable
    case tooManyAttempts
    case notConnected
    case commandTimeout
    case connectionLost(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidProfile(let d): return L10n.t("ssh.error.invalidProfile", d)
        case .launchFailed(let d): return L10n.t("ssh.error.launchFailed", d)
        case .timeout: return L10n.t("ssh.error.timeout")
        case .connectionRefused: return L10n.t("ssh.error.connectionRefused")
        case .hostUnreachable: return L10n.t("ssh.error.hostUnreachable")
        case .dnsFailure: return L10n.t("ssh.error.dnsFailure")
        case .authFailed: return L10n.t("ssh.error.authFailed")
        case .passphraseWrong: return L10n.t("ssh.error.passphraseWrong")
        case .keyFileMissing(let p): return L10n.t("ssh.error.keyFileMissing", p)
        case .keyFileInsecure(let p): return L10n.t("ssh.error.keyFileInsecure", p)
        case .hostKeyChanged: return L10n.t("ssh.error.hostKeyChanged")
        case .hostKeyRejected: return L10n.t("ssh.error.hostKeyRejected")
        case .hostKeyUnavailable: return L10n.t("ssh.error.hostKeyUnavailable")
        case .tooManyAttempts: return L10n.t("ssh.error.tooManyAttempts")
        case .notConnected: return L10n.t("ssh.error.notConnected")
        case .commandTimeout: return L10n.t("ssh.error.commandTimeout")
        case .connectionLost(let d): return L10n.t("ssh.error.connectionLost", d)
        case .failed(let d): return L10n.t("ssh.error.failed", d)
        }
    }

    /// Имеет ли смысл автоматически повторять подключение после такой ошибки.
    public var isRetryable: Bool {
        switch self {
        case .timeout, .connectionRefused, .hostUnreachable, .connectionLost, .failed, .notConnected:
            return true
        default:
            return false
        }
    }
}

/// Всё, что нужно знать SSH-слою о сервере. Секретов здесь нет.
public struct SSHEndpoint: Sendable, Equatable {
    public var serverID: UUID
    public var host: String
    public var port: Int
    public var username: String
    public var authMethod: AuthMethod
    public var keyPath: String?
    public var extraOptions: [String]

    public init(serverID: UUID, host: String, port: Int = 22, username: String,
                authMethod: AuthMethod = .key, keyPath: String? = nil, extraOptions: [String] = []) {
        self.serverID = serverID; self.host = host; self.port = port; self.username = username
        self.authMethod = authMethod; self.keyPath = keyPath; self.extraOptions = extraOptions
    }

    public init(profile: ServerProfile) {
        self.init(serverID: profile.id, host: profile.host, port: profile.port,
                  username: profile.username, authMethod: profile.authMethod,
                  keyPath: profile.keyPath, extraOptions: profile.extraOptionLines)
    }

    /// Развёрнутый путь к ключу (поддерживает «~»).
    public var resolvedKeyPath: String? {
        keyPath.map { ($0 as NSString).expandingTildeInPath }
    }

    public func validate() throws {
        if let issue = ServerValidator.issues(host: host, port: port, username: username).first {
            throw SSHError.invalidProfile(issue)
        }
        if authMethod == .key {
            guard let path = resolvedKeyPath, !path.isEmpty else {
                throw SSHError.invalidProfile(L10n.t("validation.keyPath"))
            }
            guard FileManager.default.fileExists(atPath: path) else { throw SSHError.keyFileMissing(path) }
        }
        try SSHArguments.validateExtraOptions(extraOptions)
    }
}

public struct ExecResult: Sendable {
    public let stdout: Data
    public let stderr: String
    public let exitCode: Int32

    public init(stdout: Data, stderr: String, exitCode: Int32) {
        self.stdout = stdout; self.stderr = stderr; self.exitCode = exitCode
    }

    public var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    public var succeeded: Bool { exitCode == 0 }
}

/// Ключ хоста, полученный от сервера или найденный в known_hosts.
public struct HostKeyInfo: Hashable, Sendable {
    public let type: String      // например, ssh-ed25519
    public let base64: String

    public init(type: String, base64: String) { self.type = type; self.base64 = base64 }

    /// Отпечаток в формате OpenSSH: SHA256:…
    public var fingerprint: String {
        guard let blob = Data(base64Encoded: base64) else { return "?" }
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.replacingOccurrences(of: "=", with: "")
    }

    public var shortType: String {
        switch type {
        case "ssh-ed25519": return "ED25519"
        case "ssh-rsa": return "RSA"
        case let t where t.hasPrefix("ecdsa-"): return "ECDSA"
        default: return type
        }
    }
}

/// Проверка полей профиля — общая для формы и SSH-слоя.
public enum ServerValidator {
    public static func issues(host: String, port: Int, username: String) -> [String] {
        var result: [String] = []
        let h = host.trimmingCharacters(in: .whitespaces)
        if h.isEmpty { result.append(L10n.t("validation.host.empty")) }
        else if h.hasPrefix("-") || h.range(of: #"^[A-Za-z0-9._:%\[\]-]+$"#, options: .regularExpression) == nil {
            result.append(L10n.t("validation.host.invalid"))
        }
        if !(1...65535).contains(port) { result.append(L10n.t("validation.port")) }
        let u = username.trimmingCharacters(in: .whitespaces)
        if u.isEmpty { result.append(L10n.t("validation.user.empty")) }
        else if u.hasPrefix("-") || u.range(of: #"^[A-Za-z0-9._@\\-]+$"#, options: .regularExpression) == nil {
            result.append(L10n.t("validation.user.invalid"))
        }
        return result
    }
}
