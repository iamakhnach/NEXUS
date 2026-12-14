import Foundation

/// Доступ к локализованным строкам (Resources/ru.lproj/Localizable.strings).
/// Язык по умолчанию — русский; новые языки добавляются новой папкой *.lproj
/// без изменения логики приложения.
public enum L10n {
    public static func t(_ key: String) -> String {
        NSLocalizedString(key, bundle: NexusResources.bundle, comment: "")
    }

    public static func t(_ key: String, _ args: CVarArg...) -> String {
        String(format: t(key), arguments: args)
    }
}
