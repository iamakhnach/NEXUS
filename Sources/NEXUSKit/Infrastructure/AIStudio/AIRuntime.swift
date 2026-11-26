import Foundation

/// Что умеет runtime. Интерфейс показывает и отправляет только поддерживаемое: например, параметры чата,
/// которых runtime не знает, не выводятся «как будто работающие».
public struct AIRuntimeCapabilities: Equatable, Sendable {
    public var streaming: Bool
    public var temperature: Bool
    public var topP: Bool
    public var maxTokens: Bool
    /// Отдаёт сведения о загруженной модели (/props).
    public var loadedModelInfo: Bool
    /// В ответе есть фактические тайминги (скорость обработки и генерации).
    public var timingsInResponse: Bool
    public var deviceList: Bool
    /// Дополнительные параметры генерации (по умолчанию не поддерживаются: включаются только там, где источник подтверждён).
    public var topK: Bool = false
    public var repeatPenalty: Bool = false
    public var stop: Bool = false
    public var seed: Bool = false

    public init(streaming: Bool, temperature: Bool, topP: Bool, maxTokens: Bool, loadedModelInfo: Bool, timingsInResponse: Bool, deviceList: Bool,
                topK: Bool = false, repeatPenalty: Bool = false, stop: Bool = false, seed: Bool = false) {
        self.streaming = streaming; self.temperature = temperature; self.topP = topP; self.maxTokens = maxTokens; self.loadedModelInfo = loadedModelInfo
        self.timingsInResponse = timingsInResponse; self.deviceList = deviceList; self.topK = topK; self.repeatPenalty = repeatPenalty; self.stop = stop; self.seed = seed
    }
}

public struct AIParamDescriptor: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case int(min: Int, max: Int), choice([String])
        /// Ключ без значения (например, `--metrics`): включён, если в конфигурации стоит «on».
        case flag
    }
    public var flag: String
    public var titleKey: String
    public var kind: Kind
    /// Значение, которое подставляется в новую конфигурацию; nil — параметр не передаётся runtime, пока его не задали.
    public var defaultValue: String?
    public var id: String { flag }
}

public enum AIRuntimeError: Error, LocalizedError, Equatable {
    case invalid(String)
    public var errorDescription: String? { if case .invalid(let m) = self { return m }; return nil }
}

/// Способ запуска и опроса моделей. Общая логика (каталог, экземпляры, чат) работает через этот интерфейс и не знает,
/// какие именно флаги и скрипты стоят за конкретным runtime.
public protocol AIRuntime: Sendable {
    var kind: AIRuntimeKind { get }
    var capabilities: AIRuntimeCapabilities { get }
    /// Параметры конфигурации запуска, которые понимает runtime.
    var parameters: [AIParamDescriptor] { get }
    /// Значения для новой конфигурации (из схемы параметров).
    func defaultValues() -> [String: String]
    /// Описание запуска экземпляра: исполняемый файл, каталог запуска, аргументы без секретов, порт, файл ключа.
    func launchSpec(instance: AIInstance, artifact: AIModelArtifact, config: AILaunchConfig, install: AIRuntimeInstall) throws -> AILaunchSpec
    /// Поиск установленного runtime на сервере (без запуска моделей).
    func discoverScript(extraDirectories: [String]) -> String
    func parseDiscovery(_ output: String) -> [String]
    /// Версия и устройства. Возвращает обновлённую запись о runtime.
    func detect(_ install: AIRuntimeInstall, runner: AdminRunner) async -> (install: AIRuntimeInstall, devices: AIParser.DevicesReport?)
}

/// Описание запуска, не зависящее от runtime. Внутри — проверенный набор скриптов управления процессом.
public struct AILaunchSpec: Equatable, Sendable {
    /// Профиль для скриптов управления процессом (идентичность процесса, замок, журнал, остановка).
    var process: AIModelProfile
    public var executable: String { process.binaryPath }
    public var port: Int { process.port }
    /// Каталог состояния экземпляра на сервере (PID, журнал).
    public var stateDirectory: String { process.stateDir }
    public var workingDirectory: String { process.modelDir }
    public var arguments: [String] { process.arguments() }
    public var displayCommand: String { process.displayCommand }
    public var startTimeoutSeconds: Int { process.startTimeoutSeconds }
    public var stopTimeoutSeconds: Int { process.stopTimeoutSeconds }
}

public enum AIRuntimes {
    public static let implemented: [AIRuntime] = [LlamaCppRuntime()]
    public static func runtime(for kind: AIRuntimeKind) -> AIRuntime {
        implemented.first { $0.kind == kind } ?? LlamaCppRuntime()
    }
}

// MARK: - llama.cpp

public struct LlamaCppRuntime: AIRuntime {
    public init() {}
    public var kind: AIRuntimeKind { .llamaCpp }

    public var capabilities: AIRuntimeCapabilities {
        AIRuntimeCapabilities(streaming: true, temperature: true, topP: true, maxTokens: true, loadedModelInfo: true, timingsInResponse: true, deviceList: true, topK: true, repeatPenalty: true, stop: true, seed: true)
    }

    public var parameters: [AIParamDescriptor] {
        let cache = AIModelProfile.cacheTypes
        return [
            AIParamDescriptor(flag: "-ngl", titleKey: "ai.profile.ngl", kind: .int(min: 0, max: 999), defaultValue: "0"),
            AIParamDescriptor(flag: "-c", titleKey: "ai.profile.ctx", kind: .int(min: 128, max: 4_194_304), defaultValue: "4096"),
            AIParamDescriptor(flag: "-b", titleKey: "ai.profile.batch", kind: .int(min: 1, max: 65536), defaultValue: "2048"),
            AIParamDescriptor(flag: "-ub", titleKey: "ai.profile.ubatch", kind: .int(min: 1, max: 65536), defaultValue: "512"),
            AIParamDescriptor(flag: "-t", titleKey: "ai.profile.threads", kind: .int(min: 1, max: 512), defaultValue: nil),
            AIParamDescriptor(flag: "-tb", titleKey: "ai.profile.threadsBatch", kind: .int(min: 1, max: 512), defaultValue: nil),
            AIParamDescriptor(flag: "-ctk", titleKey: "ai.studio.param.ctk", kind: .choice(cache), defaultValue: "f16"),
            AIParamDescriptor(flag: "-ctv", titleKey: "ai.studio.param.ctv", kind: .choice(cache), defaultValue: "f16"),
            // Метрики runtime (/metrics): включены по умолчанию во всех конфигурациях (в том числе прежних); отключаются явным значением «off».
            AIParamDescriptor(flag: "--metrics", titleKey: "ai.studio.param.metrics", kind: .flag, defaultValue: "on"),
        ]
    }

    public func defaultValues() -> [String: String] {
        var v: [String: String] = [:]
        // Ключи, включённые по умолчанию (--metrics), в конфигурацию не записываются: отсутствие значения и есть «включено».
        for p in parameters where p.kind != .flag { if let d = p.defaultValue { v[p.flag] = d } }
        return v
    }

    public func launchSpec(instance: AIInstance, artifact: AIModelArtifact, config: AILaunchConfig, install: AIRuntimeInstall) throws -> AILaunchSpec {
        guard config.runtime == kind, install.kind == kind else { throw AIRuntimeError.invalid(L10n.t("ai.studio.error.runtimeMismatch")) }
        for (flag, value) in config.values {
            guard let d = parameters.first(where: { $0.flag == flag }) else { throw AIRuntimeError.invalid(L10n.t("ai.studio.error.unknownParam", flag)) }
            switch d.kind {
            case .int(let lo, let hi): guard let n = Int(value), (lo...hi).contains(n) else { throw AIRuntimeError.invalid(L10n.t("ai.studio.error.paramValue", flag, value)) }
            case .choice(let list): guard list.contains(value) else { throw AIRuntimeError.invalid(L10n.t("ai.studio.error.paramValue", flag, value)) }
            case .flag: guard value == "on" || value == "off" else { throw AIRuntimeError.invalid(L10n.t("ai.studio.error.paramValue", flag, value)) }
            }
        }
        // Значения по умолчанию подставляются только для параметров со значением; ключи (`--metrics`) включаются явно в конфигурации.
        let flagKeys = Set(parameters.filter { $0.kind == .flag }.map(\.flag))
        let values = defaultValues().filter { !flagKeys.contains($0.key) }.merging(config.values) { $1 }
        func int(_ f: String) -> Int? { values[f].flatMap { Int($0) } }
        var p = AIModelProfile(id: instance.id, name: instance.name, host: instance.host)
        p.binaryPath = install.binaryPath
        p.cliPath = install.cliPath
        p.modelDir = artifact.directory
        p.modelFile = artifact.fileName
        p.modelsRoot = artifact.directory
        p.port = instance.port
        p.apiKeyFile = instance.apiKeyFile
        p.gpuLayers = int("-ngl") ?? 0
        p.contextSize = int("-c") ?? 4096
        p.batchSize = int("-b") ?? 2048
        p.ubatchSize = int("-ub") ?? 512
        p.threads = int("-t") ?? 0
        p.threadsBatch = int("-tb")
        p.cacheTypeK = values["-ctk"] ?? "f16"
        p.cacheTypeV = values["-ctv"] ?? "f16"
        p.extraArgs = config.extraArgs
        if values["--metrics"] != "off", !p.extraArgs.contains("--metrics") { p.extraArgs.append("--metrics") }
        p.startTimeoutSeconds = config.startTimeoutSeconds
        p.stopTimeoutSeconds = config.stopTimeoutSeconds
        if let e = p.validationError { throw AIRuntimeError.invalid(e) }
        return AILaunchSpec(process: p)
    }

    /// Ищет llama-server в PATH и типичных каталогах сборки (в каталогах пользователя и переданных явно).
    public func discoverScript(extraDirectories: [String]) -> String {
        let dirs = (extraDirectories + ["~/llama.cpp/build/bin", "~/Projects/llama.cpp/build/bin", "~/src/llama.cpp/build/bin", "/usr/local/bin", "/opt/llama.cpp/bin"])
            .filter { RemotePath.isValid($0) }
        return """
        LC_ALL=C; export LC_ALL
        echo "@@begin"
        if _p=$(command -v llama-server 2>/dev/null); then echo "FOUND|$_p"; fi
        for _d in \(dirs.map { RemotePath.shell($0) }.joined(separator: " ")); do
          [ -x "$_d/llama-server" ] && echo "FOUND|$_d/llama-server"
        done
        echo "@@end"

        """
    }

    public func parseDiscovery(_ output: String) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for line in output.split(separator: "\n") where line.hasPrefix("FOUND|") {
            let path = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            if RemotePath.isValid(path) || path.hasPrefix("/"), seen.insert(path).inserted { out.append(path) }
        }
        return out
    }

    public func detect(_ install: AIRuntimeInstall, runner: AdminRunner) async -> (install: AIRuntimeInstall, devices: AIParser.DevicesReport?) {
        var result = install
        var probe = AIModelProfile(id: "detect", name: "detect", host: "127.0.0.1")
        probe.binaryPath = install.binaryPath
        probe.cliPath = install.cliPath
        do {
            let r = try await runner.run(AIScripts.devices(probe), timeout: 90)
            guard let report = AIParser.parseDevices(r.stdout) else {
                result.lastError = L10n.t("ai.studio.error.detectParse"); return (result, nil)
            }
            let hasBinary = !(Sections.parse(r.stdout)["version"] ?? "NOCMD").contains("NOCMD")
            if !hasBinary {
                result.version = nil
                result.lastError = L10n.t("ai.studio.error.noBinary", install.binaryPath)
            } else {
                result.version = report.versionLine.isEmpty ? nil : report.versionLine
                result.lastError = nil
            }
            result.detectedAt = Date()
            return (result, report)
        } catch {
            result.lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return (result, nil)
        }
    }
}
