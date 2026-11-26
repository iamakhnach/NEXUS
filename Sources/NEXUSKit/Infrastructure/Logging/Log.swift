import OSLog

/// Журналы приложения. Секреты и пароли в журнал не пишутся.
public enum Log {
    public static let app = Logger(subsystem: "app.nexus.NEXUS", category: "app")
    public static let storage = Logger(subsystem: "app.nexus.NEXUS", category: "storage")
    public static let theme = Logger(subsystem: "app.nexus.NEXUS", category: "theme")
}
