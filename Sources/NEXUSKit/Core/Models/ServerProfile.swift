import Foundation

public enum AuthMethod: String, Codable, CaseIterable, Sendable {
    case key, password, agent
}

public enum ColorTag: String, Codable, CaseIterable, Sendable {
    case none, red, orange, yellow, green, blue, purple, gray
}

/// Профиль сервера. Секреты (пароли, passphrase) здесь НЕ хранятся —
/// они будут лежать в Keychain (этап 2).
public struct ServerProfile: Codable, Identifiable, Hashable {
    public var id: UUID
    public var name: String
    public var host: String
    public var port: Int
    public var username: String
    public var authMethod: AuthMethod
    public var keyPath: String?
    public var colorTag: ColorTag
    public var notes: String
    public var groups: [String]
    public var isFavorite: Bool
    public var lastConnectedAt: Date?
    /// Дополнительные параметры ssh, по одному в строке («ProxyJump=bastion»).
    public var extraOptions: String

    public init(
        id: UUID = UUID(),
        name: String,
        host: String,
        port: Int = 22,
        username: String,
        authMethod: AuthMethod = .key,
        keyPath: String? = nil,
        colorTag: ColorTag = .none,
        notes: String = "",
        groups: [String] = [],
        isFavorite: Bool = false,
        lastConnectedAt: Date? = nil,
        extraOptions: String = ""
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.keyPath = keyPath
        self.colorTag = colorTag
        self.notes = notes
        self.groups = groups
        self.isFavorite = isFavorite
        self.lastConnectedAt = lastConnectedAt
        self.extraOptions = extraOptions
    }

    enum CodingKeys: String, CodingKey {
        case id, name, host, port, username, authMethod, keyPath, colorTag, notes, groups
        case isFavorite, lastConnectedAt, extraOptions
    }

    /// Устойчивое чтение: новые поля могут отсутствовать в старых файлах.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        username = try c.decode(String.self, forKey: .username)
        authMethod = try c.decodeIfPresent(AuthMethod.self, forKey: .authMethod) ?? .key
        keyPath = try c.decodeIfPresent(String.self, forKey: .keyPath)
        colorTag = try c.decodeIfPresent(ColorTag.self, forKey: .colorTag) ?? .none
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        groups = try c.decodeIfPresent([String].self, forKey: .groups) ?? []
        isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        lastConnectedAt = try c.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        extraOptions = try c.decodeIfPresent(String.self, forKey: .extraOptions) ?? ""
    }

    public var extraOptionLines: [String] {
        extraOptions.split(whereSeparator: \.isNewline).map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// Список проблем профиля (пустой — профиль корректен).
    public func validationIssues() -> [String] {
        var issues: [String] = []
        if name.trimmingCharacters(in: .whitespaces).isEmpty { issues.append(L10n.t("validation.name")) }
        issues += ServerValidator.issues(host: host, port: port, username: username)
        if authMethod == .key, (keyPath ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
            issues.append(L10n.t("validation.keyPath"))
        }
        do { try SSHArguments.validateExtraOptions(extraOptionLines) }
        catch { issues.append(error.localizedDescription) }
        return issues
    }
}

public enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case awaitingHostKey
    case connected
    case reconnecting(Int)
    case failed(String)

    public var isBusy: Bool {
        switch self {
        case .connecting, .awaitingHostKey, .reconnecting: return true
        default: return false
        }
    }

    public var title: String {
        switch self {
        case .disconnected: return L10n.t("state.disconnected")
        case .connecting: return L10n.t("state.connecting")
        case .awaitingHostKey: return L10n.t("state.awaitingHostKey")
        case .reconnecting(let n): return L10n.t("state.reconnecting", n)
        case .connected: return L10n.t("state.connected")
        case .failed: return L10n.t("state.failed")
        }
    }
}
