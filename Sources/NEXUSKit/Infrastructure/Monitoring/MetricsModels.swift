import Foundation

// Модели метрик. Отсутствие данных = nil, а не ноль (ТЗ §28).

public struct NetworkInterfaceInfo: Codable, Equatable, Sendable {
    public var name: String
    public var state: String?
    public var mac: String?
    public var speedMbps: Int?
    public var mtu: Int?
    public var addresses: [String]
}

/// Неизменяемые сведения о сервере.
public struct SystemInfo: Codable, Equatable, Sendable {
    public var os: String
    public var kernel: String?
    public var architecture: String?
    public var hostname: String?
    public var distribution: String?
    public var cpuModel: String?
    public var logicalCPUs: Int?
    public var physicalCores: Int?
    public var addresses: [String]
    public var hasSystemd: Bool
    public var isRoot: Bool?
    public var tools: [String]
    public var interfaces: [NetworkInterfaceInfo]

    public init(os: String, kernel: String? = nil, architecture: String? = nil, hostname: String? = nil,
                distribution: String? = nil, cpuModel: String? = nil, logicalCPUs: Int? = nil,
                physicalCores: Int? = nil, addresses: [String] = [], hasSystemd: Bool = false,
                isRoot: Bool? = nil, tools: [String] = [], interfaces: [NetworkInterfaceInfo] = []) {
        self.os = os; self.kernel = kernel; self.architecture = architecture; self.hostname = hostname
        self.distribution = distribution; self.cpuModel = cpuModel; self.logicalCPUs = logicalCPUs
        self.physicalCores = physicalCores; self.addresses = addresses; self.hasSystemd = hasSystemd
        self.isRoot = isRoot; self.tools = tools; self.interfaces = interfaces
    }

    public var isLinux: Bool { os == "Linux" }
    public var hasNvidiaSMI: Bool { tools.contains("nvidia-smi") }
    public var primaryAddress: String? { addresses.first }
}

public struct CPUMetrics: Codable, Equatable, Sendable {
    public var usage: Double?          // 0…100, nil — ещё нет двух замеров
    public var user: Double?
    public var system: Double?
    public var iowait: Double?
    public var steal: Double?
    public var idle: Double?
    public var perCore: [Double]
    public var load1: Double?
    public var load5: Double?
    public var load15: Double?
    public var frequencyMHz: Double?
    public var maxFrequencyMHz: Double?
}

public struct MemoryMetrics: Codable, Equatable, Sendable {
    public var total: UInt64
    public var free: UInt64
    public var available: UInt64
    public var buffers: UInt64
    public var cached: UInt64
    public var swapTotal: UInt64
    public var swapFree: UInt64

    public var used: UInt64 { total > available ? total - available : 0 }
    public var swapUsed: UInt64 { swapTotal > swapFree ? swapTotal - swapFree : 0 }
    public var usedFraction: Double { total == 0 ? 0 : Double(used) / Double(total) }
}

public struct InterfaceRate: Codable, Equatable, Sendable {
    public var name: String
    public var rxRate: Double?
    public var txRate: Double?
    public var rxBytes: UInt64
    public var txBytes: UInt64
    public var rxErrors: UInt64
    public var txErrors: UInt64
    public var rxDropped: UInt64
    public var txDropped: UInt64
}

public struct NetworkMetrics: Codable, Equatable, Sendable {
    public var rxRate: Double?
    public var txRate: Double?
    public var rxTotal: UInt64
    public var txTotal: UInt64
    public var interfaces: [InterfaceRate]
    public var establishedConnections: Int?
    public var listeningSockets: Int?
}

public struct FilesystemUsage: Codable, Equatable, Sendable {
    public var device: String
    public var mountPoint: String
    public var type: String?
    public var totalBytes: UInt64
    public var usedBytes: UInt64
    public var availableBytes: UInt64

    public var usedFraction: Double { totalBytes == 0 ? 0 : Double(usedBytes) / Double(totalBytes) }
}

public struct DiskMetrics: Codable, Equatable, Sendable {
    public var filesystems: [FilesystemUsage]
    public var readRate: Double?
    public var writeRate: Double?
    public var iops: Double?
}

public struct GPUMetrics: Codable, Equatable, Sendable {
    public var index: Int
    public var vendor: String
    public var name: String
    public var utilization: Double?
    public var vramUsed: UInt64?
    public var vramTotal: UInt64?
    public var temperature: Double?
    public var powerWatts: Double?
    public var powerLimitWatts: Double?
    public var clockMHz: Double?
    public var memoryClockMHz: Double?

    public init(index: Int, vendor: String, name: String, utilization: Double? = nil, vramUsed: UInt64? = nil, vramTotal: UInt64? = nil, temperature: Double? = nil,
                powerWatts: Double? = nil, powerLimitWatts: Double? = nil, clockMHz: Double? = nil, memoryClockMHz: Double? = nil) {
        self.index = index; self.vendor = vendor; self.name = name; self.utilization = utilization; self.vramUsed = vramUsed; self.vramTotal = vramTotal
        self.temperature = temperature; self.powerWatts = powerWatts; self.powerLimitWatts = powerLimitWatts; self.clockMHz = clockMHz; self.memoryClockMHz = memoryClockMHz
    }

    /// Загрузка для показа. Если драйвер сообщает 0 или не сообщает ничего, а занятая видеопамять известна, процент считается по ней
    /// (занято / всего): `loadFromVRAM` сообщает интерфейсу, что значение расчётное.
    public var loadPercent: Double? {
        if let u = utilization, u > 0 { return u }
        if let used = vramUsed, let total = vramTotal, total > 0, used > 0 { return Double(used) / Double(total) * 100 }
        return utilization
    }
    public var loadFromVRAM: Bool { !((utilization ?? 0) > 0) && loadPercent != utilization }
}

public struct TemperatureReading: Codable, Equatable, Sendable {
    public enum Group: String, Codable, Sendable { case cpu, gpu, other }
    public var label: String
    public var celsius: Double
    public var group: Group
}

public struct ProcessEntry: Codable, Equatable, Sendable {
    public var pid: Int
    public var user: String
    public var cpu: Double
    public var memory: Double
    public var rssBytes: UInt64
    public var elapsedSeconds: Int?
    public var state: String
    public var command: String

    public init(pid: Int, user: String, cpu: Double, memory: Double, rssBytes: UInt64,
                elapsedSeconds: Int?, state: String, command: String) {
        self.pid = pid; self.user = user; self.cpu = cpu; self.memory = memory; self.rssBytes = rssBytes
        self.elapsedSeconds = elapsedSeconds; self.state = state; self.command = command
    }
}

/// Результат одного опроса, готовый к показу.
public struct MetricSnapshot: Codable, Equatable, Sendable {
    public var timestamp: Date
    public var uptime: Double?
    public var cpu: CPUMetrics?
    public var memory: MemoryMetrics?
    public var network: NetworkMetrics?
    public var disk: DiskMetrics?
    /// nil — не удалось получить; [] — видеокарты не обнаружены.
    public var gpus: [GPUMetrics]?
    public var gpuNote: String?
    public var temperatures: [TemperatureReading]?
    public var topCPU: [ProcessEntry]?
    public var topMemory: [ProcessEntry]?
    public var interfaces: [NetworkInterfaceInfo]?

    public init(timestamp: Date, uptime: Double? = nil, cpu: CPUMetrics? = nil, memory: MemoryMetrics? = nil,
                network: NetworkMetrics? = nil, disk: DiskMetrics? = nil, gpus: [GPUMetrics]? = nil,
                gpuNote: String? = nil, temperatures: [TemperatureReading]? = nil, topCPU: [ProcessEntry]? = nil,
                topMemory: [ProcessEntry]? = nil, interfaces: [NetworkInterfaceInfo]? = nil) {
        self.timestamp = timestamp; self.uptime = uptime; self.cpu = cpu; self.memory = memory
        self.network = network; self.disk = disk; self.gpus = gpus; self.gpuNote = gpuNote
        self.temperatures = temperatures; self.topCPU = topCPU; self.topMemory = topMemory
        self.interfaces = interfaces
    }

    public var cpuTemperature: Double? {
        temperatures?.filter { $0.group == .cpu }.map(\.celsius).max()
    }
    public var gpuTemperature: Double? {
        gpus?.compactMap(\.temperature).max()
            ?? temperatures?.filter { $0.group == .gpu }.map(\.celsius).max()
    }
}

/// Точка для графиков.
public struct HistoryPoint: Identifiable, Equatable, Sendable {
    public var id: Date { date }
    public var date: Date
    public var cpu: Double?
    public var memory: Double?
    public var gpu: Double?
    public var rx: Double?
    public var tx: Double?
    public var diskRead: Double?
    public var diskWrite: Double?
    public var cpuTemp: Double?
}
