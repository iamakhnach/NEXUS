import Foundation
import Security

/// Хранилище секретов (пароли, passphrase). Реальная реализация — macOS Keychain.
public protocol SecretStore: Sendable {
    func get(account: String) throws -> String?
    func set(_ value: String, account: String) throws
    func delete(account: String) throws
}

public enum SecretAccount {
    public static func password(_ id: UUID) -> String { "\(id.uuidString).password" }
    public static func passphrase(_ id: UUID) -> String { "\(id.uuidString).passphrase" }
    public static func sudo(_ id: UUID) -> String { "\(id.uuidString).sudo" }
}

public struct KeychainSecretStore: SecretStore {
    public static let defaultService = "app.nexus.NEXUS"
    public let service: String

    public init(service: String = KeychainSecretStore.defaultService) { self.service = service }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    public func get(account: String) throws -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw NexusError.keychain(Self.message(status))
        }
        return String(data: data, encoding: .utf8)
    }

    public func set(_ value: String, account: String) throws {
        let data = Data(value.utf8)
        let status = SecItemUpdate(query(account) as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw NexusError.keychain(Self.message(status)) }
        var add = query(account)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw NexusError.keychain(Self.message(addStatus)) }
    }

    public func delete(account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NexusError.keychain(Self.message(status))
        }
    }

    private static func message(_ status: OSStatus) -> String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
    }
}

/// Для проверок: секреты только в памяти.
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    public init() {}
    public func get(account: String) throws -> String? { lock.lock(); defer { lock.unlock() }; return values[account] }
    public func set(_ value: String, account: String) throws { lock.lock(); values[account] = value; lock.unlock() }
    public func delete(account: String) throws { lock.lock(); values[account] = nil; lock.unlock() }
}
