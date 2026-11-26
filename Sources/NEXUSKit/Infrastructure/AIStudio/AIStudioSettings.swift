import Foundation
import Combine

/// Настройки AI Studio. Хранятся отдельно от логики и от данных серверов; секретов здесь нет.
public struct AIStudioSettings: Codable, Equatable, Sendable {
    /// Допустимые интервалы опроса, секунды. По умолчанию — 5.
    public static let intervals: [Double] = [1, 2, 5, 10]
    static func clampInterval(_ v: Double) -> Double { intervals.contains(v) ? v : 5 }

    /// Enter отправляет сообщение, Shift+Enter — перенос строки. Иначе наоборот.
    public var enterSends: Bool = true
    /// Интервал опроса экземпляров, секунды.
    public var refreshInterval: Double = 5
    /// Системная инструкция для новых диалогов.
    public var defaultSystemPrompt: String = ""
    /// Параметры генерации для новых диалогов (nil — значения сервера).
    public var defaultParams: AIChatParams = AIChatParams()
    /// Через сколько дней удалять старые диалоги; 0 — хранить всегда.
    public var historyRetentionDays: Int = 0
    /// Значения параметров запуска для новых конфигураций (по умолчанию — схема runtime).
    public var defaultLaunchValues: [String: String] = [:]
    /// Интервал опроса ресурсов сервера на вкладке «Диагностика», секунды.
    public var monitorInterval: Double = 5
    /// Дополнительные каталоги, где искать исполняемый файл runtime на сервере.
    public var runtimeSearchDirs: [String] = []
    /// Значения для новых экземпляров.
    public var defaultHost: String = "0.0.0.0"
    public var defaultPortStart: Int = 8080
    public var defaultKeyFile: String = "~/.config/llama-server/api-key"
    /// Настройки расширенного чата (глобальный слой иерархии) и значения по умолчанию для моделей (слой «модель»).
    public var chat = AIChatGlobalSettings()
    public var modelDefaults: [String: AIModelDefaults] = [:]

    public init() {}

    enum CodingKeys: String, CodingKey { case enterSends, refreshInterval, defaultSystemPrompt, defaultParams, historyRetentionDays, defaultLaunchValues, monitorInterval, runtimeSearchDirs, defaultHost, defaultPortStart, defaultKeyFile, chat, modelDefaults }

    public init(from decoder: Decoder) throws {
        let d = AIStudioSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enterSends = try c.decodeIfPresent(Bool.self, forKey: .enterSends) ?? d.enterSends
        refreshInterval = Self.clampInterval(try c.decodeIfPresent(Double.self, forKey: .refreshInterval) ?? d.refreshInterval)
        defaultSystemPrompt = try c.decodeIfPresent(String.self, forKey: .defaultSystemPrompt) ?? d.defaultSystemPrompt
        defaultParams = try c.decodeIfPresent(AIChatParams.self, forKey: .defaultParams) ?? d.defaultParams
        historyRetentionDays = try c.decodeIfPresent(Int.self, forKey: .historyRetentionDays) ?? d.historyRetentionDays
        defaultLaunchValues = try c.decodeIfPresent([String: String].self, forKey: .defaultLaunchValues) ?? d.defaultLaunchValues
        monitorInterval = Self.clampInterval(try c.decodeIfPresent(Double.self, forKey: .monitorInterval) ?? d.monitorInterval)
        runtimeSearchDirs = try c.decodeIfPresent([String].self, forKey: .runtimeSearchDirs) ?? d.runtimeSearchDirs
        defaultHost = try c.decodeIfPresent(String.self, forKey: .defaultHost) ?? d.defaultHost
        defaultPortStart = try c.decodeIfPresent(Int.self, forKey: .defaultPortStart) ?? d.defaultPortStart
        defaultKeyFile = try c.decodeIfPresent(String.self, forKey: .defaultKeyFile) ?? d.defaultKeyFile
        chat = try c.decodeIfPresent(AIChatGlobalSettings.self, forKey: .chat) ?? d.chat
        modelDefaults = try c.decodeIfPresent([String: AIModelDefaults].self, forKey: .modelDefaults) ?? d.modelDefaults
    }
}

@MainActor
public final class AIStudioSettingsStore: ObservableObject {
    @Published public var settings: AIStudioSettings { didSet { if settings != oldValue { try? store.save(settings) } } }
    private let store: JSONFileStore<AIStudioSettings>

    public init(url: URL? = nil) {
        store = url.map { JSONFileStore<AIStudioSettings>(url: $0) } ?? JSONFileStore<AIStudioSettings>(fileName: "ai-studio-settings.json")
        settings = store.loadOrNil() ?? AIStudioSettings()
    }
}
