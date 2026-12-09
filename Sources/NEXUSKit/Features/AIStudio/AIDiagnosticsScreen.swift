import SwiftUI
import Charts

enum DiagPane: String, CaseIterable, Identifiable {
    case resources, instance, processes, performance, tools
    var id: String { rawValue }
    var title: String { L10n.t("ai.studio.diag.pane.\(rawValue)") }
}

/// Диагностика выбранного сервера: ресурсы (CPU, RAM, SWAP, несколько GPU, сеть), процессы ИИ, показатели экземпляров, команды и журнал.
struct AIDiagnosticsScreen: View {
    @ObservedObject var monitor: AIServerMonitorStore
    @ObservedObject var studio: AIStudioStore
    @ObservedObject var controller: AIInstanceController
    @ObservedObject var legacy: AIStore
    @ObservedObject var launches: AILaunchStore
    @ObservedObject var telemetry: AIInstanceTelemetryStore
    @ObservedObject var alerts: AIAlertCenter
    @ObservedObject var connection: ServerConnection
    @EnvironmentObject private var hub: AIStudioHub
    @State private var instanceID = ""
    @EnvironmentObject private var themes: ThemeStore
    @State private var pane: DiagPane = .resources
    @State private var minutes = 15

    private var p: Palette { themes.palette }

    /// Оценка предупреждений: оборудование и память сервера, процесс, API и runtime каждого экземпляра. Только наблюдение.
    private func reevaluate() {
        var all = AIAlertEvaluator.evaluate(server: monitor.snapshot)
        let interval = hub.settings.settings.monitorInterval
        for inst in studio.registry.instances {
            let info = controller.status(inst.id)
            let rec = launches.latest(instanceID: inst.id)
            let spec = try? studio.launchSpec(for: inst.id)
            let tel = telemetry.runtime[inst.id]
            let input = AIAlertInput(instanceID: inst.id, instanceName: inst.name, status: info.status, health: info.apiHealth, process: telemetry.details[inst.id], layout: rec?.layout,
                                     requestedGPULayers: spec?.process.gpuLayers, runtime: tel == nil ? nil : telemetry.metrics(inst.id, logContext: rec?.layout.contextSize), runtimeMetricsStatus: tel?.metricsStatus,
                                     logProblems: (telemetry.problems[inst.id] ?? []).map(\.text), dataAge: info.lastUpdate.map { Date().timeIntervalSince($0) }, pollInterval: interval)
            all += AIAlertEvaluator.evaluate(input)
        }
        alerts.update(all)
    }

    private var panePicker: some View {
        Picker("", selection: $pane) { ForEach(DiagPane.allCases) { Text($0.title).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
    }

    @ViewBuilder private var periodControls: some View {
        if pane == .resources {
            HStack(spacing: 10) {
                Picker("", selection: $minutes) { Text(L10n.t("ai.period.5")).tag(5); Text(L10n.t("ai.period.15")).tag(15); Text(L10n.t("ai.period.60")).tag(60) }.pickerStyle(.menu).labelsHidden().fixedSize()
                if let d = monitor.lastUpdate { Text(Fmt.time(d)).font(.caption).foregroundColor(p.textSecondary) }
                Button { Task { await monitor.refreshOnce() } } label: { Image(systemName: "arrow.clockwise") }.help(L10n.t("ai.refresh"))
            }
        } else { EmptyView() }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Раздел и период в одной строке; в узком окне период переносится ниже.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { panePicker; Spacer(minLength: 0); periodControls }
                VStack(alignment: .leading, spacing: 8) { panePicker; periodControls }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 8)
            AIAlertsPanel(center: alerts)
            if monitor.isSlowedDown { Label(L10n.t("ai.studio.diag.slowed", Int(monitor.effectiveInterval)), systemImage: "tortoise").font(.caption).foregroundColor(p.warning).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.bottom, 4) }
            if let i = monitor.issue { Label(i, systemImage: "wifi.exclamationmark").font(.caption).foregroundColor(p.warning).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.bottom, 4) }
            Rectangle().fill(p.border).frame(height: 1)
            ScrollView {
                Group {
                    switch pane {
                    case .resources: DiagResourcesPane(monitor: monitor, minutes: minutes)
                    case .instance: AIInstanceDiagView(studio: studio, controller: controller, launches: launches, telemetry: telemetry, monitor: monitor, instanceID: $instanceID)
                    case .processes: DiagProcessesPane(monitor: monitor, controller: controller, studio: studio, connection: connection)
                    case .performance: DiagPerformancePane(studio: studio, controller: controller, serverID: studio.serverID, perf: hub.perf)
                    case .tools: AIToolsHost(studio: studio, legacy: legacy, connection: connection)
                    }
                }.padding(16).frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .onAppear { if instanceID.isEmpty || studio.instance(instanceID) == nil { instanceID = studio.registry.instances.first?.id ?? "" }; monitor.start(interval: hub.settings.settings.monitorInterval); controller.startPolling(interval: hub.settings.settings.refreshInterval) }
        .onDisappear { monitor.stop(); telemetry.stop() }
        .onChange(of: monitor.lastUpdate) { _ in reevaluate() }
        .onChange(of: telemetry.lastUpdate) { _ in reevaluate() }
        .onChange(of: controller.info) { _ in reevaluate() }
        .onChange(of: pane) { v in
            if v == .instance { telemetry.start(instanceID: { instanceID }, interval: hub.settings.settings.monitorInterval) } else { telemetry.stop() }
        }
        .onChange(of: hub.settings.settings.monitorInterval) { v in monitor.start(interval: v) }
    }
}

// MARK: - Ресурсы

private struct DiagResourcesPane: View {
    @ObservedObject var monitor: AIServerMonitorStore
    let minutes: Int
    @EnvironmentObject private var themes: ThemeStore

    private var p: Palette { themes.palette }

    private var points: [AIServerHistoryPoint] {
        let from = Date().addingTimeInterval(-Double(minutes) * 60)
        let list = monitor.history.filter { $0.date >= from }
        let step = max(1, list.count / 300)
        return step == 1 ? list : list.enumerated().filter { $0.offset % step == 0 }.map(\.element)
    }

    /// Устройства для графиков: идентификатор → подпись.
    private var devices: [(id: String, title: String)] {
        guard let s = monitor.snapshot else { return [] }
        return s.base.gpus.map { ("nv\($0.index)", $0.name) } + s.otherGPUs.map { ($0.id, $0.title) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let s = monitor.snapshot {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 12, alignment: .top)], spacing: 12) {
                    CardView { cpuCard(s).frame(maxWidth: .infinity, alignment: .leading) }
                    CardView { ramCard(s).frame(maxWidth: .infinity, alignment: .leading) }
                    ForEach(s.base.gpus) { g in CardView { nvidiaCard(g, s).frame(maxWidth: .infinity, alignment: .leading) } }
                    ForEach(s.otherGPUs) { g in CardView { otherCard(g).frame(maxWidth: .infinity, alignment: .leading) } }
                    CardView { netCard(s).frame(maxWidth: .infinity, alignment: .leading) }
                }
                if s.base.gpus.isEmpty && s.otherGPUs.isEmpty {
                    Label(s.base.gpuProblem ?? L10n.t("ai.gpu.none"), systemImage: "info.circle").font(.callout).foregroundColor(p.textSecondary)
                }
                Text(L10n.t("ai.studio.diag.noPool")).font(.caption).foregroundColor(p.textSecondary)
                charts
            } else {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text(L10n.t("ai.studio.diag.collecting")).font(.callout).foregroundColor(p.textSecondary) }
            }
        }
    }

    private func title(_ t: String) -> some View { Text(t).font(.headline) }

    private func cpuCard(_ s: AIServerSnapshot) -> some View {
        let b = s.base
        return VStack(alignment: .leading, spacing: 6) {
            title("CPU")
            if let m = monitor.staticInfo?.cpu { Text(verbatim: m.model).font(.caption).foregroundColor(p.textSecondary); MetricRow(title: L10n.t("ai.cpu.cores"), value: L10n.t("ai.cpu.coresValue", m.physicalCores, m.logical)) }
            BigValue(text: b.cpuTotal.map { Fmt.percent($0) } ?? Fmt.dash, color: p.level(b.cpuTotal))
            MetricRow(title: L10n.t("ai.cpu.freq"), value: Fmt.frequency(mhz: b.cpuFrequencyMHz))
            MetricRow(title: L10n.t("ai.studio.diag.cpuTemp"), value: s.cpuTemperature.map { Fmt.temperature($0) } ?? L10n.t("ai.metric.unavailable"), valueColor: (s.cpuTemperature ?? 0) > 85 ? p.error : nil)
            if let sensor = s.cpuTemperatureSensor { Text(L10n.t("ai.studio.diag.sensor", sensor)).font(.caption2).foregroundColor(p.textSecondary) }
            else { Text(L10n.t("ai.studio.diag.noSensor")).font(.caption2).foregroundColor(p.textSecondary) }
            if let l = b.loadAverage { MetricRow(title: L10n.t("ai.cpu.load"), value: String(format: "%.2f · %.2f · %.2f", l.0, l.1, l.2)) }
            if !b.cpuPerCore.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 70), spacing: 6)], spacing: 4) {
                    ForEach(Array(b.cpuPerCore.enumerated()), id: \.offset) { i, v in
                        VStack(alignment: .leading, spacing: 1) { Text(verbatim: "#\(i) \(Fmt.percent(v))").font(.system(size: 9)).foregroundColor(p.textSecondary); UsageBar(fraction: v / 100, color: p.level(v)).frame(height: 4) }
                    }
                }
            }
        }
    }

    private func ramCard(_ s: AIServerSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            title("RAM / SWAP")
            if let m = s.base.memory {
                BigValue(text: Fmt.percent(m.usedPercent), color: p.level(m.usedPercent))
                UsageBar(fraction: m.usedPercent / 100, color: p.level(m.usedPercent))
                MetricRow(title: L10n.t("ai.ram.used"), value: "\(Fmt.bytes(m.used)) / \(Fmt.bytes(m.total))")
                MetricRow(title: L10n.t("ai.ram.available"), value: Fmt.bytes(m.available))
                MetricRow(title: L10n.t("ai.ram.free"), value: Fmt.bytes(m.free))
                MetricRow(title: L10n.t("ai.ram.cache"), value: Fmt.bytes(m.cached + m.buffers))
                MetricRow(title: "SWAP", value: m.swapTotal == 0 ? L10n.t("ai.ram.noSwap") : "\(Fmt.bytes(m.swapUsed)) / \(Fmt.bytes(m.swapTotal))")
            } else { Text(L10n.t("ai.noData")).foregroundColor(p.textSecondary) }
        }
    }

    private func nvidiaCard(_ g: AIGPUSample, _ s: AIServerSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { title("GPU \(g.index)"); Text("NVIDIA").font(.caption2).padding(.horizontal, 5).background(p.accent.opacity(0.2)).clipShape(Capsule()) }
            Text(verbatim: g.name).font(.caption).foregroundColor(p.textSecondary)
            BigValue(text: g.loadPercent.map { Fmt.percent($0) } ?? Fmt.dash, caption: g.loadFromVRAM ? L10n.t("gpu.load.fromVRAM") : nil, color: p.level(g.loadPercent))
            if let pct = g.memoryPercent { UsageBar(fraction: pct / 100, color: p.level(pct)) }
            MetricRow(title: "VRAM", value: g.memoryUsedMiB.flatMap { u in g.memoryTotalMiB.map { "\(Fmt.bytes(UInt64(u * 1_048_576))) / \(Fmt.bytes(UInt64($0 * 1_048_576)))" } } ?? Fmt.dash)
            MetricRow(title: L10n.t("ai.gpu.vramFree"), value: g.memoryFreeMiB.map { Fmt.bytes(UInt64($0 * 1_048_576)) } ?? Fmt.dash)
            MetricRow(title: L10n.t("ai.gpu.temp"), value: Fmt.temperature(g.temperature), valueColor: (g.temperature ?? 0) > 80 ? p.error : nil)
            MetricRow(title: L10n.t("ai.gpu.power"), value: g.powerLimitWatts == nil ? Fmt.power(g.powerWatts) : "\(Fmt.power(g.powerWatts)) / \(Fmt.power(g.powerLimitWatts))")
            MetricRow(title: L10n.t("ai.gpu.clockGr"), value: Fmt.frequency(mhz: g.graphicsClockMHz))
            MetricRow(title: L10n.t("ai.gpu.clockMem"), value: Fmt.frequency(mhz: g.memoryClockMHz))
            MetricRow(title: L10n.t("ai.gpu.state"), value: g.pState ?? Fmt.dash)
            if let v = s.base.processVRAMMiB { MetricRow(title: L10n.t("ai.gpu.byModel"), value: Fmt.bytes(UInt64(v * 1_048_576))) }
        }
    }

    private func otherCard(_ g: AIOtherGPU) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { title(g.card); Text(g.vendor).font(.caption2).padding(.horizontal, 5).background(p.accent.opacity(0.2)).clipShape(Capsule()) }
            Text(verbatim: g.title).font(.caption).foregroundColor(p.textSecondary)
            BigValue(text: g.loadPercent.map { Fmt.percent($0) } ?? Fmt.dash, caption: g.loadFromVRAM ? L10n.t("gpu.load.fromVRAM") : nil, color: p.level(g.loadPercent))
            if let pct = g.vramPercent { UsageBar(fraction: pct / 100, color: p.level(pct)) }
            MetricRow(title: "VRAM", value: g.vramUsedBytes.flatMap { u in g.vramTotalBytes.map { "\(Fmt.bytes(u)) / \(Fmt.bytes($0))" } } ?? Fmt.dash)
            MetricRow(title: L10n.t("ai.gpu.temp"), value: Fmt.temperature(g.temperature))
            MetricRow(title: L10n.t("ai.gpu.power"), value: Fmt.power(g.powerWatts))
            MetricRow(title: L10n.t("ai.gpu.clockGr"), value: g.coreClockMHz.map { Fmt.frequency(mhz: $0) } ?? L10n.t("ai.metric.unavailable"))
            MetricRow(title: L10n.t("ai.gpu.clockMem"), value: g.memoryClockMHz.map { Fmt.frequency(mhz: $0) } ?? L10n.t("ai.metric.unavailable"))
            if let t = g.gttTotalBytes { MetricRow(title: L10n.t("ai.studio.diag.gtt"), value: "\(Fmt.bytes(g.gttUsedBytes)) / \(Fmt.bytes(t))") }
            if g.vramTotalBytes == nil && g.busyPercent == nil && g.temperature == nil { Text(L10n.t("ai.studio.diag.noMetrics")).font(.caption).foregroundColor(p.textSecondary) }
        }
    }

    private func netCard(_ s: AIServerSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            title(L10n.t("ai.studio.diag.network"))
            if s.network.isEmpty { Text(L10n.t("ai.noData")).font(.callout).foregroundColor(p.textSecondary) }
            ForEach(s.network.prefix(4)) { n in
                MetricRow(title: n.interface, value: "↓ \(Fmt.rate(n.rxBytesPerSecond))  ↑ \(Fmt.rate(n.txBytesPerSecond))")
            }
        }
    }

    // MARK: Графики

    @ViewBuilder private var charts: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 380), spacing: 12, alignment: .top)], spacing: 12) {
            SeriesChart(title: L10n.t("ai.chart.cpu"), unit: .percent, palette: p, series: [("CPU", p.chart[0], points.compactMap { pt in pt.cpu.map { (pt.date, $0) } })])
            SeriesChart(title: L10n.t("ai.studio.diag.chart.cpuTemp"), unit: .degrees, palette: p, series: [("CPU", p.chart[3], points.compactMap { pt in pt.cpuTemperature.map { (pt.date, $0) } })])
            SeriesChart(title: "RAM / SWAP, %", unit: .percent, palette: p, series: [("RAM", p.chart[2], points.compactMap { pt in pt.ramPercent.map { (pt.date, $0) } }), ("SWAP", p.chart[3], points.compactMap { pt in pt.swapPercent.map { (pt.date, $0) } })])
            if !devices.isEmpty {
                SeriesChart(title: L10n.t("ai.studio.diag.chart.gpu"), unit: .percent, palette: p, series: devices.enumerated().map { i, d in (d.title, p.chart[(i + 1) % p.chart.count], points.compactMap { pt in pt.devices[d.id]?.utilization.map { (pt.date, $0) } }) })
                SeriesChart(title: L10n.t("ai.studio.diag.chart.vram"), unit: .percent, palette: p, series: devices.enumerated().map { i, d in (d.title, p.chart[(i + 1) % p.chart.count], points.compactMap { pt in pt.devices[d.id]?.vramPercent.map { (pt.date, $0) } }) })
                SeriesChart(title: L10n.t("ai.studio.diag.chart.temp"), unit: .degrees, palette: p, series: devices.enumerated().map { i, d in (d.title, p.chart[(i + 1) % p.chart.count], points.compactMap { pt in pt.devices[d.id]?.temperature.map { (pt.date, $0) } }) })
                SeriesChart(title: L10n.t("ai.studio.diag.chart.power"), unit: .watts, palette: p, series: devices.enumerated().map { i, d in (d.title, p.chart[(i + 1) % p.chart.count], points.compactMap { pt in pt.devices[d.id]?.powerWatts.map { (pt.date, $0) } }) })
            }
            SeriesChart(title: L10n.t("ai.studio.diag.chart.net"), unit: .rate, palette: p, series: [("↓", p.chart[1], points.compactMap { pt in pt.rxBytesPerSecond.map { (pt.date, $0) } }), ("↑", p.chart[4], points.compactMap { pt in pt.txBytesPerSecond.map { (pt.date, $0) } })])
        }
        Text(L10n.t("ai.monitor.history.note")).font(.caption).foregroundColor(p.textSecondary)
    }
}

/// График нескольких рядов. Ряд без данных не рисуется; если данных нет совсем — показывается пояснение.
struct SeriesChart: View {
    enum Unit { case percent, degrees, watts, rate, bytes, tokensPerSecond }
    let title: String
    let unit: Unit
    let palette: Palette
    let series: [(name: String, color: Color, points: [(Date, Double)])]

    private func label(_ v: Double) -> String {
        switch unit { case .percent: return "\(Int(v))%"; case .degrees: return "\(Int(v))°"; case .watts: return "\(Int(v)) Вт"; case .rate: return Fmt.rate(v); case .bytes: return Fmt.bytes(v.safeUInt64); case .tokensPerSecond: return Fmt.decimal(v, decimals: 1) + " ток/с" }
    }

    var body: some View {
        let shown = series.filter { $0.points.count >= 1 }
        let hasLine = shown.contains { $0.points.count >= 2 }
        CardView {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(title).font(.callout.weight(.semibold))
                    Spacer()
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, s in
                        HStack(spacing: 3) { Circle().fill(s.color).frame(width: 7, height: 7); Text(verbatim: s.name).font(.system(size: 10)).foregroundColor(palette.textSecondary).lineLimit(1)
                            if let last = s.points.last { Text(verbatim: label(last.1)).font(.system(size: 10).monospacedDigit()).foregroundColor(s.color) } }
                    }
                }
                if !hasLine {
                    Text(shown.isEmpty ? L10n.t("ai.studio.diag.noSeries") : L10n.t("ai.chart.collecting")).font(.caption).foregroundColor(palette.textSecondary).frame(maxWidth: .infinity, minHeight: 100)
                } else {
                    Chart {
                        ForEach(Array(shown.enumerated()), id: \.offset) { _, s in
                            ForEach(Array(s.points.enumerated()), id: \.offset) { _, pt in
                                LineMark(x: .value("t", pt.0), y: .value("v", pt.1), series: .value("s", s.name)).foregroundStyle(s.color).interpolationMethod(.monotone)
                            }
                        }
                    }
                    .chartYScale(domain: unit == .percent ? 0...100 : 0...(max(1, shown.flatMap { $0.points.map(\.1) }.max() ?? 1) * 1.15))
                    .chartYAxis { AxisMarks(position: .leading) { v in
                        AxisGridLine().foregroundStyle(palette.border.opacity(0.5))
                        AxisValueLabel { if let d = v.as(Double.self) { Text(verbatim: label(d)).font(.system(size: 9)).foregroundColor(palette.textSecondary) } }
                    } }
                    .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) { _ in AxisValueLabel(format: .dateTime.hour().minute().second(), centered: false).foregroundStyle(palette.textSecondary) } }
                    .environment(\.locale, Locale(identifier: "ru_RU"))
                    .frame(height: 110)
                }
            }
        }
    }
}

// MARK: - Процессы ИИ

private struct DiagProcessesPane: View {
    @ObservedObject var monitor: AIServerMonitorStore
    @ObservedObject var controller: AIInstanceController
    @ObservedObject var studio: AIStudioStore
    @ObservedObject var connection: ServerConnection
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var terminal: TerminalWorkspace
    @EnvironmentObject private var app: AppState

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("ai.studio.diag.procs")).font(.headline)
            Text(L10n.t("ai.studio.diag.procs.hint")).font(.caption).foregroundColor(p.textSecondary)
            let procs = monitor.snapshot?.processes ?? []
            CardView {
                if procs.isEmpty { UnavailableView(message: monitor.snapshot == nil ? L10n.t("ai.studio.diag.collecting") : L10n.t("ai.procs.empty")) }
                else {
                    VStack(spacing: 0) {
                        ForEach(procs) { pr in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 6) {
                                        Text(verbatim: pr.name).font(.callout.weight(.semibold))
                                        if let inst = studio.registry.instances.first(where: { controller.status($0.id).pid == pr.pid }) { Text(verbatim: inst.name).font(.caption2).padding(.horizontal, 5).background(p.accent.opacity(0.2)).clipShape(Capsule()) }
                                    }
                                    Text(verbatim: pr.command).font(.system(size: 10.5, design: .monospaced)).foregroundColor(p.textSecondary).lineLimit(2).textSelection(.enabled)
                                }
                                Spacer()
                                Group {
                                    stat("PID", String(pr.pid)); stat("CPU", Fmt.percent(pr.cpuPercent)); stat("RAM", Fmt.bytes(pr.rssBytes)); stat(L10n.t("ai.procs.uptime"), pr.uptimeSeconds.map { Fmt.duration(Double($0)) } ?? Fmt.dash)
                                }
                                Button { _ = terminal.openTab(server: connection.id, title: "top -H \(pr.pid)", command: "top -H -p \(pr.pid)"); app.selectedSection = .terminal } label: { Image(systemName: "terminal") }.buttonStyle(.clickingBorderless).textSelection(.disabled).help(L10n.t("ai.procs.topTerminal"))
                            }.padding(.vertical, 6)
                            Divider().opacity(0.4)
                        }
                    }
                }
            }
        }
    }

    private func stat(_ k: String, _ v: String) -> some View {
        VStack(alignment: .trailing, spacing: 1) { Text(k).font(.caption2).foregroundColor(p.textSecondary); Text(verbatim: v).font(.callout.monospacedDigit()) }.frame(minWidth: 70, alignment: .trailing)
    }
}

// MARK: - Производительность экземпляров

private struct DiagPerformancePane: View {
    @ObservedObject var studio: AIStudioStore
    @ObservedObject var controller: AIInstanceController
    let serverID: UUID
    @ObservedObject var perf: AIPerfStore
    @EnvironmentObject private var hub: AIStudioHub
    @EnvironmentObject private var themes: ThemeStore
    @State private var instanceID = ""
    @State private var promptTokens = 512
    @State private var maxTokens = 128
    @State private var message: String?
    @State private var selection = Set<UUID>()

    private var p: Palette { themes.palette }

    var body: some View {
        let entries = perf.entries.filter { instanceID.isEmpty || $0.instanceID == instanceID }
        VStack(alignment: .leading, spacing: 14) {
            CardView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L10n.t("ai.studio.perf.title")).font(.headline)
                    Text(L10n.t("ai.studio.perf.hint")).font(.caption).foregroundColor(p.textSecondary)
                    HStack(spacing: 14) {
                        Picker(L10n.t("ai.studio.diag.instance"), selection: $instanceID) { ForEach(studio.registry.instances) { Text(verbatim: $0.name).tag($0.id) } }.frame(width: 280)
                        Stepper(L10n.t("ai.bench.promptTokens", promptTokens), value: $promptTokens, in: 64...8192, step: 64)
                        Stepper(L10n.t("ai.bench.genTokens", maxTokens), value: $maxTokens, in: 16...2048, step: 16)
                    }
                    HStack {
                        Button { Task { await run() } } label: { Label(L10n.t("ai.studio.perf.run"), systemImage: "speedometer") }.buttonStyle(.clickingProminent)
                            .disabled(instanceID.isEmpty || hub.perfRunning != nil || controller.status(instanceID).status != .running)
                        if hub.perfRunning != nil { ProgressView().controlSize(.small); Text(L10n.t("ai.test.running")).font(.caption).foregroundColor(p.textSecondary) }
                        else if controller.status(instanceID).status != .running { Text(L10n.t("ai.studio.perf.needRunning")).font(.caption).foregroundColor(p.textSecondary) }
                    }
                    if let m = message { Text(verbatim: m).font(.callout).foregroundColor(p.warning) }
                    liveCard
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            CardView {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(L10n.t("ai.studio.perf.results")).font(.headline)
                        Spacer()
                        Button(role: .destructive) { perf.delete(selection); selection = [] } label: { Label(L10n.t("ai.bench.delete"), systemImage: "trash") }.disabled(selection.isEmpty)
                    }
                    if entries.isEmpty { UnavailableView(message: L10n.t("ai.studio.perf.empty")) }
                    chart(entries)
                    ForEach(entries.prefix(60)) { e in row(e); Divider().opacity(0.4) }
                    Text(L10n.t("ai.studio.perf.note")).font(.caption).foregroundColor(p.textSecondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onAppear { if instanceID.isEmpty { instanceID = studio.registry.instances.first?.id ?? "" } }
    }

    /// Текущее потребление экземпляра: данные из опроса, без оценок.
    @ViewBuilder private var liveCard: some View {
        let i = controller.status(instanceID)
        if i.pid != nil {
            HStack(spacing: 20) {
                live("PID", i.pid.map(String.init) ?? Fmt.dash); live("RAM", Fmt.bytes(i.rssBytes)); live("VRAM", i.vramMiB.map { Fmt.bytes(UInt64($0 * 1_048_576)) } ?? Fmt.dash)
                live(L10n.t("ai.info.uptime"), i.uptimeSeconds.map { Fmt.duration(Double($0)) } ?? Fmt.dash)
            }
        }
    }

    private func live(_ k: String, _ v: String) -> some View { VStack(alignment: .leading, spacing: 1) { Text(k).font(.caption2).foregroundColor(p.textSecondary); Text(verbatim: v).font(.callout.monospacedDigit()) } }

    @ViewBuilder private func chart(_ entries: [AIPerfEntry]) -> some View {
        let list = Array(entries.filter { $0.generationPerSecond != nil }.prefix(40).reversed())
        if list.count >= 2 {
            Chart(Array(list.enumerated()), id: \.offset) { _, e in
                LineMark(x: .value("t", e.date), y: .value("ток/с", e.generationPerSecond ?? 0)).foregroundStyle(p.chart[1])
                PointMark(x: .value("t", e.date), y: .value("ток/с", e.generationPerSecond ?? 0)).foregroundStyle(e.source == .test ? p.chart[0] : p.chart[1])
            }
            .chartYAxisLabel(L10n.t("ai.bench.chartY")).frame(height: 110)
        }
    }

    private func row(_ e: AIPerfEntry) -> some View {
        let sel = selection.contains(e.id)
        return HStack(alignment: .top, spacing: 10) {
            Button { if sel { selection.remove(e.id) } else { selection.insert(e.id) } } label: { Image(systemName: sel ? "checkmark.square.fill" : "square") }.buttonStyle(.clickingPlain).textSelection(.disabled)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: Fmt.dateTime(e.date)).font(.callout.weight(.medium))
                    Text(verbatim: e.instanceName).font(.caption).foregroundColor(p.textSecondary)
                    Text(e.source == .test ? L10n.t("ai.studio.perf.sourceTest") : L10n.t("ai.studio.perf.sourceChat")).font(.caption2).padding(.horizontal, 5).background(p.accent.opacity(0.2)).clipShape(Capsule())
                }
                HStack(spacing: 14) {
                    stat(L10n.t("ai.bench.tokens"), "\(e.promptTokens.map(String.init) ?? "—") → \(e.completionTokens.map(String.init) ?? "—")")
                    stat(L10n.t("ai.bench.promptSpeed"), e.promptPerSecond.map { Fmt.decimal($0, decimals: 1) })
                    stat(L10n.t("ai.bench.genSpeed"), e.generationPerSecond.map { Fmt.decimal($0, decimals: 1) })
                    stat(L10n.t("ai.bench.time"), e.seconds.map { Fmt.decimal($0, decimals: 1) + " " + L10n.t("unit.sec") })
                    if e.source == .test { stat(L10n.t("ai.studio.perf.peakRAM"), e.peakRSSBytes.map { Fmt.bytes($0) }); stat(L10n.t("ai.studio.perf.peakVRAM"), e.peakVRAMMiB.map { Fmt.bytes(UInt64($0 * 1_048_576)) }) }
                }
            }
        }
    }

    private func stat(_ k: String, _ v: String?) -> some View { VStack(alignment: .leading, spacing: 1) { Text(k).font(.caption2).foregroundColor(p.textSecondary); Text(verbatim: v ?? Fmt.dash).font(.callout.monospacedDigit()) } }

    private func run() async {
        message = nil
        switch await hub.runPerformanceTest(serverID: serverID, instanceID: instanceID, promptTokens: promptTokens, maxTokens: maxTokens) {
        case .success: break
        case .failure(let e): message = e.errorDescription
        }
    }
}

/// Панель предупреждений: активные и недавно снятые. Только наблюдение — действий над экземплярами здесь нет.
struct AIAlertsPanel: View {
    @ObservedObject var center: AIAlertCenter
    @EnvironmentObject private var themes: ThemeStore
    @State private var open = false

    private var p: Palette { themes.palette }

    private func color(_ s: AIAlert.Severity) -> Color { s == .critical ? p.error : (s == .warning ? p.warning : p.accent) }

    var body: some View {
        let worst = center.highestSeverity
        // Пока предупреждать не о чем и не было, строка не занимает место.
        if !center.active.isEmpty || !center.recent.isEmpty {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.easeInOut(duration: 0.15)) { open.toggle() } } label: {
                HStack(spacing: 8) {
                    Image(systemName: worst == nil ? "checkmark.shield" : "exclamationmark.triangle.fill").foregroundColor(worst.map(color) ?? p.success)
                    Text(center.active.isEmpty ? L10n.t("ai.alert.none") : L10n.t("ai.alert.title") + ": \(center.active.count)").font(.caption.weight(.semibold)).foregroundColor(worst.map(color) ?? p.textSecondary)
                    Spacer()
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption2).foregroundColor(p.textSecondary)
                }.padding(.horizontal, 14).padding(.vertical, 5).contentShape(Rectangle())
            }.buttonStyle(.clickingPlain).textSelection(.disabled)
            if open {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(center.active) { e in
                        HStack(alignment: .top, spacing: 8) {
                            Circle().fill(color(e.alert.severity)).frame(width: 8, height: 8).padding(.top, 4)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: e.alert.title).font(.callout.weight(.medium))
                                Text(verbatim: e.alert.detail).font(.caption).foregroundColor(p.textSecondary)
                                HStack(spacing: 6) {
                                    Text(e.alert.severity.title + " · " + e.alert.category.title).font(.caption2).foregroundColor(color(e.alert.severity))
                                    MetricBadge(confidence: .confirmed, source: e.alert.source, updatedAt: e.since)
                                    Text(L10n.t("ai.alert.since", Fmt.time(e.since))).font(.caption2).foregroundColor(p.textSecondary)
                                }
                            }
                        }
                    }
                    if !center.recent.isEmpty {
                        Text(L10n.t("ai.alert.recent")).font(.caption.weight(.semibold)).foregroundColor(p.textSecondary).padding(.top, 4)
                        ForEach(center.recent.prefix(6)) { e in
                            Text("\(e.alert.title) · \(L10n.t("ai.alert.resolved", e.resolvedAt.map { Fmt.time($0) } ?? ""))").font(.caption).foregroundColor(p.textSecondary)
                        }
                    }
                    Text(L10n.t("ai.alert.observeOnly")).font(.caption2).foregroundColor(p.textSecondary)
                }.padding(.horizontal, 14).padding(.bottom, 8).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background((worst.map(color) ?? p.textSecondary).opacity(0.08))
        }
    }
}
