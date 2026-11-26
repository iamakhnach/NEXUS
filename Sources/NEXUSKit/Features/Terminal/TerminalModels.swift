import Foundation

/// Вкладка терминала. Сохраняется между запусками (без содержимого терминала).
public struct TerminalTabState: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var serverID: UUID
    public var title: String
    /// Название задано пользователем: заголовок от удалённой программы его не заменяет.
    public var customTitle: Bool
    public var colorTag: ColorTag
    /// Устойчивый сеанс через tmux (переживает разрыв соединения).
    public var persistent: Bool
    public var layout: SplitNode
    public var focusedPane: UUID

    public init(id: UUID = UUID(), serverID: UUID, title: String, customTitle: Bool = false,
                colorTag: ColorTag = .none, persistent: Bool = false, pane: UUID = UUID()) {
        self.id = id
        self.serverID = serverID
        self.title = title
        self.customTitle = customTitle
        self.colorTag = colorTag
        self.persistent = persistent
        self.layout = .pane(pane)
        self.focusedPane = pane
    }
}

/// Настройки терминала.
public struct TerminalPrefs: Codable, Equatable, Sendable {
    public var fontName: String = TerminalPrefs.systemFont
    public var fontSize: Double = 13
    public var scrollback: Int = 10_000
    public var optionAsMeta: Bool = true
    public var autoReconnect: Bool = true

    public static let systemFont = "system"
    public static let fontSizes: ClosedRange<Double> = 9...32
    public static let scrollbackChoices = [1_000, 5_000, 10_000, 50_000, 100_000]

    public init() {}

    enum CodingKeys: String, CodingKey { case fontName, fontSize, scrollback, optionAsMeta, autoReconnect }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = TerminalPrefs()
        fontName = try c.decodeIfPresent(String.self, forKey: .fontName) ?? d.fontName
        let size = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? d.fontSize
        fontSize = Swift.min(Swift.max(size, Self.fontSizes.lowerBound), Self.fontSizes.upperBound)
        let sb = try c.decodeIfPresent(Int.self, forKey: .scrollback) ?? d.scrollback
        scrollback = Self.scrollbackChoices.contains(sb) ? sb : d.scrollback
        optionAsMeta = try c.decodeIfPresent(Bool.self, forKey: .optionAsMeta) ?? d.optionAsMeta
        autoReconnect = try c.decodeIfPresent(Bool.self, forKey: .autoReconnect) ?? d.autoReconnect
    }
}

/// Что делать, когда процесс ssh в панели завершился.
public enum ReconnectPolicy {
    public static let maxAttempts = 3
    public static let delays: [TimeInterval] = [2, 5, 10]

    public enum Decision: Equatable {
        /// Пользователь вышел из оболочки или команда сама завершилась: просто показываем итог.
        case finished
        /// Связь потеряна: повторить через указанное время.
        case retry(after: TimeInterval)
        /// Попытки исчерпаны.
        case giveUp
    }

    /// - exitCode: код выхода ssh (nil — убит сигналом).
    /// - hostWasReady: было ли SSH-соединение сервера живым в момент завершения.
    public static func decide(exitCode: Int32?, hostWasReady: Bool, attempt: Int, autoReconnect: Bool) -> Decision {
        // 0 — штатный выход. Другой код при живом соединении — результат удалённой команды (exit 1…).
        let lost = exitCode == nil || exitCode == 255 || !hostWasReady
        if exitCode == 0 || !lost { return .finished }
        guard autoReconnect else { return .giveUp }
        guard attempt < maxAttempts else { return .giveUp }
        return .retry(after: delays[Swift.min(attempt, delays.count - 1)])
    }
}

/// Устойчивые сеансы tmux: имя сеанса детерминировано от панели, поэтому после
/// переподключения новая оболочка подключается к тому же сеансу, а не создаёт новый.
public enum TmuxSession {
    public static func name(for pane: UUID) -> String { "nexus-" + String(pane.uuidString.prefix(8)).lowercased() }

    /// Команда для `ssh -tt host <команда>`: создать или присоединиться (-A).
    public static func command(for pane: UUID) -> String {
        "exec tmux new-session -A -s \(name(for: pane))"
    }
}
