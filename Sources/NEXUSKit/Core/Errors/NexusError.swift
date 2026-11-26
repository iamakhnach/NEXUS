import Foundation

/// Ошибки приложения с локализованными описаниями.
public enum NexusError: LocalizedError {
    case storageLoad(String)
    case storageSave(String)
    case themeInvalid(String)
    case keychain(String)

    public var errorDescription: String? {
        switch self {
        case .storageLoad(let d): return "\(L10n.t("error.storage.load")): \(d)"
        case .storageSave(let d): return "\(L10n.t("error.storage.save")): \(d)"
        case .keychain(let d): return "\(L10n.t("error.keychain")): \(d)"
        case .themeInvalid(let d): return "\(L10n.t("error.theme.import")): \(d)"
        }
    }
}
