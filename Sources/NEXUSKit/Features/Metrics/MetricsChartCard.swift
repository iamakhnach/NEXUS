import SwiftUI
import Charts

extension AgentHistoryPoint: Identifiable {
    public var id: Int64 { t }
}

/// Положение курсора над графиками. Хранится в ссылочном объекте, который НЕ наблюдают ни экран, ни карточки:
/// перерисовывается только лёгкий слой поверх графика, а не сами графики, события и таблица.
@MainActor
final class ChartHoverModel: ObservableObject {
    @Published var date: Date?
}

/// Курсор, подсказка и выделение области мышью. Свои @State, чтобы график под ним не пересчитывался.
private struct ChartInteractionLayer<Tip: View>: View {
    let proxy: ChartProxy
    @ObservedObject var model: ChartHoverModel
    let palette: Palette
    let tooltip: (Date) -> Tip
    let onZoom: (TimeSpan) -> Void

    @State private var dragStart: CGFloat?
    @State private var dragNow: CGFloat?

    var body: some View {
        GeometryReader { geo in
            let frame = geo[proxy.plotAreaFrame]
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Color.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let loc):
                            let x = loc.x - frame.origin.x
                            if x >= 0, x <= frame.width, let d: Date = proxy.value(atX: x) { model.date = d } else if model.date != nil { model.date = nil }
                        case .ended:
                            if model.date != nil { model.date = nil }
                        }
                    }
                    .gesture(brush(frame))
                if let h = model.date, dragStart == nil, let x = proxy.position(forX: h) {
                    Rectangle().fill(palette.textSecondary.opacity(0.7))
                        .frame(width: 1, height: frame.height)
                        .offset(x: frame.origin.x + x, y: frame.origin.y)
                        .allowsHitTesting(false)
                    // Подсказка рядом с курсором; у правого края — слева от него.
                    let right = x + 12 + 230 < frame.width
                    tooltip(h)
                        .fixedSize()
                        .offset(x: frame.origin.x + (right ? x + 12 : Swift.max(x - 12 - 230, 0)), y: frame.origin.y + 6)
                        .allowsHitTesting(false)
                }
                if let s = dragStart, let n = dragNow {
                    Rectangle().fill(palette.accent.opacity(0.18))
                        .overlay(Rectangle().stroke(palette.accent, lineWidth: 1))
                        .frame(width: abs(n - s), height: frame.height)
                        .offset(x: Swift.min(s, n), y: frame.origin.y)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func brush(_ frame: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { v in
                dragStart = dragStart ?? v.startLocation.x
                dragNow = v.location.x
            }
            .onEnded { v in
                defer { dragStart = nil; dragNow = nil }
                let a = Swift.min(v.startLocation.x, v.location.x) - frame.origin.x
                let b = Swift.max(v.startLocation.x, v.location.x) - frame.origin.x
                guard b - a > 8,
                      let d0: Date = proxy.value(atX: Swift.max(a, 0)),
                      let d1: Date = proxy.value(atX: Swift.min(b, frame.width)) else { return }
                onZoom(TimeSpan(from: d0, to: d1))
            }
    }
}

/// Карточка графика: заголовок, переключатели рядов со статистикой, сам график.
struct MetricsChartCard: View {
    let spec: ChartSpec
    let enabled: Set<SeriesKey>
    let data: [SeriesKey: MetricsService.SeriesResult]
    let window: TimeSpan
    var normalized = false
    var rawRetentionHours: Int?
    let hover: ChartHoverModel
    let toggle: (SeriesKey) -> Void
    let onZoom: (TimeSpan) -> Void

    @EnvironmentObject private var themes: ThemeStore

    private var p: Palette { themes.palette }
    private var enabledSeries: [SeriesSpec] { spec.series.filter { enabled.contains($0.key) } }

    private func color(_ s: SeriesSpec) -> Color {
        let i = spec.series.firstIndex { $0.key == s.key } ?? 0
        return p.chart[i % p.chart.count]
    }

    private var bucketMs: Int64 { enabledSeries.compactMap { data[$0.key]?.bucketMs }.max() ?? 1000 }

    private var yDomain: ClosedRange<Double> {
        if normalized { return 0...100 }
        if let d = spec.unit.fixedDomain { return d }
        let mx = enabledSeries.compactMap { data[$0.key]?.points.map(\.max).max() }.max() ?? 1
        return 0...(Swift.max(mx, 0.001) * 1.12)
    }

    var body: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(spec.title).font(.headline)
                    if normalized { Text(L10n.t("metrics.normalized")).font(.caption).foregroundColor(p.textSecondary) }
                    Spacer()
                    if let tier = enabledSeries.compactMap({ data[$0.key]?.tier }).first {
                        Text(L10n.t(tier == "raw" ? "metrics.tier.raw" : "metrics.tier.1m"))
                            .font(.caption2).foregroundColor(p.textSecondary)
                    }
                }
                legend
                chart
            }
        }
    }

    // MARK: Легенда и статистика

    private var legend: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 8, alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(spec.series) { s in
                let on = enabled.contains(s.key)
                let stats = data[s.key].flatMap { MetricsAnalysis.stats($0.points) }
                Button { toggle(s.key) } label: {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: on ? "checkmark.square.fill" : "square")
                            .foregroundColor(on ? color(s) : p.textSecondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: s.title).font(.callout).lineLimit(1)
                            if on, let st = stats {
                                Text(verbatim: "\(L10n.t("metrics.stat.avg")) \(s.unit.format(st.avg)) · \(L10n.t("metrics.stat.max")) \(s.unit.format(st.max)) · \(L10n.t("metrics.stat.min")) \(s.unit.format(st.min))")
                                    .font(.caption2).foregroundColor(p.textSecondary).lineLimit(1)
                            } else if on, data[s.key] != nil {
                                Text(L10n.t("metrics.noData")).font(.caption2).foregroundColor(p.textSecondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.clickingPlain).textSelection(.disabled)
            }
        }
    }

    // MARK: График

    @ViewBuilder private var chart: some View {
        if enabledSeries.isEmpty {
            Text(L10n.t("metrics.selectSeries")).font(.callout).foregroundColor(p.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 120)
        } else if enabledSeries.allSatisfy({ data[$0.key]?.points.isEmpty ?? true }) && enabledSeries.allSatisfy({ data[$0.key] != nil }) {
            VStack(spacing: 6) {
                Image(systemName: "chart.line.downtrend.xyaxis").font(.title2).foregroundColor(p.textSecondary)
                Text(emptyMessage).font(.callout).foregroundColor(p.textSecondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 140)
        } else {
            plot
        }
    }

    private var emptyMessage: String {
        if spec.rawOnly, let h = rawRetentionHours { return L10n.t("metrics.rawOnly", h) }
        return L10n.t("metrics.noDataRange")
    }

    private var highlightSpans: [TimeSpan] {
        guard !normalized else { return [] }
        var all: [TimeSpan] = []
        for s in enabledSeries {
            guard let th = s.highThreshold, let r = data[s.key] else { continue }
            all += MetricsAnalysis.highLoad(r.points, threshold: th, bucketMs: r.bucketMs)
        }
        return all
    }

    private var gapSpans: [TimeSpan] {
        guard let first = enabledSeries.first, let r = data[first.key] else { return [] }
        return MetricsAnalysis.gaps(r.points, bucketMs: r.bucketMs)
    }

    private func time(_ t: Int64) -> Date { Date(timeIntervalSince1970: Double(t) / 1000) }

    @ChartContentBuilder private var shadedPeriods: some ChartContent {
        ForEach(Array(highlightSpans.enumerated()), id: \.offset) { _, span in
            RectangleMark(xStart: .value("s", span.from), xEnd: .value("e", span.to))
                .foregroundStyle(p.error.opacity(0.14))
        }
        ForEach(Array(gapSpans.enumerated()), id: \.offset) { _, span in
            RectangleMark(xStart: .value("s", span.from), xEnd: .value("e", span.to))
                .foregroundStyle(p.textSecondary.opacity(0.16))
        }
    }

    @ChartContentBuilder private func segmentMarks(_ s: SeriesSpec, _ seg: [AgentHistoryPoint], _ si: Int, band: Bool) -> some ChartContent {
        if band {
            ForEach(seg) { pt in
                AreaMark(x: .value("t", time(pt.t)), yStart: .value("min", pt.min), yEnd: .value("max", pt.max),
                         series: .value("b", "\(s.key.name)|\(s.key.label)|band\(si)"))
                    .foregroundStyle(color(s).opacity(0.16))
            }
        }
        ForEach(seg) { pt in
            LineMark(x: .value("t", time(pt.t)), y: .value(s.title, pt.v),
                     series: .value("s", "\(s.key.name)|\(s.key.label)|\(si)"))
                .foregroundStyle(color(s))
                .lineStyle(StrokeStyle(lineWidth: 1.7, lineJoin: .round))
                .interpolationMethod(.monotone)
        }
        if seg.count == 1, let pt = seg.first {
            PointMark(x: .value("t", time(pt.t)), y: .value(s.title, pt.v))
                .foregroundStyle(color(s)).symbolSize(24)
        }
    }

    @ChartContentBuilder private func seriesMarks(_ s: SeriesSpec, band: Bool) -> some ChartContent {
        if let r = data[s.key] {
            let pts = normalized ? MetricsAnalysis.normalized(r.points).points : r.points
            let segs = MetricsAnalysis.segments(pts, bucketMs: r.bucketMs)
            ForEach(Array(segs.enumerated()), id: \.offset) { si, seg in
                segmentMarks(s, seg, si, band: band)
            }
        }
    }

    private var xAxis: some AxisContent {
        AxisMarks(values: .automatic(desiredCount: 7)) { _ in
            AxisGridLine().foregroundStyle(p.border.opacity(0.5))
            AxisTick().foregroundStyle(p.border)
            AxisValueLabel(format: axisFormat, centered: false).foregroundStyle(p.textSecondary)
        }
    }

    private var yAxis: some AxisContent {
        AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { v in
            AxisGridLine().foregroundStyle(p.border.opacity(0.5))
            AxisValueLabel {
                if let d = v.as(Double.self) {
                    Text(verbatim: normalized ? Fmt.percentWhole(d) : spec.unit.axisLabel(d))
                        .font(.system(size: 10)).foregroundColor(p.textSecondary)
                }
            }
        }
    }

    private var plot: some View {
        let showBand = enabledSeries.count <= 3 && !normalized
        let base = Chart {
            shadedPeriods
            ForEach(enabledSeries) { s in seriesMarks(s, band: showBand) }
        }
        return base
            .chartXScale(domain: window.from...window.to)
            .chartYScale(domain: yDomain)
            .chartXAxis { xAxis }
            .chartYAxis { yAxis }
            .environment(\.locale, Locale(identifier: "ru_RU"))
            .frame(height: 230)
            .chartOverlay { proxy in
                ChartInteractionLayer(proxy: proxy, model: hover, palette: p, tooltip: { tooltip(at: $0) }, onZoom: onZoom)
            }
    }

    private var axisFormat: Date.FormatStyle {
        window.duration > 36 * 3600
            ? .dateTime.day().month(.abbreviated).hour().minute()
            : window.duration > 3600 * 3 ? .dateTime.hour().minute() : .dateTime.hour().minute().second()
    }

    private func tooltip(at date: Date) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: Fmt.dateTime(date)).font(.caption2.weight(.semibold)).foregroundColor(p.textSecondary)
            ForEach(enabledSeries) { s in
                if let r = data[s.key], let pt = MetricsAnalysis.nearest(r.points, to: date, bucketMs: r.bucketMs) {
                    HStack(spacing: 5) {
                        Circle().fill(color(s)).frame(width: 7, height: 7)
                        Text(verbatim: s.title).font(.caption2).lineLimit(1)
                        Spacer(minLength: 8)
                        Text(verbatim: s.unit.format(pt.v)).font(.caption2.monospacedDigit().weight(.semibold))
                        if pt.max > pt.min {
                            Text(verbatim: "(\(s.unit.format(pt.min))…\(s.unit.format(pt.max)))")
                                .font(.system(size: 9)).foregroundColor(p.textSecondary)
                        }
                    }
                }
            }
        }
        .padding(8)
        .frame(minWidth: 190)
        .background(p.card)
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(p.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .shadow(radius: 4)
    }
}
