import Foundation

// MARK: - Пути на сервере

/// Пути на удалённом сервере в безопасной для shell записи. «~» раскрывается самой оболочкой сервера ($HOME),
/// остальное экранируется внутри двойных кавычек, поэтому пробелы, $ и кавычки в путях не опасны.
public enum RemotePath {
    /// Допустимый путь: абсолютный или «~/…», без управляющих символов, ограниченной длины.
    public static func isValid(_ s: String) -> Bool {
        guard s.count >= 1, s.count <= 1024, !s.contains("\0"), !s.contains("\n"), !s.contains("\r") else { return false }
        return s == "~" || s.hasPrefix("/") || s.hasPrefix("~/")
    }

    /// Значение для вставки в скрипт: `"$HOME/Models/GPT"` или `"/opt/x y"`.
    public static func shell(_ s: String) -> String {
        func dq(_ t: String) -> String {
            var o = ""
            for ch in t {
                if ch == "\\" || ch == "\"" || ch == "$" || ch == "`" { o.append("\\") }
                o.append(ch)
            }
            return o
        }
        if s == "~" { return "\"$HOME\"" }
        if s.hasPrefix("~/") { return "\"$HOME/" + dq(String(s.dropFirst(2))) + "\"" }
        return "\"" + dq(s) + "\""
    }

    public static func join(_ dir: String, _ name: String) -> String { dir.hasSuffix("/") ? dir + name : dir + "/" + name }
}

// MARK: - Профиль запуска модели

/// Всё, что нужно для запуска одной модели через llama-server. Ничего не зашито в код: значения по умолчанию
/// соответствуют проверенной конфигурации GPT-OSS-20B и редактируются в настройках раздела.
public struct AIModelProfile: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var binaryPath: String
    public var cliPath: String
    public var modelsRoot: String
    public var modelDir: String
    public var modelFile: String
    public var host: String
    public var port: Int
    public var apiKeyFile: String
    public var gpuLayers: Int
    public var contextSize: Int
    public var batchSize: Int
    public var ubatchSize: Int
    public var threads: Int
    public var threadsBatch: Int?
    public var cacheTypeK: String
    public var cacheTypeV: String
    public var extraArgs: [String]
    public var startTimeoutSeconds: Int
    public var stopTimeoutSeconds: Int

    public static let cacheTypes = ["f32", "f16", "bf16", "q8_0", "q5_1", "q5_0", "q4_1", "q4_0"]
    /// Параметры, которыми управляет приложение: в дополнительных аргументах их менять нельзя.
    static let managedFlags: Set<String> = ["-m", "--model", "--host", "--port", "--api-key", "--api-key-file", "-k",
                                            "-ngl", "--n-gpu-layers", "--gpu-layers", "-c", "--ctx-size", "-b", "--batch-size", "-ub", "--ubatch-size",
                                            "-t", "--threads", "-tb", "--threads-batch", "-ctk", "--cache-type-k", "-ctv", "--cache-type-v"]

    public init(id: String = "gpt-oss-20b", name: String = "GPT-OSS-20B", host: String = "127.0.0.1") {
        self.id = id; self.name = name
        binaryPath = "~/Projects/llama.cpp/build/bin/llama-server"
        cliPath = "~/Projects/llama.cpp/build/bin/llama-cli"
        modelsRoot = "~/Models"
        modelDir = "~/Models/GPT-OSS-20B"
        modelFile = "gpt-oss-20b-MXFP4.gguf"
        self.host = host
        port = 9931
        apiKeyFile = "~/.config/llama-server/api-key"
        gpuLayers = 7; contextSize = 16384; batchSize = 128; ubatchSize = 64; threads = 6; threadsBatch = nil
        cacheTypeK = "q8_0"; cacheTypeV = "q8_0"
        extraArgs = []
        startTimeoutSeconds = 240; stopTimeoutSeconds = 30
    }

    public var modelPath: String { RemotePath.join(modelDir, modelFile) }

    /// Каталог состояния на сервере: PID, журнал, метаданные. Свой для каждого профиля, поэтому экземпляры не пересекаются.
    public var stateDir: String { "~/.local/share/nexus-ai/\(id)" }

    /// Ошибка заполнения (nil — всё верно).
    public var validationError: String? {
        if id.isEmpty || id.count > 32 || !id.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isLowercase || ("0"..."9").contains(Character($0)) || $0 == "-") }) { return L10n.t("ai.profile.error.id") }
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return L10n.t("ai.profile.error.name") }
        for (title, v) in [("llama-server", binaryPath), ("llama-cli", cliPath), (L10n.t("ai.profile.modelsRoot"), modelsRoot), (L10n.t("ai.profile.modelDir"), modelDir), (L10n.t("ai.profile.apiKeyFile"), apiKeyFile)] where !RemotePath.isValid(v) {
            return L10n.t("ai.profile.error.path", title)
        }
        if modelFile.isEmpty || modelFile.contains("/") || modelFile.contains("\0") || modelFile.contains("\n") { return L10n.t("ai.profile.error.modelFile") }
        if !Self.isValidHost(host) { return L10n.t("ai.profile.error.host") }
        if !(1...65535).contains(port) { return L10n.t("ai.profile.error.port") }
        if !(0...999).contains(gpuLayers) { return L10n.t("ai.profile.error.ngl") }
        if !(128...4_194_304).contains(contextSize) { return L10n.t("ai.profile.error.ctx") }
        if !(1...65536).contains(batchSize) || !(1...65536).contains(ubatchSize) { return L10n.t("ai.profile.error.batch") }
        if ubatchSize > batchSize { return L10n.t("ai.profile.error.ubatch") }
        if !(0...512).contains(threads) { return L10n.t("ai.profile.error.threads") }
        if let tb = threadsBatch, !(1...512).contains(tb) { return L10n.t("ai.profile.error.threads") }
        if !Self.cacheTypes.contains(cacheTypeK) || !Self.cacheTypes.contains(cacheTypeV) { return L10n.t("ai.profile.error.cache") }
        if !(10...3600).contains(startTimeoutSeconds) || !(3...300).contains(stopTimeoutSeconds) { return L10n.t("ai.profile.error.timeouts") }
        for a in extraArgs {
            if a.isEmpty || a.contains("\0") || a.contains("\n") || a.count > 256 { return L10n.t("ai.profile.error.extra") }
            if Self.managedFlags.contains(a) || Self.managedFlags.contains(where: { a.hasPrefix($0 + "=") }) { return L10n.t("ai.profile.error.extraManaged", a) }
        }
        return nil
    }

    /// Имя узла или IP: буквы, цифры, «.», «-», «:» (IPv6).
    public static func isValidHost(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 253 && s.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains(Character($0)) || ".-:".unicodeScalars.contains($0)) }
    }

    /// Адрес для проверок с самого сервера: «слушать везде» проверяется через loopback.
    public var probeHost: String { host == "0.0.0.0" || host == "::" || host == "*" ? "127.0.0.1" : host }
    public var baseURL: String { "http://\(host.contains(":") ? "[\(host)]" : host):\(port)" }

    /// Аргументы llama-server в порядке запуска (без самого исполняемого файла). Путь модели — отдельным значением.
    public func arguments() -> [String] {
        var a = ["-m", modelPath, "--host", host, "--port", String(port), "-ngl", String(gpuLayers), "-c", String(contextSize),
                 "-b", String(batchSize), "-ub", String(ubatchSize)]
        if threads > 0 { a += ["-t", String(threads)] }   // 0 — не передавать: llama.cpp выберет сам
        if let tb = threadsBatch { a += ["-tb", String(tb)] }
        a += ["-ctk", cacheTypeK, "-ctv", cacheTypeV, "--api-key-file", apiKeyFile]
        return a + extraArgs
    }

    /// Команда для показа пользователю (как в проверенной конфигурации). Секретов в ней нет: только путь к файлу ключа.
    public var displayCommand: String {
        func q(_ s: String) -> String { s.contains(" ") || s.contains("'") ? ShellQuote.quote(s) : s }
        return "cd \(q(modelDir)) && \(q(binaryPath)) " + arguments().map(q).joined(separator: " ")
    }
}

// MARK: - Состояние процесса модели

public enum AIModelState: Equatable, Sendable {
    case stopped
    /// Процесс запущен, но API ещё не отвечает «готов» (идёт загрузка модели).
    case starting
    case running
    case error(String)
    /// Процесс с тем же исполняемым файлом и портом запущен не приложением.
    case external(pid: Int)

    public var title: String {
        switch self {
        case .stopped: return L10n.t("ai.state.stopped")
        case .starting: return L10n.t("ai.state.starting")
        case .running: return L10n.t("ai.state.running")
        case .error: return L10n.t("ai.state.error")
        case .external: return L10n.t("ai.state.external")
        }
    }
}

public struct AIProcessInfo: Equatable, Sendable {
    public var pid: Int
    public var uptimeSeconds: Int?
    public var rssBytes: UInt64?
    public var cpuPercent: Double?
    public var threads: Int?

    public init(pid: Int, uptimeSeconds: Int?, rssBytes: UInt64?, cpuPercent: Double?, threads: Int?) {
        self.pid = pid; self.uptimeSeconds = uptimeSeconds; self.rssBytes = rssBytes; self.cpuPercent = cpuPercent; self.threads = threads
    }
}

public enum AIHealth: Equatable, Sendable {
    case ok
    /// 503: «Loading model».
    case loading
    case unauthorized
    case unreachable
    case error(Int)
}

public struct AIGPUSample: Equatable, Sendable, Identifiable {
    public var index: Int
    public var name: String
    public var utilization: Double?
    public var memoryUtilization: Double?
    public var memoryUsedMiB: Double?
    public var memoryTotalMiB: Double?
    public var temperature: Double?
    public var powerWatts: Double?
    public var powerLimitWatts: Double?
    public var graphicsClockMHz: Double?
    public var memoryClockMHz: Double?
    public var pState: String?
    public var id: Int { index }

    public init(index: Int, name: String, utilization: Double?, memoryUtilization: Double?, memoryUsedMiB: Double?, memoryTotalMiB: Double?, temperature: Double?,
                powerWatts: Double?, powerLimitWatts: Double?, graphicsClockMHz: Double?, memoryClockMHz: Double?, pState: String?) {
        self.index = index; self.name = name; self.utilization = utilization; self.memoryUtilization = memoryUtilization; self.memoryUsedMiB = memoryUsedMiB
        self.memoryTotalMiB = memoryTotalMiB; self.temperature = temperature; self.powerWatts = powerWatts; self.powerLimitWatts = powerLimitWatts
        self.graphicsClockMHz = graphicsClockMHz; self.memoryClockMHz = memoryClockMHz; self.pState = pState
    }

    public var memoryFreeMiB: Double? {
        guard let u = memoryUsedMiB, let t = memoryTotalMiB else { return nil }
        return max(0, t - u)
    }
    public var memoryPercent: Double? {
        guard let u = memoryUsedMiB, let t = memoryTotalMiB, t > 0 else { return nil }
        return u / t * 100
    }

    /// Загрузка для показа: значение драйвера, а если он сообщает 0 или ничего — процент занятой видеопамяти (расчёт приложения).
    public var loadPercent: Double? {
        if let u = utilization, u > 0 { return u }
        if let u = memoryUsedMiB, u > 0, let m = memoryPercent { return m }
        return utilization
    }
    public var loadFromVRAM: Bool { !((utilization ?? 0) > 0) && loadPercent != utilization }
    /// Загрузка контроллера памяти: если драйвер сообщает 0, считается по занятому объёму.
    public var memoryLoadPercent: Double? {
        if let m = memoryUtilization, m > 0 { return m }
        return memoryPercent ?? memoryUtilization
    }
}

public struct AIMemorySample: Equatable, Sendable {
    public var total: UInt64
    public var free: UInt64
    public var available: UInt64
    public var buffers: UInt64
    public var cached: UInt64
    public var swapTotal: UInt64
    public var swapFree: UInt64

    public init(total: UInt64, free: UInt64, available: UInt64, buffers: UInt64, cached: UInt64, swapTotal: UInt64, swapFree: UInt64) {
        self.total = total; self.free = free; self.available = available; self.buffers = buffers; self.cached = cached; self.swapTotal = swapTotal; self.swapFree = swapFree
    }

    /// Занято приложениями: всего минус доступное. Кэш файлов в «занято» не входит: ядро отдаёт его по первому требованию.
    public var used: UInt64 { total > available ? total - available : 0 }
    public var usedPercent: Double { total == 0 ? 0 : Double(used) / Double(total) * 100 }
    public var swapUsed: UInt64 { swapTotal > swapFree ? swapTotal - swapFree : 0 }
}

public struct AISnapshot: Equatable, Sendable {
    public var date: Date
    public var cpuTotal: Double?
    public var cpuPerCore: [Double]
    public var loadAverage: (Double, Double, Double)?
    public var cpuFrequencyMHz: Double?
    public var memory: AIMemorySample?
    public var gpus: [AIGPUSample]
    /// nil — nvidia-smi работает; иначе причина отсутствия данных GPU.
    public var gpuProblem: String?
    public var process: AIProcessInfo?
    public var processVRAMMiB: Double?
    public var managedPID: Int?
    public var externalPID: Int?
    public var portListening: Bool
    public var health: AIHealth
    public var uptimeSeconds: Double?
    /// Последние строки журнала, если процесс не запущен (для понятной причины ошибки).
    public var logTail: [String]

    public init(date: Date, cpuTotal: Double?, cpuPerCore: [Double], loadAverage: (Double, Double, Double)?, cpuFrequencyMHz: Double?, memory: AIMemorySample?,
                gpus: [AIGPUSample], gpuProblem: String?, process: AIProcessInfo?, processVRAMMiB: Double?, managedPID: Int?, externalPID: Int?,
                portListening: Bool, health: AIHealth, uptimeSeconds: Double?, logTail: [String]) {
        self.date = date; self.cpuTotal = cpuTotal; self.cpuPerCore = cpuPerCore; self.loadAverage = loadAverage; self.cpuFrequencyMHz = cpuFrequencyMHz
        self.memory = memory; self.gpus = gpus; self.gpuProblem = gpuProblem; self.process = process; self.processVRAMMiB = processVRAMMiB
        self.managedPID = managedPID; self.externalPID = externalPID; self.portListening = portListening; self.health = health
        self.uptimeSeconds = uptimeSeconds; self.logTail = logTail
    }

    public static func == (a: AISnapshot, b: AISnapshot) -> Bool {
        a.date == b.date && a.cpuTotal == b.cpuTotal && a.cpuPerCore == b.cpuPerCore && a.memory == b.memory && a.gpus == b.gpus
            && a.process == b.process && a.managedPID == b.managedPID && a.health == b.health && a.portListening == b.portListening
    }
}

// MARK: - Проверки перед запуском

public struct AIPreflightCheck: Identifiable, Equatable, Sendable {
    public enum Status: String, Sendable { case ok, warn, fail }
    public var key: String
    public var status: Status
    public var message: String
    public var id: String { key }
    public init(key: String, status: Status, message: String) { self.key = key; self.status = status; self.message = message }
}

// MARK: - Результаты тестов API

public struct AITestResult: Equatable, Sendable {
    public init(ok: Bool, httpCode: Int, totalSeconds: Double, promptTokens: Int? = nil, completionTokens: Int? = nil, promptPerSecond: Double? = nil,
                generationPerSecond: Double? = nil, finishReason: String? = nil, content: String = "", reasoning: String = "", error: String? = nil) {
        self.ok = ok; self.httpCode = httpCode; self.totalSeconds = totalSeconds; self.promptTokens = promptTokens; self.completionTokens = completionTokens
        self.promptPerSecond = promptPerSecond; self.generationPerSecond = generationPerSecond; self.finishReason = finishReason
        self.content = content; self.reasoning = reasoning; self.error = error
    }

    public var ok: Bool
    public var httpCode: Int
    public var totalSeconds: Double
    public var promptTokens: Int?
    public var completionTokens: Int?
    public var promptPerSecond: Double?
    public var generationPerSecond: Double?
    public var finishReason: String?
    public var content: String
    public var reasoning: String
    public var error: String?
}

public struct AIBenchmarkResult: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var date: Date
    public var profileName: String
    public var parameters: [String: String]
    public var note: String
    public var ok: Bool
    public var error: String?
    public var promptTokens: Int?
    public var generatedTokens: Int?
    public var promptPerSecond: Double?
    public var generationPerSecond: Double?
    public var promptSeconds: Double?
    public var generationSeconds: Double?
    public var totalSeconds: Double?
    public var peakVRAMMiB: Double?
    public var peakRAMBytes: UInt64?
    public var peakProcessRSSBytes: UInt64?
    public var maxGPUTemperature: Double?

    public init(id: UUID = UUID(), date: Date = Date(), profileName: String, parameters: [String: String], note: String = "", ok: Bool) {
        self.id = id; self.date = date; self.profileName = profileName; self.parameters = parameters; self.note = note; self.ok = ok
    }
}

/// Параметры llama.cpp, участвующие в тестах: имя флага → значение.
public extension AIModelProfile {
    var benchmarkParameters: [String: String] {
        var p = ["-t": String(threads), "-ngl": String(gpuLayers), "-c": String(contextSize), "-b": String(batchSize),
                 "-ub": String(ubatchSize), "-ctk": cacheTypeK, "-ctv": cacheTypeV]
        if let tb = threadsBatch { p["-tb"] = String(tb) }
        return p
    }

    /// Копия профиля с изменённым параметром (для перебора значений). nil — параметр неизвестен или значение неверно.
    func with(flag: String, value: String) -> AIModelProfile? {
        var p = self
        switch flag {
        case "-t": guard let v = Int(value) else { return nil }; p.threads = v
        case "-tb": guard let v = Int(value) else { return nil }; p.threadsBatch = v
        case "-ngl": guard let v = Int(value) else { return nil }; p.gpuLayers = v
        case "-c": guard let v = Int(value) else { return nil }; p.contextSize = v
        case "-b": guard let v = Int(value) else { return nil }; p.batchSize = v
        case "-ub": guard let v = Int(value) else { return nil }; p.ubatchSize = v
        case "-ctk": p.cacheTypeK = value
        case "-ctv": p.cacheTypeV = value
        default: return nil
        }
        return p.validationError == nil ? p : nil
    }

    static let benchmarkFlags = ["-t", "-tb", "-ngl", "-c", "-b", "-ub", "-ctk", "-ctv"]
}
