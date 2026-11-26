import Foundation

// Универсальная модель данных AI Studio. Файл модели, шаблон запуска, runtime, экземпляр и endpoint — разные сущности:
// один файл модели может иметь много экземпляров, один сервер — много файлов и экземпляров, а endpoint может вовсе
// не принадлежать процессу, запущенному приложением.

/// Способ запуска модели. Реализован только llama.cpp; другие runtime добавляются новым значением и новой реализацией `AIRuntime`.
public enum AIRuntimeKind: String, Codable, CaseIterable, Sendable {
    case llamaCpp

    public var title: String {
        switch self { case .llamaCpp: return "llama.cpp" }
    }
}

public enum AIModelFormat: String, Codable, Sendable {
    case gguf
    public var title: String { rawValue.uppercased() }
}

/// Метаданные файла модели. Заполняются только тем, что реально прочитано из файла.
public struct AIModelMetadata: Codable, Equatable, Sendable {
    public var architecture: String?
    public var displayName: String?
    /// Например «Q4_K_M», «MXFP4».
    public var quantization: String?
    public var contextLength: Int?
    /// Метка размера из файла, например «20B».
    public var sizeLabel: String?
    public var blockCount: Int?
    public var fileTypeCode: Int?

    public init(architecture: String? = nil, displayName: String? = nil, quantization: String? = nil, contextLength: Int? = nil,
                sizeLabel: String? = nil, blockCount: Int? = nil, fileTypeCode: Int? = nil) {
        self.architecture = architecture; self.displayName = displayName; self.quantization = quantization
        self.contextLength = contextLength; self.sizeLabel = sizeLabel; self.blockCount = blockCount; self.fileTypeCode = fileTypeCode
    }
}

/// Файл модели на конкретном сервере.
public struct AIModelArtifact: Codable, Identifiable, Equatable, Sendable {
    public enum Source: String, Codable, Sendable { case discovered, manual }

    /// Стабильный идентификатор по пути: повторное обнаружение не создаёт дубликатов.
    public var id: String
    public var serverID: UUID
    public var path: String
    public var format: AIModelFormat
    public var sizeBytes: UInt64?
    public var modifiedAt: Date?
    public var metadata: AIModelMetadata?
    /// Причина, по которой метаданные не прочитаны (файл повреждён, не GGUF, нет доступа).
    public var metadataError: String?
    public var source: Source
    /// Файл больше не найден при последнем обновлении каталога.
    public var missing: Bool

    public init(serverID: UUID, path: String, format: AIModelFormat = .gguf, sizeBytes: UInt64? = nil, modifiedAt: Date? = nil,
                metadata: AIModelMetadata? = nil, metadataError: String? = nil, source: Source = .discovered, missing: Bool = false) {
        self.id = Self.makeID(path)
        self.serverID = serverID; self.path = path; self.format = format; self.sizeBytes = sizeBytes; self.modifiedAt = modifiedAt
        self.metadata = metadata; self.metadataError = metadataError; self.source = source; self.missing = missing
    }

    public static func makeID(_ path: String) -> String {
        // FNV-1a 64: идентификатор короткий и детерминированный (криптостойкость не нужна).
        var h: UInt64 = 0xcbf29ce484222325
        for b in path.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return "m-" + String(h, radix: 16)
    }

    public var directory: String { (path as NSString).deletingLastPathComponent }
    public var fileName: String { (path as NSString).lastPathComponent }
    public var name: String { metadata?.displayName ?? (fileName as NSString).deletingPathExtension }
}

/// Установленный runtime на сервере.
public struct AIRuntimeInstall: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var serverID: UUID
    public var kind: AIRuntimeKind
    public var name: String
    public var binaryPath: String
    /// Вспомогательная утилита (для llama.cpp — llama-cli: список устройств).
    public var cliPath: String
    public var version: String?
    public var detectedAt: Date?
    public var lastError: String?

    public init(id: String, serverID: UUID, kind: AIRuntimeKind, name: String, binaryPath: String, cliPath: String, version: String? = nil, detectedAt: Date? = nil, lastError: String? = nil) {
        self.id = id; self.serverID = serverID; self.kind = kind; self.name = name; self.binaryPath = binaryPath; self.cliPath = cliPath
        self.version = version; self.detectedAt = detectedAt; self.lastError = lastError
    }
}

/// Конфигурация запуска — самостоятельный шаблон, не часть карточки модели. Значения хранятся по именам параметров runtime
/// (для llama.cpp — «-ngl», «-c» и т. д.); набор допустимых параметров определяет `AIRuntime`.
public struct AILaunchConfig: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var runtime: AIRuntimeKind
    public var values: [String: String]
    public var extraArgs: [String]
    public var startTimeoutSeconds: Int
    public var stopTimeoutSeconds: Int

    public init(id: String, name: String, runtime: AIRuntimeKind = .llamaCpp, values: [String: String] = [:], extraArgs: [String] = [],
                startTimeoutSeconds: Int = 240, stopTimeoutSeconds: Int = 30) {
        self.id = id; self.name = name; self.runtime = runtime; self.values = values; self.extraArgs = extraArgs
        self.startTimeoutSeconds = startTimeoutSeconds; self.stopTimeoutSeconds = stopTimeoutSeconds
    }
}

/// Экземпляр модели: файл модели × конфигурация × runtime × адрес. Идентификатор экземпляра = имя каталога состояния на сервере.
public struct AIInstance: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var serverID: UUID
    public var artifactID: String
    public var configID: String
    public var runtimeID: String
    public var host: String
    public var port: Int
    public var apiKeyFile: String
    public var createdAt: Date

    public init(id: String, name: String, serverID: UUID, artifactID: String, configID: String, runtimeID: String, host: String, port: Int, apiKeyFile: String, createdAt: Date = Date()) {
        self.id = id; self.name = name; self.serverID = serverID; self.artifactID = artifactID; self.configID = configID
        self.runtimeID = runtimeID; self.host = host; self.port = port; self.apiKeyFile = apiKeyFile
        self.createdAt = Date(timeIntervalSince1970: createdAt.timeIntervalSince1970.rounded(.down))   // хранится с точностью до секунды
    }

    /// Endpoint, созданный вместе с экземпляром.
    public var endpointID: String { "ep-" + id }
}

/// API-подключение. Не обязано принадлежать экземпляру: можно подключить уже работающий сервер.
public struct AIEndpoint: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case llamaCpp, openAICompatible
        public var title: String { self == .llamaCpp ? "llama.cpp" : "OpenAI-совместимый" }
    }
    /// Как приложение достаёт до API: напрямую с Mac или через SSH (curl на сервере).
    public enum Access: String, Codable, Sendable { case direct, viaSSH }

    public var id: String
    public var name: String
    public var serverID: UUID?
    public var kind: Kind
    public var baseURL: String
    public var access: Access
    /// Имя записи в Keychain (`ai.endpoint.<id>`); сам ключ в реестре не хранится.
    public var keyAccount: String?
    /// Файл ключа на сервере (для доступа через SSH): ключ читается самим сервером и в приложение не попадает.
    public var remoteKeyFile: String?
    /// Экземпляр, которому принадлежит endpoint (nil — внешний API).
    public var instanceID: String?
    public var cachedModels: [String]

    public init(id: String, name: String, serverID: UUID?, kind: Kind, baseURL: String, access: Access = .direct, keyAccount: String? = nil, remoteKeyFile: String? = nil, instanceID: String? = nil, cachedModels: [String] = []) {
        self.id = id; self.name = name; self.serverID = serverID; self.kind = kind; self.baseURL = baseURL; self.access = access
        self.keyAccount = keyAccount; self.remoteKeyFile = remoteKeyFile; self.instanceID = instanceID; self.cachedModels = cachedModels
    }
}

/// Все данные AI Studio одного сервера. Хранится одним файлом; версия схемы позволяет мигрировать.
public struct AIStudioRegistry: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public var version: Int
    public var runtimes: [AIRuntimeInstall]
    public var artifacts: [AIModelArtifact]
    public var configs: [AILaunchConfig]
    public var instances: [AIInstance]
    public var endpoints: [AIEndpoint]
    /// Пути поиска моделей на этом сервере.
    public var searchPaths: [String]
    public var migratedFromLegacy: Bool

    public init(version: Int = AIStudioRegistry.currentVersion, runtimes: [AIRuntimeInstall] = [], artifacts: [AIModelArtifact] = [], configs: [AILaunchConfig] = [],
                instances: [AIInstance] = [], endpoints: [AIEndpoint] = [], searchPaths: [String] = [], migratedFromLegacy: Bool = false) {
        self.version = version; self.runtimes = runtimes; self.artifacts = artifacts; self.configs = configs
        self.instances = instances; self.endpoints = endpoints; self.searchPaths = searchPaths; self.migratedFromLegacy = migratedFromLegacy
    }
}
