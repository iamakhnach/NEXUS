import Foundation
import NEXUSKit

private func pt(_ t: Int, _ v: Double, min: Double? = nil, max: Double? = nil, n: Int64 = 1) -> AgentHistoryPoint {
    AgentHistoryPoint(t: Int64(t) * 1000, v: v, min: min ?? v, max: max ?? v, n: n)
}

private let allMetricNames: [(String, [String])] = [
    ("cpu.usage", [""]), ("cpu.user", [""]), ("cpu.system", [""]), ("cpu.iowait", [""]), ("cpu.steal", [""]), ("cpu.idle", [""]),
    ("cpu.core", ["0", "1", "2", "10"]), ("load.1", [""]), ("load.5", [""]), ("load.15", [""]), ("cpu.freq", [""]),
    ("mem.used", [""]), ("mem.usedPct", [""]), ("mem.available", [""]), ("mem.free", [""]), ("mem.buffers", [""]), ("mem.cached", [""]),
    ("swap.used", [""]), ("net.rx", [""]), ("net.tx", [""]), ("net.if.rx", ["eth0"]), ("net.if.tx", ["eth0"]), ("net.conn", [""]),
    ("net.err", [""]), ("net.drop", [""]), ("disk.read", [""]), ("disk.write", [""]), ("disk.iops", [""]), ("fs.usedPct", ["/", "/mnt/data"]),
    ("gpu.util", ["0"]), ("gpu.vramUsed", ["0"]), ("gpu.vramPct", ["0"]), ("gpu.temp", ["0"]), ("gpu.power", ["0"]), ("gpu.clock", ["0"]),
    ("temp.sensor", ["coretemp Package id 0"]), ("temp.cpu", [""]), ("temp.gpu", [""])
]

@MainActor
func runMetricsChecks() async {
    print("\n— Метрики: каталог, анализ, экспорт, диапазоны —")
    let available = allMetricNames.flatMap { n, labels in labels.enumerated().map { AgentMetricInfo(id: Int64($0.offset), name: n, label: $0.element) } }

    await test("Каталог: графики групп строятся из реально имеющихся рядов, всё локализовано") {
        for g in MetricGroup.allCases { check(!g.title.hasPrefix("metrics.group."), g.rawValue) }
        for g in MetricGroup.allCases where g != .compare {
            let charts = MetricsCatalog.charts(for: g, available: available)
            check(!charts.isEmpty, "группа \(g.rawValue) без графиков")
            for c in charts {
                check(!c.title.hasPrefix("metrics.chart."), c.titleKey)
                check(!c.series.isEmpty && c.series.allSatisfy { $0.unit == c.unit }, "\(c.id): единицы смешаны")
                check(c.series.contains { $0.defaultOn } || c.rawOnly, "\(c.id): ни один ряд не включён по умолчанию")
                for s in c.series { check(!s.title.hasPrefix("metrics.series."), s.key.name) }
            }
        }
        // Нет GPU и сети у агента → графиков этих групп нет, ничего не выдумывается.
        let onlyCPU = available.filter { $0.name.hasPrefix("cpu.") }
        check(MetricsCatalog.charts(for: .gpu, available: onlyCPU).isEmpty && MetricsCatalog.charts(for: .network, available: onlyCPU).isEmpty)
        check(MetricsCatalog.charts(for: .cpu, available: onlyCPU).first?.series.map(\.key.name).contains("cpu.usage") == true)

        // Метки: ядра в естественном порядке (2 перед 10), ядра только из подробного слоя.
        let cores = MetricsCatalog.charts(for: .cpu, available: available).first { $0.id == "metrics.chart.cores" }
        check(cores?.series.map(\.key.label) == ["0", "1", "2", "10"] && cores?.rawOnly == true)
        check(cores?.series.allSatisfy { !$0.defaultOn } == true, "ядра по умолчанию выключены")
        let fs = MetricsCatalog.charts(for: .disk, available: available).first { $0.id == "metrics.chart.fsUsage" }
        check(fs?.series.map(\.key.label) == ["/", "/mnt/data"] && fs?.series.first?.highThreshold == 90)

        let cmp = MetricsCatalog.compareCandidates(available: available)
        check(Set(cmp.map(\.key)).count == cmp.count && !cmp.contains { $0.key.name == "cpu.core" } && cmp.count > 20)
        check(MetricUnit.percent.fixedDomain == 0...100 && MetricUnit.bytes.fixedDomain == nil)
        check(MetricUnit.bytesPerSecond.format(3_072_000) == "2,9 МБ/с" && MetricUnit.percent.axisLabel(50) == "50 %")
        for u in ["bytes", "perSecond"] { _ = u }
        check(MetricUnit.perSecond.format(0.5).hasSuffix(L10n.t("unit.perSec")))
    }

    await test("Статистика: среднее взвешено числом замеров, min/max, p95, последнее значение") {
        let pts = [pt(0, 10, min: 5, max: 20, n: 1), pt(60, 20, min: 15, max: 30, n: 3), pt(120, 30, min: 25, max: 99, n: 1)]
        let s = MetricsAnalysis.stats(pts)!
        check(s.min == 5 && s.max == 99 && s.last == 30 && s.buckets == 3 && s.samples == 5)
        check(abs(s.avg - (10 + 60 + 30) / 5.0) < 1e-9, "avg=\(s.avg)")
        let many = (0..<100).map { pt($0 * 60, Double($0 + 1)) }
        check(MetricsAnalysis.stats(many)!.p95 == 95)
        check(MetricsAnalysis.stats([]) == nil)
        check(MetricsAnalysis.stats([pt(0, 7)])!.p95 == 7)
    }

    await test("Высокая нагрузка: порог, минимальная длительность, разрыв при пропуске данных") {
        // шаг 10 с; значения ≥90 с 100-й по 200-ю секунду (11 точек = 110 с), короткий всплеск 5 точек (50 с)
        var pts: [AgentHistoryPoint] = []
        for i in 0..<60 {
            let t = i * 10
            let hot = (10...20).contains(i) || (40...44).contains(i)
            pts.append(pt(t, hot ? 95 : 20))
        }
        let spans = MetricsAnalysis.highLoad(pts, threshold: 90, bucketMs: 10_000, minDuration: 60)
        check(spans.count == 1 && spans[0].duration == 110, "найдено \(spans.map(\.duration))")
        check(spans[0].from == Date(timeIntervalSince1970: 100))
        check(MetricsAnalysis.highLoad(pts, threshold: 90, bucketMs: 10_000, minDuration: 30).count == 2)
        check(MetricsAnalysis.highLoad(pts, threshold: 99, bucketMs: 10_000).isEmpty)
        // Пропуск данных посреди нагрузки разделяет период на два.
        var gap = (0..<10).map { pt($0 * 10, 95) } + (30..<40).map { pt($0 * 10, 95) }
        gap.sort { $0.t < $1.t }
        check(MetricsAnalysis.highLoad(gap, threshold: 90, bucketMs: 10_000, minDuration: 60).count == 2, "пропуск разрывает период")
    }

    await test("Всплески и пропуски данных") {
        var pts = (0..<60).map { pt($0 * 10, 20 + Double($0 % 3)) }
        pts[30] = pt(300, 95); pts[31] = pt(310, 90)
        let spikes = MetricsAnalysis.spikes(pts, bucketMs: 10_000)
        check(spikes.count == 1 && spikes[0].peak == 95 && spikes[0].span.duration == 20, "\(spikes.count)")
        check(MetricsAnalysis.spikes((0..<60).map { pt($0 * 10, 50) }, bucketMs: 10_000).isEmpty, "плоский ряд — без всплесков")
        check(MetricsAnalysis.spikes((0..<5).map { pt($0, Double($0 * 100)) }, bucketMs: 1000).isEmpty, "слишком мало точек")
        // Равномерно растущий ряд — не всплеск.
        check(MetricsAnalysis.spikes((0..<60).map { pt($0 * 10, Double($0)) }, bucketMs: 10_000).isEmpty)

        let withHole = (0..<10).map { pt($0 * 10, 1) } + (30..<40).map { pt($0 * 10, 1) }
        let gaps = MetricsAnalysis.gaps(withHole, bucketMs: 10_000)
        check(gaps.count == 1 && gaps[0].from == Date(timeIntervalSince1970: 100) && gaps[0].to == Date(timeIntervalSince1970: 300), "\(gaps)")
        check(MetricsAnalysis.gaps((0..<30).map { pt($0 * 10, 1) }, bucketMs: 10_000).isEmpty)
        check(MetricsAnalysis.segments(withHole, bucketMs: 10_000).map(\.count) == [10, 10], "линия не соединяет точки через пропуск")
        check(MetricsAnalysis.segments([], bucketMs: 1000).isEmpty)
    }

    await test("Сравнение: названия рядов однозначны; пересечение периодов") {
        let cmp = MetricsCatalog.compareCandidates(available: available)
        check(cmp.first { $0.key == SeriesKey("disk.read") }?.title == "\(MetricGroup.disk.title) · \(L10n.t("metrics.series.disk.read"))")
        check(cmp.first { $0.key == SeriesKey("fs.usedPct", "/") }?.title.hasSuffix(" · /") == true)
        check(Set(cmp.map(\.title)).count == cmp.count, "в сравнении нет одинаковых названий")
        let a = TimeSpan(from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: 100))
        check(MetricsAnalysis.overlaps(a, TimeSpan(from: Date(timeIntervalSince1970: 50), to: Date(timeIntervalSince1970: 60))))
        check(!MetricsAnalysis.overlaps(a, TimeSpan(from: Date(timeIntervalSince1970: 100), to: Date(timeIntervalSince1970: 200))), "касание границ — не пересечение")
    }

    await test("Подсказка: ближайшая точка и нормировка для сравнения") {
        let pts = (0..<10).map { pt($0 * 10, Double($0)) }
        check(MetricsAnalysis.nearest(pts, to: Date(timeIntervalSince1970: 41), bucketMs: 10_000)?.v == 4)
        check(MetricsAnalysis.nearest(pts, to: Date(timeIntervalSince1970: 46), bucketMs: 10_000)?.v == 5)
        check(MetricsAnalysis.nearest(pts, to: Date(timeIntervalSince1970: 500), bucketMs: 10_000) == nil, "вне данных подсказки нет")
        check(MetricsAnalysis.nearest([], to: Date(), bucketMs: 1000) == nil)
        let (n, scale) = MetricsAnalysis.normalized([pt(0, 50, min: 40, max: 100), pt(10, 25, min: 20, max: 50)])
        check(scale == 100 && n[0].v == 50 && n[0].max == 100 && n[1].v == 25)
        let (z, s0) = MetricsAnalysis.normalized([pt(0, 0)])
        check(z[0].v == 0 && s0 == 1, "нулевой ряд не делится на ноль")
    }

    await test("Экспорт: CSV и JSON не искажают данные, экранирование, пустые ячейки") {
        let a = MetricsExport.Column(title: "CPU", key: SeriesKey("cpu.usage"), unit: .percent,
                                     points: [pt(1_700_000_000, 12.5, min: 10, max: 15, n: 3), pt(1_700_000_060, 0.1 + 0.2)])
        let b = MetricsExport.Column(title: "ЭТО", key: SeriesKey("net.if.rx", "=cmd|' /C calc'!A0, \"x\""), unit: .bytesPerSecond,
                                     points: [pt(1_700_000_060, 1234567890123)])
        let csv = MetricsExport.csv([a, b])
        let lines = csv.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        check(lines.count == 3 && lines[0].hasPrefix("time_utc,cpu.usage.avg,cpu.usage.min,cpu.usage.max,"), lines.first ?? "")
        // Ячейка с запятыми и кавычками экранируется; опасный символ в начале ячейки обезвреживается.
        check(lines[0].contains("\"\"x\"\""), "кавычки удвоены: \(lines[0])")
        check(!lines[0].split(separator: ",").contains { "=+-@".contains($0.first!) }, "ни одна ячейка заголовка не начинается с формулы")
        check(lines[1] == "2023-11-14T22:13:20Z,12.5,10,15,,,", lines[1])
        check(lines[2].hasPrefix("2023-11-14T22:14:20Z,0.30000000000000004,") && lines[2].hasSuffix(",1234567890123,1234567890123,1234567890123"), lines[2])
        // Все значения читаются обратно без потерь.
        let cells = lines[2].split(separator: ",", omittingEmptySubsequences: false)
        check(Double(cells[1]) == 0.1 + 0.2, "точность double сохраняется")

        let json = try MetricsExport.json([a, b], from: Date(timeIntervalSince1970: 1_700_000_000), to: Date(timeIntervalSince1970: 1_700_000_100), server: "демо")
        let obj = try JSONSerialization.jsonObject(with: json) as! [String: Any]
        let series = obj["series"] as! [[String: Any]]
        check(obj["server"] as? String == "демо" && series.count == 2 && (series[0]["points"] as! [[String: Any]]).count == 2)
        check((series[1]["label"] as? String)?.hasPrefix("=cmd") == true, "в JSON данные не искажаются")
        check(((series[0]["points"] as! [[String: Any]])[0]["n"] as? Int) == 3)
        check(MetricsExport.csv([]) == "time_utc\n")
        check(MetricsExport.csvCell("a,b") == "\"a,b\"" && MetricsExport.csvCell("+1") == "'+1" && MetricsExport.csvCell("обычный") == "обычный")
    }

    await test("Диапазон: интервалы, сдвиг, масштабирование выделением, возврат к «сейчас»") {
        let ex = try FixtureExecutor()
        defer { ex.cleanup() }
        let agent = AgentManager(executor: ex, installer: AgentInstaller(provider: nil))
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let svc = MetricsService(agent: agent, clock: { now })
        check(MetricsService.presets == [300, 900, 3600, 21600, 43200, 86400, 604800, 2_592_000], "5м, 15м, 1ч, 6ч, 12ч, 24ч, 7д, 30д")

        svc.setPreset(900)
        check(svc.window.duration == 900 && svc.window.to == now && svc.isLive)
        svc.pan(fraction: -0.5)   // в прошлое на полокна
        check(svc.window.to == now.addingTimeInterval(-450) && !svc.isLive && svc.offset == 450)
        svc.pan(fraction: 5)      // в будущее нельзя дальше «сейчас»
        check(svc.window.to == now && svc.isLive, "не уходит в будущее")
        svc.pan(fraction: -1); svc.pan(fraction: -1)
        check(svc.offset == 1800)

        let zoomSpan = TimeSpan(from: now.addingTimeInterval(-2000), to: now.addingTimeInterval(-1900))
        svc.zoom(to: zoomSpan)
        check(svc.window == zoomSpan && !svc.isLive && svc.range == .custom(zoomSpan.from, zoomSpan.to))
        svc.zoom(to: TimeSpan(from: now, to: now.addingTimeInterval(3)))
        check(svc.window == zoomSpan, "слишком короткое выделение (<10 с) игнорируется")
        svc.pan(fraction: 1)      // для произвольного окна сдвиг тоже ограничен «сейчас»
        check(svc.window.duration == 100 && svc.window.to <= now)
        now = now.addingTimeInterval(1000)
        svc.setCustom(from: now.addingTimeInterval(-90), to: now)
        svc.pan(fraction: 3)
        check(svc.window.to == now, "правая граница не выходит за «сейчас»")
        svc.goLive()
        check(svc.range == .preset(300) && svc.isLive, "к ближайшему интервалу: \(svc.range)")
    }

    await test("Настройки экрана «Метрики»: сохранение и устойчивость к чужим данным") {
        let url = tempURL("metrics.json")
        let s = MetricsStore(store: JSONFileStore(url: url))
        check(s.settings.group == .cpu && s.settings.presetSeconds == 3600 && s.settings.refreshSeconds == 10)
        s.settings.group = .network; s.settings.presetSeconds = 86400; s.settings.refreshSeconds = 0
        let again = MetricsStore(store: JSONFileStore(url: url))
        check(again.settings.group == .network && again.settings.presetSeconds == 86400 && again.settings.refreshSeconds == 0)
        try #"{"group":"выдуманная","presetSeconds":123,"refreshSeconds":7}"#.write(to: url, atomically: true, encoding: .utf8)
        let bad = MetricsStore(store: JSONFileStore(url: url))
        check(bad.settings == MetricsStore.Persisted(), "недопустимые значения заменяются значениями по умолчанию")
    }
}
