import SwiftUI
import Charts

struct SparkSeries: Identifiable {
    let id: String
    let name: String
    let color: Color
    let values: [(Date, Double?)]
}

/// Компактный график для карточек. Пропуски (nil) не рисуются нулями.
struct SparklineView: View {
    let series: [SparkSeries]
    var domain: ClosedRange<Double>? = nil
    var unit: (Double) -> String = { Fmt.decimal($0, decimals: 0) }
    var height: CGFloat = 64

    @EnvironmentObject private var themes: ThemeStore

    private struct Pt: Identifiable { let id: Int; let t: Date; let v: Double }

    private func points(_ s: SparkSeries) -> [Pt] {
        s.values.enumerated().compactMap { i, e in e.1.map { Pt(id: i, t: e.0, v: $0) } }
    }

    var body: some View {
        let p = themes.palette
        let all = series.flatMap(points)
        if all.count < 2 {
            Text(L10n.t("dashboard.chart.collecting"))
                .font(.caption).foregroundColor(p.textSecondary)
                .frame(maxWidth: .infinity, minHeight: height)
        } else {
            Chart {
                ForEach(series) { s in
                    ForEach(points(s)) { pt in
                        AreaMark(x: .value("t", pt.t), y: .value(s.name, pt.v), series: .value("s", s.id + "a"))
                            .foregroundStyle(s.color.opacity(series.count == 1 ? 0.18 : 0.08))
                        LineMark(x: .value("t", pt.t), y: .value(s.name, pt.v), series: .value("s", s.id))
                            .foregroundStyle(s.color)
                            .lineStyle(StrokeStyle(lineWidth: 1.6, lineJoin: .round))
                    }
                }
            }
            .chartXAxis(.hidden)
            .chartYScale(domain: domain ?? autoDomain(all.map(\.v)))
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine().foregroundStyle(p.border.opacity(0.6))
                    AxisValueLabel {
                        if let v = value.as(Double.self) {
                            Text(verbatim: unit(v)).font(.system(size: 9)).foregroundColor(p.textSecondary)
                        }
                    }
                }
            }
            .frame(height: height)
        }
    }

    private func autoDomain(_ v: [Double]) -> ClosedRange<Double> {
        let hi = max(v.max() ?? 1, 1)
        return 0...(hi * 1.15)
    }
}

/// Горизонтальная полоса заполнения.
struct UsageBar: View {
    let fraction: Double
    let color: Color
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let f = min(max(fraction.isFinite ? fraction : 0, 0), 1)
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(themes.palette.border.opacity(0.6))
                Capsule().fill(color).frame(width: max(f > 0 ? 3 : 0, geo.size.width * f))
            }
        }
        .frame(height: 6)
    }
}

extension Palette {
    /// Цвет по уровню загрузки: норма, внимание, критично.
    func level(_ percent: Double?) -> Color {
        guard let v = percent else { return textSecondary }
        if v >= 90 { return error }
        if v >= 70 { return warning }
        return accent
    }
}
