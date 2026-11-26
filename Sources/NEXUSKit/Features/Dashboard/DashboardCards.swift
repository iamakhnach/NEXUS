import SwiftUI

// MARK: - Общие элементы

struct MetricCardFrame<Content: View>: View {
    let card: DashboardCard
    @ViewBuilder var content: Content
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: card.systemImage).foregroundColor(p.accent)
                    Text(card.title).font(.headline)
                    Spacer()
                    Image(systemName: "line.3.horizontal").font(.caption).foregroundColor(p.textSecondary.opacity(0.6))
                        .help(L10n.t("dashboard.card.dragHint"))
                }
                content
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

struct MetricRow: View {
    let title: String
    let value: String
    var valueColor: Color? = nil
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.callout).foregroundColor(themes.palette.textSecondary)
            Spacer(minLength: 8)
            Text(verbatim: value).font(.callout.monospacedDigit()).foregroundColor(valueColor ?? themes.palette.text)
                .lineLimit(1).truncationMode(.middle)
        }
    }
}

struct BigValue: View {
    let text: String
    var caption: String? = nil
    var color: Color? = nil
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: text)
                .font(.system(size: 32, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundColor(color ?? themes.palette.text)
            if let caption {
                Text(verbatim: caption).font(.caption).foregroundColor(themes.palette.textSecondary)
            }
        }
    }
}

struct UnavailableView: View {
    let message: String
    @EnvironmentObject private var themes: ThemeStore
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "minus.circle").foregroundColor(themes.palette.textSecondary)
            Text(message).font(.callout).foregroundColor(themes.palette.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
    }
}

private func spark(_ id: String, _ name: String, _ color: Color, _ history: [HistoryPoint],
                   _ kp: KeyPath<HistoryPoint, Double?>) -> SparkSeries {
    SparkSeries(id: id, name: name, color: color, values: history.map { ($0.date, $0[keyPath: kp]) })
}

// MARK: - CPU

struct CPUCardView: View {
    @ObservedObject var service: MonitoringService
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        MetricCardFrame(card: .cpu) {
            if let c = service.snapshot?.cpu {
                HStack(alignment: .bottom) {
                    BigValue(text: Fmt.percent(c.usage), color: p.level(c.usage))
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(verbatim: "user \(Fmt.percent(c.user))  system \(Fmt.percent(c.system))")
                        Text(verbatim: "iowait \(Fmt.percent(c.iowait))  steal \(Fmt.percent(c.steal))")
                    }
                    .font(.caption).foregroundColor(p.textSecondary)
                }
                SparklineView(series: [spark("cpu", "CPU", p.chart[0], service.history, \.cpu)],
                              domain: 0...100, unit: { Fmt.percentWhole($0) })
                if !c.perCore.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 8)], spacing: 6) {
                        ForEach(Array(c.perCore.enumerated()), id: \.offset) { i, v in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: "\(i) · \(Fmt.percent(v))").font(.system(size: 10)).foregroundColor(p.textSecondary)
                                UsageBar(fraction: v / 100, color: p.level(v))
                            }
                        }
                    }
                }
                Divider().overlay(p.border)
                MetricRow(title: "Load Average", value: [c.load1, c.load5, c.load15].map { Fmt.decimal($0) }.joined(separator: "  "))
                if let i = service.info {
                    MetricRow(title: L10n.t("dashboard.cpu.cores"),
                              value: "\(i.physicalCores.map(String.init) ?? Fmt.dash) / \(i.logicalCPUs.map(String.init) ?? Fmt.dash)")
                    if let m = i.cpuModel { MetricRow(title: L10n.t("dashboard.cpu.model"), value: m) }
                }
                MetricRow(title: L10n.t("dashboard.cpu.frequency"),
                          value: c.maxFrequencyMHz == nil ? Fmt.frequency(mhz: c.frequencyMHz)
                              : "\(Fmt.frequency(mhz: c.frequencyMHz)) / \(Fmt.frequency(mhz: c.maxFrequencyMHz))")
            } else {
                UnavailableView(message: L10n.t("dashboard.unavailable"))
            }
        }
    }
}

// MARK: - Память

struct MemoryCardView: View {
    @ObservedObject var service: MonitoringService
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        MetricCardFrame(card: .memory) {
            if let m = service.snapshot?.memory {
                let pct = m.usedFraction * 100
                HStack(alignment: .bottom) {
                    BigValue(text: Fmt.percent(pct), caption: "\(Fmt.bytes(m.used)) / \(Fmt.bytes(m.total))", color: p.level(pct))
                    Spacer()
                }
                UsageBar(fraction: m.usedFraction, color: p.level(pct))
                SparklineView(series: [spark("mem", "RAM", p.chart[1], service.history, \.memory)],
                              domain: 0...100, unit: { Fmt.percentWhole($0) })
                Divider().overlay(p.border)
                MetricRow(title: L10n.t("dashboard.mem.available"), value: Fmt.bytes(m.available))
                MetricRow(title: L10n.t("dashboard.mem.free"), value: Fmt.bytes(m.free))
                MetricRow(title: L10n.t("dashboard.mem.cache"), value: Fmt.bytes(m.cached &+ m.buffers))
                MetricRow(title: "Swap", value: m.swapTotal == 0 ? L10n.t("dashboard.mem.noSwap")
                          : "\(Fmt.bytes(m.swapUsed)) / \(Fmt.bytes(m.swapTotal))",
                          valueColor: m.swapTotal > 0 && Double(m.swapUsed) / Double(m.swapTotal) > 0.5 ? p.warning : nil)
            } else {
                UnavailableView(message: L10n.t("dashboard.unavailable"))
            }
        }
    }
}

// MARK: - GPU

struct GPUCardView: View {
    @ObservedObject var service: MonitoringService
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        MetricCardFrame(card: .gpu) {
            if let gpus = service.snapshot?.gpus {
                if gpus.isEmpty {
                    UnavailableView(message: L10n.t("dashboard.gpu.none"))
                } else {
                    ForEach(Array(gpus.enumerated()), id: \.offset) { _, g in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: "#\(g.index) \(g.name)").font(.callout.weight(.medium)).lineLimit(1)
                            HStack(alignment: .bottom) {
                                if g.loadPercent == nil {
                                    VStack(alignment: .leading, spacing: 2) {
                                        BigValue(text: Fmt.dash, color: p.textSecondary)
                                        Text(L10n.t("dashboard.gpu.noLoad")).font(.caption2).foregroundColor(p.textSecondary).lineLimit(2)
                                    }
                                } else {
                                    BigValue(text: Fmt.percent(g.loadPercent), caption: g.loadFromVRAM ? L10n.t("gpu.load.fromVRAM") : nil, color: p.level(g.loadPercent))
                                }
                                Spacer()
                                Text(verbatim: Fmt.temperature(g.temperature))
                                    .font(.title3.monospacedDigit()).foregroundColor(p.level(g.temperature.map { $0 > 80 ? 95 : ($0 > 70 ? 75 : 0) }))
                            }
                            if let used = g.vramUsed, let total = g.vramTotal, total > 0 {
                                MetricRow(title: "VRAM", value: "\(Fmt.bytes(used)) / \(Fmt.bytes(total))")
                                UsageBar(fraction: Double(used) / Double(total), color: p.level(Double(used) / Double(total) * 100))
                            } else {
                                MetricRow(title: "VRAM", value: Fmt.dash)
                            }
                            MetricRow(title: L10n.t("dashboard.gpu.power"),
                                      value: g.powerLimitWatts == nil ? Fmt.power(g.powerWatts)
                                          : "\(Fmt.power(g.powerWatts)) / \(Fmt.power(g.powerLimitWatts))")
                            MetricRow(title: L10n.t("dashboard.gpu.clocks"),
                                      value: "\(Fmt.frequency(mhz: g.clockMHz)) / \(Fmt.frequency(mhz: g.memoryClockMHz))")
                        }
                        Divider().overlay(p.border)
                    }
                    SparklineView(series: [spark("gpu", "GPU", p.chart[2], service.history, \.gpu)],
                                  domain: 0...100, unit: { Fmt.percentWhole($0) })
                }
            } else {
                UnavailableView(message: service.snapshot?.gpuNote ?? L10n.t("dashboard.unavailable"))
            }
        }
    }
}

// MARK: - Диски

struct DisksCardView: View {
    @ObservedObject var service: MonitoringService
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        MetricCardFrame(card: .disks) {
            if let d = service.snapshot?.disk {
                HStack(spacing: 18) {
                    BigValue(text: Fmt.rate(d.readRate), caption: L10n.t("dashboard.disk.read"))
                    BigValue(text: Fmt.rate(d.writeRate), caption: L10n.t("dashboard.disk.write"))
                    Spacer()
                }
                .font(.body)
                SparklineView(series: [
                    spark("r", L10n.t("dashboard.disk.read"), p.chart[0], service.history, \.diskRead),
                    spark("w", L10n.t("dashboard.disk.write"), p.chart[3], service.history, \.diskWrite)
                ], unit: { Fmt.rate($0) })
                MetricRow(title: "IOPS", value: Fmt.decimal(d.iops, decimals: 0))
                Divider().overlay(p.border)
                if d.filesystems.isEmpty {
                    UnavailableView(message: L10n.t("dashboard.disk.noFS"))
                }
                ForEach(Array(d.filesystems.prefix(8).enumerated()), id: \.offset) { _, fs in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(verbatim: fs.mountPoint).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                            Text(verbatim: fs.type ?? "").font(.caption).foregroundColor(p.textSecondary)
                            Spacer()
                            Text(verbatim: "\(Fmt.bytes(fs.usedBytes)) / \(Fmt.bytes(fs.totalBytes))")
                                .font(.caption.monospacedDigit()).foregroundColor(p.textSecondary)
                        }
                        UsageBar(fraction: fs.usedFraction, color: p.level(fs.usedFraction * 100))
                    }
                }
                if d.filesystems.count > 8 {
                    Text(verbatim: "+\(d.filesystems.count - 8)").font(.caption).foregroundColor(p.textSecondary)
                }
            } else {
                UnavailableView(message: L10n.t("dashboard.unavailable"))
            }
        }
    }
}

// MARK: - Сеть

struct NetworkCardView: View {
    @ObservedObject var service: MonitoringService
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        MetricCardFrame(card: .network) {
            if let n = service.snapshot?.network {
                HStack(spacing: 18) {
                    BigValue(text: "↓ " + Fmt.rate(n.rxRate), caption: L10n.t("dashboard.net.rx"))
                    BigValue(text: "↑ " + Fmt.rate(n.txRate), caption: L10n.t("dashboard.net.tx"))
                    Spacer()
                }
                SparklineView(series: [
                    spark("rx", L10n.t("dashboard.net.rx"), p.chart[0], service.history, \.rx),
                    spark("tx", L10n.t("dashboard.net.tx"), p.chart[1], service.history, \.tx)
                ], unit: { Fmt.rate($0) })
                Divider().overlay(p.border)
                MetricRow(title: L10n.t("dashboard.net.received"), value: Fmt.bytes(n.rxTotal))
                MetricRow(title: L10n.t("dashboard.net.sent"), value: Fmt.bytes(n.txTotal))
                MetricRow(title: L10n.t("dashboard.net.connections"),
                          value: n.establishedConnections.map(String.init) ?? Fmt.dash)
                ForEach(Array(n.interfaces.prefix(4).enumerated()), id: \.offset) { _, i in
                    MetricRow(title: i.name, value: "↓ \(Fmt.rate(i.rxRate))  ↑ \(Fmt.rate(i.txRate))")
                }
            } else {
                UnavailableView(message: L10n.t("dashboard.unavailable"))
            }
        }
    }
}

// MARK: - Температура

struct TemperatureCardView: View {
    @ObservedObject var service: MonitoringService
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        MetricCardFrame(card: .temperature) {
            if let snap = service.snapshot, let temps = snap.temperatures ?? (snap.gpus?.isEmpty == false ? [] : nil) {
                HStack(spacing: 18) {
                    BigValue(text: Fmt.temperature(snap.cpuTemperature), caption: "CPU",
                             color: tempColor(snap.cpuTemperature, p))
                    BigValue(text: Fmt.temperature(snap.gpuTemperature), caption: "GPU",
                             color: tempColor(snap.gpuTemperature, p))
                    Spacer()
                }
                SparklineView(series: [spark("t", "CPU", p.chart[3], service.history, \.cpuTemp)],
                              unit: { Fmt.temperature($0) })
                Divider().overlay(p.border)
                let others = temps.filter { $0.group == .other }
                if others.isEmpty && temps.isEmpty {
                    UnavailableView(message: L10n.t("dashboard.temp.none"))
                }
                ForEach(Array(others.prefix(6).enumerated()), id: \.offset) { _, t in
                    MetricRow(title: t.label, value: Fmt.temperature(t.celsius))
                }
            } else {
                UnavailableView(message: L10n.t("dashboard.temp.unavailable"))
            }
        }
    }

    private func tempColor(_ t: Double?, _ p: Palette) -> Color? {
        guard let t else { return nil }
        return t >= 85 ? p.error : (t >= 70 ? p.warning : nil)
    }
}

// MARK: - Процессы

struct ProcessesCardView: View {
    @ObservedObject var service: MonitoringService
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        MetricCardFrame(card: .processes) {
            if let snap = service.snapshot, snap.topCPU != nil || snap.topMemory != nil {
                HStack(alignment: .top, spacing: 18) {
                    column(L10n.t("dashboard.proc.byCPU"), snap.topCPU, cpu: true, p)
                    column(L10n.t("dashboard.proc.byMemory"), snap.topMemory, cpu: false, p)
                }
                Text(L10n.t("dashboard.proc.note")).font(.caption2).foregroundColor(p.textSecondary)
            } else {
                UnavailableView(message: L10n.t("dashboard.proc.unavailable"))
            }
        }
    }

    private func column(_ title: String, _ list: [ProcessEntry]?, cpu: Bool, _ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption.weight(.semibold)).foregroundColor(p.textSecondary)
            if let list {
                ForEach(Array(list.prefix(5).enumerated()), id: \.offset) { _, e in
                    HStack {
                        Text(verbatim: e.command).font(.callout).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 6)
                        Text(verbatim: cpu ? Fmt.percent(e.cpu) : Fmt.bytes(e.rssBytes))
                            .font(.callout.monospacedDigit()).foregroundColor(p.textSecondary)
                    }
                    .help("PID \(e.pid) · \(e.user)")
                }
            } else {
                Text(Fmt.dash).foregroundColor(p.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}
