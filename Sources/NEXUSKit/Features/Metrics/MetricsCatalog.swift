import Foundation

/// Единица измерения ряда: определяет форматирование и общую шкалу графика.
public enum MetricUnit: String, Sendable {
    case percent, bytes, bytesPerSecond, count, perSecond, celsius, watts, megahertz, load

    public func format(_ v: Double) -> String {
        switch self {
        case .percent: return Fmt.percent(v)
        case .bytes: return Fmt.bytes(v.safeUInt64)
        case .bytesPerSecond: return Fmt.rate(v)
        case .count: return Fmt.decimal(v, decimals: 0)
        case .perSecond: return Fmt.decimal(v, decimals: v < 10 ? 2 : 0) + " " + L10n.t("unit.perSec")
        case .celsius: return Fmt.temperature(v)
        case .watts: return Fmt.power(v)
        case .megahertz: return Fmt.frequency(mhz: v)
        case .load: return Fmt.decimal(v, decimals: 2)
        }
    }

    /// Подпись оси (короткая).
    public func axisLabel(_ v: Double) -> String {
        switch self {
        case .percent: return Fmt.percentWhole(v)
        case .count: return Fmt.decimal(v, decimals: 0)
        case .load: return Fmt.decimal(v, decimals: 1)
        default: return format(v)
        }
    }

    public var fixedDomain: ClosedRange<Double>? { self == .percent ? 0...100 : nil }
}

public struct SeriesKey: Hashable, Sendable, Codable {
    public var name: String
    public var label: String
    public init(_ name: String, _ label: String = "") { self.name = name; self.label = label }
}

/// Описание одного ряда на графике.
public struct SeriesSpec: Identifiable, Hashable, Sendable {
    public var key: SeriesKey
    public var unit: MetricUnit
    public var defaultOn: Bool
    /// Порог «высокой нагрузки» (например, 90 %). nil — не подсвечивать.
    public var highThreshold: Double?
    /// Префикс группы для режима сравнения («Диски · Чтение»), чтобы названия были однозначны.
    public var prefix: String? = nil
    public var id: SeriesKey { key }

    public var title: String {
        let base = L10n.t("metrics.series.\(key.name)")
        let named = key.label.isEmpty ? base : "\(base) · \(key.label)"
        return prefix.map { "\($0) · \(named)" } ?? named
    }
}

/// График: набор рядов с одной единицей.
public struct ChartSpec: Identifiable, Hashable, Sendable {
    public var id: String
    public var titleKey: String
    public var unit: MetricUnit
    public var series: [SeriesSpec]
    /// Ряды ядер доступны только в подробном слое: показываются по выбору.
    public var rawOnly: Bool = false
    public var title: String { L10n.t(titleKey) }
}

public enum MetricGroup: String, CaseIterable, Identifiable, Codable, Sendable {
    case cpu, memory, gpu, disk, network, temperature, compare
    public var id: String { rawValue }
    public var title: String { L10n.t("metrics.group.\(rawValue)") }
}

/// Какие графики показывать для группы, исходя из рядов, которые реально есть у агента.
public enum MetricsCatalog {
    private static func spec(_ name: String, _ label: String = "", _ unit: MetricUnit, on: Bool = true,
                             high: Double? = nil) -> SeriesSpec {
        SeriesSpec(key: SeriesKey(name, label), unit: unit, defaultOn: on, highThreshold: high)
    }

    /// Фиксированные ряды группы (без меток).
    private static func plain(_ group: MetricGroup) -> [(String, MetricUnit, [SeriesSpec])] {
        switch group {
        case .cpu:
            return [
                ("metrics.chart.cpuUsage", .percent, [
                    spec("cpu.usage", "", .percent, high: 90), spec("cpu.user", "", .percent),
                    spec("cpu.system", "", .percent), spec("cpu.iowait", "", .percent, on: false),
                    spec("cpu.steal", "", .percent, on: false), spec("cpu.idle", "", .percent, on: false)]),
                ("metrics.chart.load", .load, [spec("load.1", "", .load), spec("load.5", "", .load, on: false), spec("load.15", "", .load, on: false)]),
                ("metrics.chart.cpuFreq", .megahertz, [spec("cpu.freq", "", .megahertz)])]
        case .memory:
            return [
                ("metrics.chart.memPct", .percent, [spec("mem.usedPct", "", .percent, high: 90)]),
                ("metrics.chart.memBytes", .bytes, [
                    spec("mem.used", "", .bytes), spec("mem.available", "", .bytes), spec("mem.cached", "", .bytes, on: false),
                    spec("mem.buffers", "", .bytes, on: false), spec("mem.free", "", .bytes, on: false)]),
                ("metrics.chart.swap", .bytes, [spec("swap.used", "", .bytes)])]
        case .disk:
            return [
                ("metrics.chart.diskRate", .bytesPerSecond, [spec("disk.read", "", .bytesPerSecond), spec("disk.write", "", .bytesPerSecond)]),
                ("metrics.chart.iops", .perSecond, [spec("disk.iops", "", .perSecond)])]
        case .network:
            return [
                ("metrics.chart.netRate", .bytesPerSecond, [spec("net.rx", "", .bytesPerSecond), spec("net.tx", "", .bytesPerSecond)]),
                ("metrics.chart.netErrors", .perSecond, [spec("net.err", "", .perSecond), spec("net.drop", "", .perSecond)]),
                ("metrics.chart.conns", .count, [spec("net.conn", "", .count)])]
        case .temperature:
            return [("metrics.chart.tempMain", .celsius, [spec("temp.cpu", "", .celsius, high: 85), spec("temp.gpu", "", .celsius, high: 85)])]
        case .gpu, .compare:
            return []
        }
    }

    /// Ряды с метками: (имя, заголовок графика, единица, по умолчанию включён, порог).
    private static func labelled(_ group: MetricGroup) -> [(String, String, MetricUnit, Bool, Double?)] {
        switch group {
        case .gpu:
            return [("gpu.util", "metrics.chart.gpuUtil", .percent, true, 90), ("gpu.vramPct", "metrics.chart.gpuVram", .percent, true, 95),
                    ("gpu.temp", "metrics.chart.gpuTemp", .celsius, true, 85), ("gpu.power", "metrics.chart.gpuPower", .watts, true, nil),
                    ("gpu.clock", "metrics.chart.gpuClock", .megahertz, true, nil)]
        case .disk:
            return [("fs.usedPct", "metrics.chart.fsUsage", .percent, true, 90)]
        case .network:
            return [("net.if.rx", "metrics.chart.ifRx", .bytesPerSecond, false, nil), ("net.if.tx", "metrics.chart.ifTx", .bytesPerSecond, false, nil)]
        case .temperature:
            return [("temp.sensor", "metrics.chart.sensors", .celsius, false, 85)]
        case .cpu:
            return [("cpu.core", "metrics.chart.cores", .percent, false, 90)]
        default:
            return []
        }
    }

    public static func charts(for group: MetricGroup, available: [AgentMetricInfo]) -> [ChartSpec] {
        let have = Set(available.map { SeriesKey($0.name, $0.label) })
        var result: [ChartSpec] = []
        for (titleKey, unit, specs) in plain(group) {
            let present = specs.filter { have.contains($0.key) }
            if !present.isEmpty { result.append(ChartSpec(id: titleKey, titleKey: titleKey, unit: unit, series: present)) }
        }
        for (name, titleKey, unit, on, high) in labelled(group) {
            let labels = available.filter { $0.name == name }.map(\.label).sorted { naturalLess($0, $1) }
            if labels.isEmpty { continue }
            let series = labels.enumerated().map { i, l in
                SeriesSpec(key: SeriesKey(name, l), unit: unit, defaultOn: on || i == 0 && group != .cpu, highThreshold: high)
            }
            result.append(ChartSpec(id: titleKey, titleKey: titleKey, unit: unit, series: series, rawOnly: name == "cpu.core"))
        }
        // Порядок: сначала фиксированные графики, затем с метками — как заданы выше.
        return result
    }

    /// Все доступные ряды для режима сравнения (в группах).
    public static func compareCandidates(available: [AgentMetricInfo]) -> [SeriesSpec] {
        var out: [SeriesSpec] = []
        for g in MetricGroup.allCases where g != .compare {
            for chart in charts(for: g, available: available) where !chart.rawOnly {
                out += chart.series.map { s in
                    SeriesSpec(key: s.key, unit: s.unit, defaultOn: false, highThreshold: s.highThreshold, prefix: g.title)
                }
            }
        }
        var seen = Set<SeriesKey>()
        return out.filter { seen.insert($0.key).inserted }
    }

    static func naturalLess(_ a: String, _ b: String) -> Bool {
        a.compare(b, options: .numeric) == .orderedAscending
    }
}
