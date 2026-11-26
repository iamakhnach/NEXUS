import Foundation

public struct SeriesStats: Equatable, Sendable {
    public var min: Double
    public var max: Double
    public var avg: Double      // взвешено числом замеров в корзинах
    public var p95: Double      // по средним корзин
    public var last: Double
    public var buckets: Int
    public var samples: Int64
}

public struct TimeSpan: Equatable, Sendable {
    public var from: Date
    public var to: Date
    public init(from: Date, to: Date) { self.from = from; self.to = to }
    public var duration: TimeInterval { to.timeIntervalSince(from) }
}

public struct Anomaly: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable { case highLoad, spike, gap }
    public var id = UUID()
    public var kind: Kind
    public var span: TimeSpan
    public var seriesTitle: String
    public var detail: String
    public var peak: Double?

    public static func == (a: Anomaly, b: Anomaly) -> Bool {
        a.kind == b.kind && a.span == b.span && a.seriesTitle == b.seriesTitle && a.detail == b.detail
    }
}

/// Чистая логика анализа рядов (без интерфейса и сети).
public enum MetricsAnalysis {
    private static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    public static func stats(_ pts: [AgentHistoryPoint]) -> SeriesStats? {
        guard !pts.isEmpty else { return nil }
        var wsum = 0.0, nsum: Int64 = 0
        for p in pts { wsum += p.v * Double(max(p.n, 1)); nsum += max(p.n, 1) }
        let sorted = pts.map(\.v).sorted()
        let rank = Int((0.95 * Double(sorted.count)).rounded(.up)) - 1
        return SeriesStats(
            min: pts.map(\.min).min() ?? 0, max: pts.map(\.max).max() ?? 0,
            avg: wsum / Double(nsum), p95: sorted[Swift.min(Swift.max(rank, 0), sorted.count - 1)],
            last: pts.last?.v ?? 0, buckets: pts.count, samples: nsum)
    }

    /// Периоды, когда значение держалось на уровне порога и выше не менее `minDuration` секунд.
    public static func highLoad(_ pts: [AgentHistoryPoint], threshold: Double, bucketMs: Int64,
                                minDuration: TimeInterval = 60) -> [TimeSpan] {
        var spans: [TimeSpan] = []
        var start: Int64?
        var last: Int64 = 0
        func close() {
            guard let s = start else { return }
            let span = TimeSpan(from: date(s), to: date(last + bucketMs))
            if span.duration >= minDuration { spans.append(span) }
            start = nil
        }
        for p in pts {
            // Пропуск данных разрывает период.
            if start != nil, p.t - last > bucketMs * 3 { close() }
            if p.v >= threshold || p.max >= threshold && p.v >= threshold * 0.9 {
                if start == nil { start = p.t }
                last = p.t
            } else {
                close()
            }
        }
        close()
        return spans
    }

    /// Резкие всплески: отклонение от среднего более чем на 3σ (и заметное по величине).
    public static func spikes(_ pts: [AgentHistoryPoint], bucketMs: Int64) -> [(span: TimeSpan, peak: Double)] {
        guard pts.count >= 12 else { return [] }
        let vals = pts.map(\.v)
        let mean = vals.reduce(0, +) / Double(vals.count)
        let variance = vals.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(vals.count)
        let sigma = variance.squareRoot()
        let range = (vals.max() ?? 0) - (vals.min() ?? 0)
        guard sigma > 0, range > 0 else { return [] }
        var out: [(TimeSpan, Double)] = []
        var cur: (start: Int64, end: Int64, peak: Double)?
        for p in pts {
            let hot = p.v - mean > 3 * sigma && p.v - mean > 0.15 * range
            if hot {
                if var c = cur, p.t - c.end <= bucketMs * 2 {
                    c.end = p.t; c.peak = Swift.max(c.peak, p.v); cur = c
                } else {
                    if let c = cur { out.append((TimeSpan(from: date(c.start), to: date(c.end + bucketMs)), c.peak)) }
                    cur = (p.t, p.t, p.v)
                }
            }
        }
        if let c = cur { out.append((TimeSpan(from: date(c.start), to: date(c.end + bucketMs)), c.peak)) }
        return out.map { (span: $0.0, peak: $0.1) }
    }

    /// Пропуски: нет данных дольше трёх корзин (агент остановлен, сервер выключен или нет записи).
    public static func gaps(_ pts: [AgentHistoryPoint], bucketMs: Int64) -> [TimeSpan] {
        guard pts.count >= 2 else { return [] }
        var out: [TimeSpan] = []
        for (a, b) in zip(pts, pts.dropFirst()) where b.t - a.t > Swift.max(bucketMs * 3, 5000) {
            out.append(TimeSpan(from: date(a.t + bucketMs), to: date(b.t)))
        }
        return out
    }

    public static func overlaps(_ a: TimeSpan, _ b: TimeSpan) -> Bool {
        a.from < b.to && b.from < a.to
    }

    /// Разбивает ряд на непрерывные отрезки (линия не соединяет точки через пропуск).
    public static func segments(_ pts: [AgentHistoryPoint], bucketMs: Int64) -> [[AgentHistoryPoint]] {
        var result: [[AgentHistoryPoint]] = []
        var cur: [AgentHistoryPoint] = []
        for p in pts {
            if let l = cur.last, p.t - l.t > Swift.max(bucketMs * 3, 5000) { result.append(cur); cur = [] }
            cur.append(p)
        }
        if !cur.isEmpty { result.append(cur) }
        return result
    }

    /// Ближайшая точка к моменту времени (для подсказки при наведении).
    public static func nearest(_ pts: [AgentHistoryPoint], to time: Date, bucketMs: Int64) -> AgentHistoryPoint? {
        guard !pts.isEmpty else { return nil }
        let ms = Int64(time.timeIntervalSince1970 * 1000)
        var lo = 0, hi = pts.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if pts[mid].t < ms { lo = mid + 1 } else { hi = mid }
        }
        let cands = [lo - 1, lo].filter { pts.indices.contains($0) }
        guard let best = cands.min(by: { abs(pts[$0].t - ms) < abs(pts[$1].t - ms) }) else { return nil }
        // Дальше полутора корзин — данных в этом месте нет.
        return abs(pts[best].t - ms) <= bucketMs * 3 / 2 + 1000 ? pts[best] : nil
    }

    /// Нормировка для сравнения рядов с разными единицами: доля от максимума ряда.
    public static func normalized(_ pts: [AgentHistoryPoint]) -> (points: [AgentHistoryPoint], scale: Double) {
        let mx = pts.map(\.max).max() ?? 0
        guard mx > 0 else { return (pts, 1) }
        return (pts.map { AgentHistoryPoint(t: $0.t, v: $0.v / mx * 100, min: $0.min / mx * 100, max: $0.max / mx * 100, n: $0.n) }, mx)
    }
}

// MARK: - Экспорт

public enum MetricsExport {
    public struct Column: Sendable {
        public var title: String
        public var key: SeriesKey
        public var unit: MetricUnit
        public var points: [AgentHistoryPoint]
        public init(title: String, key: SeriesKey, unit: MetricUnit, points: [AgentHistoryPoint]) {
            self.title = title; self.key = key; self.unit = unit; self.points = points
        }
    }

    /// Защита от «формул» в ячейках (=, +, -, @) и экранирование CSV.
    public static func csvCell(_ s: String) -> String {
        var v = s
        if let f = v.first, "=+-@\t\r".contains(f) { v = "'" + v }
        if v.contains(where: { ",\"\n\r".contains($0) }) { v = "\"" + v.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        return v
    }

    private static func iso(_ ms: Int64) -> String {
        let f = ISO8601DateFormatter()
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    private static func num(_ v: Double) -> String {
        // Машинный формат: точка, без группировки; потери точности нет.
        v == v.rounded() && abs(v) < 1e15 ? String(Int64(v)) : String(v)
    }

    /// Таблица по времени: для каждого ряда три колонки (среднее, минимум, максимум). Пустая ячейка = нет данных.
    public static func csv(_ columns: [Column]) -> String {
        var times = Set<Int64>()
        var lookup: [[Int64: AgentHistoryPoint]] = []
        for c in columns {
            var m: [Int64: AgentHistoryPoint] = [:]
            for p in c.points { m[p.t] = p; times.insert(p.t) }
            lookup.append(m)
        }
        var lines: [String] = []
        var header = ["time_utc"]
        for c in columns {
            let name = c.key.label.isEmpty ? c.key.name : "\(c.key.name){\(c.key.label)}"
            header += [csvCell("\(name).avg"), csvCell("\(name).min"), csvCell("\(name).max")]
        }
        lines.append(header.joined(separator: ","))
        for t in times.sorted() {
            var row = [iso(t)]
            for m in lookup {
                if let p = m[t] { row += [num(p.v), num(p.min), num(p.max)] } else { row += ["", "", ""] }
            }
            lines.append(row.joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func json(_ columns: [Column], from: Date, to: Date, server: String) throws -> Data {
        struct Pt: Encodable { var t: String; var v: Double; var min: Double; var max: Double; var n: Int64 }
        struct Ser: Encodable { var metric: String; var label: String; var unit: String; var points: [Pt] }
        struct Doc: Encodable { var generator = "NEXUS"; var server: String; var from: String; var to: String; var series: [Ser] }
        let doc = Doc(server: server, from: ISO8601DateFormatter().string(from: from), to: ISO8601DateFormatter().string(from: to),
                      series: columns.map { c in
            Ser(metric: c.key.name, label: c.key.label, unit: c.unit.rawValue,
                points: c.points.map { Pt(t: iso($0.t), v: $0.v, min: $0.min, max: $0.max, n: $0.n) })
        })
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try e.encode(doc)
    }
}
