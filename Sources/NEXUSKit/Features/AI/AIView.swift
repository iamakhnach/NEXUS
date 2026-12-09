import SwiftUI
import Charts

struct AIRoute: View {
    var body: some View {
        AdminRoute(section: .ai) { conn, bundle in AIScreen(store: bundle.ai, connection: conn) }
    }
}

enum AITab: String, CaseIterable, Identifiable {
    case control, monitor, processes, api, bench, diagnostics, logs
    var id: String { rawValue }
    var title: String { L10n.t("ai.tab.\(rawValue)") }
    var icon: String {
        switch self {
        case .control: return "power.circle"
        case .monitor: return "waveform.path.ecg"
        case .processes: return "cpu"
        case .api: return "network"
        case .bench: return "speedometer"
        case .diagnostics: return "stethoscope"
        case .logs: return "text.alignleft"
        }
    }
}

struct AIScreen: View {
    @ObservedObject var store: AIStore
    @ObservedObject var connection: ServerConnection
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var workspace: AdminWorkspace
    @State private var tab: AITab = .control
    @State private var editing: AIModelProfile?
    @State private var confirmRestart = false
    @State private var confirmStop = false
    @State private var reportText: String?

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(p.border).frame(height: 1)
            if let issue = store.connectionIssue {
                Label(issue, systemImage: "wifi.exclamationmark").font(.caption).foregroundColor(p.warning)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 5).background(p.warning.opacity(0.12))
            }
            ScrollView {
                Group {
                    switch tab {
                    case .control: AIControlTab(store: store, tab: $tab, confirmRestart: $confirmRestart, confirmStop: $confirmStop)
                    case .monitor: AIMonitorTab(store: store)
                    case .processes: AIProcessesTab(store: store, connection: connection)
                    case .api: AIAPITab(store: store)
                    case .bench: AIBenchTab(store: store)
                    case .diagnostics: AIDiagnosticsTab(store: store, connection: connection)
                    case .logs: AILogsTab(store: store)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .background(p.background)
        .overlay(alignment: .bottom) { NoticeBanner(text: $store.notice, palette: p) }
        .onAppear { store.start() }
        .onDisappear { store.stop() }
        .privilegePrompt(workspace.bundle(for: connection).executor)
        .sheet(item: $editing) { prof in AIProfileEditor(store: store, draft: prof) }
        .sheet(isPresented: Binding(get: { reportText != nil }, set: { if !$0 { reportText = nil } })) { AIReportSheet(text: reportText ?? "") }
        .confirmationDialog(L10n.t("ai.restart.title", store.profile.name), isPresented: $confirmRestart, titleVisibility: .visible) {
            Button(L10n.t("ai.restart.confirm"), role: .destructive) { Task { await store.restartModel() } }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        } message: { Text(L10n.t("ai.restart.message")) }
        .confirmationDialog(L10n.t("ai.stop.title", store.profile.name), isPresented: $confirmStop, titleVisibility: .visible) {
            Button(L10n.t("ai.stop.confirm"), role: .destructive) { Task { await store.stopModel() } }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        } message: { Text(L10n.t("ai.stop.message")) }
        .alert(L10n.t("ai.force.title"), isPresented: $store.offerForceStop) {
            Button(L10n.t("ai.force.confirm"), role: .destructive) { Task { await store.forceStop() } }
            Button(L10n.t("ai.force.wait"), role: .cancel) {}
        } message: { Text(L10n.t("ai.force.message", store.profile.stopTimeoutSeconds)) }
    }

    // MARK: Заголовок

    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "brain.head.profile").foregroundColor(p.accent)
                if store.profiles.count > 1 {
                    Picker("", selection: $store.selectedID) { ForEach(store.profiles) { Text(verbatim: $0.name).tag($0.id) } }
                        .labelsHidden().frame(width: 190).disabled(store.isBusy)
                } else {
                    Text(verbatim: store.profile.name).font(.title3.weight(.bold))
                }
                StateBadge(state: store.state, palette: p)
                if store.phase != .idle { ProgressView().controlSize(.small); Text(store.phase.title).font(.caption).foregroundColor(p.textSecondary) }
                if let s = store.benchStatus { ProgressView().controlSize(.small); Text(verbatim: s).font(.caption).foregroundColor(p.textSecondary) }
                if let h = store.heavyBusy { ProgressView().controlSize(.small); Text(verbatim: h).font(.caption).foregroundColor(p.textSecondary) }
                Spacer()
                Toggle(L10n.t("ai.auto"), isOn: $store.autoRefresh).toggleStyle(.checkbox).help(L10n.t("ai.auto.help"))
                Picker("", selection: $store.interval) { ForEach(AIStore.intervals, id: \.self) { Text(verbatim: "\(Int($0)) \(L10n.t("unit.sec"))").tag($0) } }
                    .labelsHidden().frame(width: 84).disabled(!store.autoRefresh)
                Button { Task { await store.refreshOnce(includeStatic: true) } } label: { Image(systemName: "arrow.clockwise") }.help(L10n.t("ai.refresh"))
                Button { reportText = AIReport.build(store: store) } label: { Image(systemName: "doc.text.magnifyingglass") }.help(L10n.t("ai.report"))
                Button { editing = store.profile } label: { Image(systemName: "slider.horizontal.3") }.help(L10n.t("ai.profile.edit")).disabled(store.isBusy)
            }
            Picker("", selection: $tab) {
                ForEach(AITab.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
        }
        .padding(.horizontal, 14).padding(.vertical, 10).background(p.backgroundSecondary)
    }
}

struct StateBadge: View {
    let state: AIModelState
    let palette: Palette

    private var color: Color {
        switch state {
        case .running: return palette.success
        case .starting: return palette.warning
        case .error: return palette.error
        case .external: return palette.accent
        case .stopped: return palette.textSecondary
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(state.title).font(.caption.weight(.semibold)).foregroundColor(color)
        }
        .padding(.horizontal, 9).padding(.vertical, 3).background(color.opacity(0.15)).clipShape(Capsule())
    }
}

// MARK: - Вкладка «Управление»

struct AIControlTab: View {
    @ObservedObject var store: AIStore
    @Binding var tab: AITab
    @Binding var confirmRestart: Bool
    @Binding var confirmStop: Bool
    @EnvironmentObject private var themes: ThemeStore
    @State private var detail: String?

    private var p: Palette { themes.palette }
    private var snap: AISnapshot? { store.snapshot }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            statusCard
            tiles
            if !store.preflight.isEmpty { preflightCard }
            if !store.startLog.isEmpty { startLogCard }
        }
    }

    // MARK: Состояние и кнопки

    private var statusCard: some View {
        let s = store.state
        let busy = store.isBusy
        let running: Bool = { if case .running = s { return true }; if case .starting = s { return true }; return false }()
        return CardView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text(L10n.t("ai.control.title")).font(.headline)
                    Spacer()
                    Text(verbatim: store.profile.name).font(.callout).foregroundColor(p.textSecondary)
                }
                switch s {
                case .error(let m): Label(m, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundColor(p.error)
                case .external(let pid): Label(L10n.t("ai.external.info", pid), systemImage: "info.circle").font(.callout).foregroundColor(p.accent)
                default: EmptyView()
                }
                Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 6) {
                    GridRow { info(L10n.t("ai.info.pid"), snap?.process.map { String($0.pid) } ?? Fmt.dash); info(L10n.t("ai.info.uptime"), snap?.process?.uptimeSeconds.map { Fmt.duration(Double($0)) } ?? Fmt.dash) }
                    GridRow { info(L10n.t("ai.info.api"), apiText); info(L10n.t("ai.info.port"), "\(store.profile.port) · " + L10n.t(snap?.portListening == true ? "ai.port.listening" : "ai.port.free")) }
                    GridRow { info(L10n.t("ai.info.model"), store.profile.modelFile); info(L10n.t("ai.info.address"), store.profile.baseURL + "/v1") }
                }
                HStack(spacing: 8) {
                    Button { Task { _ = await store.startModel() } } label: { Label(L10n.t("ai.start"), systemImage: "play.fill") }
                        .buttonStyle(.clickingProminent).disabled(busy || running || store.connection.state != .connected)
                    Button { confirmStop = true } label: { Label(L10n.t("ai.stop"), systemImage: "stop.fill") }
                        .disabled(busy || !running)
                    Button { confirmRestart = true } label: { Label(L10n.t("ai.restart"), systemImage: "arrow.clockwise") }
                        .disabled(busy || !running)
                    Divider().frame(height: 18)
                    Button { Task { await store.runPreflight() } } label: { Label(L10n.t("ai.preflight"), systemImage: "checklist") }.disabled(busy)
                    if case .external = s { Button(L10n.t("ai.adopt")) { Task { await store.adoptExternal() } }.disabled(busy).help(L10n.t("ai.adopt.help")) }
                    if store.preflight.contains(where: { $0.key == "apikey" && $0.status == .fail }) {
                        Button(L10n.t("ai.key.create")) { Task { await store.createKey() } }.disabled(busy).help(L10n.t("ai.key.help"))
                    }
                }
                DisclosureGroup(L10n.t("ai.command.title")) {
                    HStack(alignment: .top) {
                        Text(verbatim: store.profile.displayCommand).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        CopyButton(text: store.profile.displayCommand)
                    }
                    .padding(8).background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
                    Text(L10n.t("ai.command.hint")).font(.caption).foregroundColor(p.textSecondary)
                }
            }
        }
    }

    private var apiText: String {
        switch snap?.health {
        case .ok?: return L10n.t("ai.api.ready")
        case .loading?: return L10n.t("ai.api.loading")
        case .unauthorized?: return L10n.t("ai.api.unauthorized")
        case .error(let c)?: return L10n.t("ai.api.code", c)
        case .unreachable?, nil: return L10n.t("ai.api.down")
        }
    }

    private func info(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(.caption).foregroundColor(p.textSecondary)
            Text(verbatim: v).font(.callout).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
        }.frame(minWidth: 180, alignment: .leading)
    }

    // MARK: Компактные показатели

    private var tiles: some View {
        HStack(alignment: .top, spacing: 12) {
            tile(id: "gpu", title: "GPU", big: snap?.gpus.first?.loadPercent.map { Fmt.percent($0) } ?? Fmt.dash, level: snap?.gpus.first?.loadPercent,
                 lines: gpuLines)
            tile(id: "vram", title: "VRAM", big: snap?.gpus.first?.memoryPercent.map { Fmt.percent($0) } ?? Fmt.dash, level: snap?.gpus.first?.memoryPercent, lines: vramLines)
            tile(id: "cpu", title: "CPU", big: snap?.cpuTotal.map { Fmt.percent($0) } ?? Fmt.dash, level: snap?.cpuTotal, lines: cpuLines)
            tile(id: "ram", title: "RAM", big: snap?.memory.map { Fmt.percent($0.usedPercent) } ?? Fmt.dash, level: snap?.memory?.usedPercent, lines: ramLines)
        }
    }

    private var gpuLines: [String] {
        guard let g = snap?.gpus.first else { return [snap?.gpuProblem ?? L10n.t("ai.noData")] }
        return [g.name, g.temperature.map { Fmt.temperature($0) } ?? Fmt.dash]
    }
    private var vramLines: [String] {
        guard let g = snap?.gpus.first, let u = g.memoryUsedMiB, let t = g.memoryTotalMiB else { return [Fmt.dash] }
        return ["\(Fmt.bytes(UInt64(u * 1_048_576))) / \(Fmt.bytes(UInt64(t * 1_048_576)))"]
    }
    private var cpuLines: [String] {
        guard let s = snap else { return [Fmt.dash] }
        return [s.loadAverage.map { "load \(String(format: "%.2f", $0.0))" } ?? Fmt.dash, s.cpuFrequencyMHz.map { Fmt.frequency(mhz: $0) } ?? ""]
    }
    private var ramLines: [String] {
        guard let m = snap?.memory else { return [Fmt.dash] }
        return ["\(Fmt.bytes(m.used)) / \(Fmt.bytes(m.total))", L10n.t("ai.ram.avail", Fmt.bytes(m.available))]
    }

    private func tile(id: String, title: String, big: String, level: Double?, lines: [String]) -> some View {
        Button { detail = id } label: {
            CardView {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.caption.weight(.semibold)).foregroundColor(p.textSecondary)
                    BigValue(text: big, color: p.level(level))
                    ForEach(lines.filter { !$0.isEmpty }, id: \.self) { Text(verbatim: $0).font(.caption).foregroundColor(p.textSecondary).lineLimit(1) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .buttonStyle(.clickingPlain).textSelection(.disabled)
        .help(L10n.t("ai.tile.help"))
        .popover(isPresented: Binding(get: { detail == id }, set: { if !$0 { detail = nil } })) {
            AIDetailPopover(store: store, id: id).environmentObject(themes)
        }
    }

    // MARK: Проверки и журнал запуска

    private var preflightCard: some View {
        CardView {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("ai.preflight.title")).font(.headline)
                ForEach(store.preflight) { c in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: c.status == .ok ? "checkmark.circle.fill" : (c.status == .warn ? "exclamationmark.triangle.fill" : "xmark.octagon.fill"))
                            .foregroundColor(c.status == .ok ? p.success : (c.status == .warn ? p.warning : p.error))
                        Text(verbatim: c.message).font(.callout).textSelection(.enabled)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var startLogCard: some View {
        CardView {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(L10n.t("ai.startLog.title")).font(.headline)
                    Spacer()
                    Button(L10n.t("ai.tab.logs")) { tab = .logs }.buttonStyle(.clickingBorderless).textSelection(.disabled)
                }
                Text(verbatim: store.startLog.joined(separator: "\n")).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8).background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
    }
}

struct CopyButton: View {
    let text: String
    @State private var done = false
    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            done = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { done = false }
        } label: { Image(systemName: done ? "checkmark" : "doc.on.doc") }
            .buttonStyle(.clickingBorderless).textSelection(.disabled).help(L10n.t("ai.copy"))
    }
}

// MARK: - Подробности по показателю

struct AIDetailPopover: View {
    @ObservedObject var store: AIStore
    let id: String
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        VStack(alignment: .leading, spacing: 8) {
            switch id {
            case "gpu", "vram": GPUDetails(store: store, palette: p)
            case "cpu": CPUDetails(store: store, palette: p)
            default: RAMDetails(store: store, palette: p)
            }
        }
        .padding(16).frame(width: 360).background(p.card)
    }
}

struct GPUDetails: View {
    @ObservedObject var store: AIStore
    let palette: Palette

    var body: some View {
        let p = palette
        VStack(alignment: .leading, spacing: 8) {
            Text("GPU").font(.headline)
            if let gpus = store.snapshot?.gpus, !gpus.isEmpty {
                ForEach(gpus) { g in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: "#\(g.index) \(g.name)").font(.callout.weight(.medium))
                        MetricRow(title: L10n.t("ai.gpu.util"), value: (g.loadPercent.map { Fmt.percent($0) } ?? Fmt.dash) + (g.loadFromVRAM ? " · " + L10n.t("gpu.load.fromVRAM") : ""))
                        MetricRow(title: L10n.t("ai.gpu.memUtil"), value: g.memoryLoadPercent.map { Fmt.percent($0) } ?? Fmt.dash)
                        MetricRow(title: L10n.t("ai.gpu.vramUsed"), value: g.memoryUsedMiB.map { Fmt.bytes(UInt64($0 * 1_048_576)) } ?? Fmt.dash)
                        MetricRow(title: L10n.t("ai.gpu.vramFree"), value: g.memoryFreeMiB.map { Fmt.bytes(UInt64($0 * 1_048_576)) } ?? Fmt.dash)
                        MetricRow(title: L10n.t("ai.gpu.vramTotal"), value: g.memoryTotalMiB.map { Fmt.bytes(UInt64($0 * 1_048_576)) } ?? Fmt.dash)
                        if let pct = g.memoryPercent { UsageBar(fraction: pct / 100, color: p.level(pct)) }
                        MetricRow(title: L10n.t("ai.gpu.temp"), value: g.temperature.map { Fmt.temperature($0) } ?? Fmt.dash, valueColor: (g.temperature ?? 0) > 80 ? p.error : nil)
                        MetricRow(title: L10n.t("ai.gpu.power"), value: g.powerLimitWatts == nil ? Fmt.power(g.powerWatts) : "\(Fmt.power(g.powerWatts)) / \(Fmt.power(g.powerLimitWatts))")
                        MetricRow(title: L10n.t("ai.gpu.clockGr"), value: Fmt.frequency(mhz: g.graphicsClockMHz))
                        MetricRow(title: L10n.t("ai.gpu.clockMem"), value: Fmt.frequency(mhz: g.memoryClockMHz))
                        MetricRow(title: L10n.t("ai.gpu.state"), value: g.pState.map { "\($0) · " + L10n.t(gpuStateKey($0)) } ?? Fmt.dash)
                    }
                }
                if let v = store.snapshot?.processVRAMMiB { MetricRow(title: L10n.t("ai.gpu.byModel"), value: Fmt.bytes(UInt64(v * 1_048_576))) }
                Text(L10n.t("ai.gpu.vramNote")).font(.caption).foregroundColor(p.textSecondary)
            } else {
                Text(verbatim: store.snapshot?.gpuProblem ?? L10n.t("ai.noData")).font(.callout).foregroundColor(p.textSecondary)
            }
        }
    }

    private func gpuStateKey(_ s: String) -> String {
        guard s.hasPrefix("P"), let n = Int(s.dropFirst()) else { return "ai.gpu.pstate.unknown" }
        return n <= 2 ? "ai.gpu.pstate.busy" : (n <= 8 ? "ai.gpu.pstate.idle" : "ai.gpu.pstate.low")
    }
}

struct CPUDetails: View {
    @ObservedObject var store: AIStore
    let palette: Palette

    var body: some View {
        let p = palette
        let s = store.snapshot
        VStack(alignment: .leading, spacing: 8) {
            Text("CPU").font(.headline)
            if let info = store.cpuInfo { Text(verbatim: info.model).font(.callout.weight(.medium)); MetricRow(title: L10n.t("ai.cpu.cores"), value: L10n.t("ai.cpu.coresValue", info.physicalCores, info.logical)) }
            MetricRow(title: L10n.t("ai.cpu.total"), value: s?.cpuTotal.map { Fmt.percent($0) } ?? Fmt.dash)
            MetricRow(title: L10n.t("ai.cpu.freq"), value: s?.cpuFrequencyMHz.map { Fmt.frequency(mhz: $0) } ?? Fmt.dash)
            if let l = s?.loadAverage { MetricRow(title: L10n.t("ai.cpu.load"), value: String(format: "%.2f · %.2f · %.2f", l.0, l.1, l.2)) }
            if let cores = s?.cpuPerCore, !cores.isEmpty {
                Text(L10n.t("ai.cpu.perCore")).font(.caption).foregroundColor(p.textSecondary).padding(.top, 4)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 8)], spacing: 6) {
                    ForEach(Array(cores.enumerated()), id: \.offset) { i, v in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack { Text(verbatim: "#\(i)").font(.caption2).foregroundColor(p.textSecondary); Spacer(); Text(verbatim: Fmt.percent(v)).font(.caption2.monospacedDigit()) }
                            UsageBar(fraction: v / 100, color: p.level(v)).frame(height: 5)
                        }
                    }
                }
            }
        }
    }
}

struct RAMDetails: View {
    @ObservedObject var store: AIStore
    let palette: Palette

    var body: some View {
        let p = palette
        VStack(alignment: .leading, spacing: 8) {
            Text("RAM").font(.headline)
            if let m = store.snapshot?.memory {
                MetricRow(title: L10n.t("ai.ram.total"), value: Fmt.bytes(m.total))
                MetricRow(title: L10n.t("ai.ram.used"), value: "\(Fmt.bytes(m.used)) · \(Fmt.percent(m.usedPercent))")
                UsageBar(fraction: m.usedPercent / 100, color: p.level(m.usedPercent))
                MetricRow(title: L10n.t("ai.ram.available"), value: Fmt.bytes(m.available))
                MetricRow(title: L10n.t("ai.ram.free"), value: Fmt.bytes(m.free))
                MetricRow(title: L10n.t("ai.ram.cache"), value: Fmt.bytes(m.cached + m.buffers))
                MetricRow(title: "SWAP", value: m.swapTotal == 0 ? L10n.t("ai.ram.noSwap") : "\(Fmt.bytes(m.swapUsed)) / \(Fmt.bytes(m.swapTotal))")
                if let r = store.snapshot?.process?.rssBytes { MetricRow(title: L10n.t("ai.ram.model"), value: Fmt.bytes(r)) }
                Text(L10n.t("ai.ram.note")).font(.caption).foregroundColor(p.textSecondary)
            } else { Text(L10n.t("ai.noData")).foregroundColor(p.textSecondary) }
        }
    }
}

// MARK: - Вкладка «Мониторинг»

struct AIMonitorTab: View {
    @ObservedObject var store: AIStore
    @EnvironmentObject private var themes: ThemeStore
    @State private var minutes = 15

    private var p: Palette { themes.palette }
    private var points: [AIHistoryPoint] {
        let from = Date().addingTimeInterval(-Double(minutes) * 60)
        let list = store.history.filter { $0.date >= from }
        // Не больше ~300 точек на график: старые усредняются прореживанием.
        let step = max(1, list.count / 300)
        return step == 1 ? list : list.enumerated().filter { $0.offset % step == 0 }.map(\.element)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L10n.t("ai.monitor.history")).font(.headline)
                Picker("", selection: $minutes) {
                    Text(L10n.t("ai.period.5")).tag(5); Text(L10n.t("ai.period.15")).tag(15); Text(L10n.t("ai.period.60")).tag(60)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 260)
                Spacer()
                Text(L10n.t("ai.monitor.hint")).font(.caption).foregroundColor(p.textSecondary)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 380), spacing: 12, alignment: .top)], spacing: 12) {
                AIChart(title: L10n.t("ai.chart.cpu"), color: p.chart[0], values: points.map { ($0.date, $0.cpu) }, palette: p)
                AIChart(title: L10n.t("ai.chart.gpu"), color: p.chart[1], values: points.map { ($0.date, $0.gpu) }, palette: p)
                AIChart(title: L10n.t("ai.chart.ram"), color: p.chart[2], values: points.map { ($0.date, $0.ramPercent) }, palette: p)
                AIChart(title: L10n.t("ai.chart.vram"), color: p.chart[3], values: points.map { ($0.date, $0.vramPercent) }, palette: p)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 12, alignment: .top)], spacing: 12) {
                CardView { GPUDetails(store: store, palette: p).frame(maxWidth: .infinity, alignment: .leading) }
                CardView { CPUDetails(store: store, palette: p).frame(maxWidth: .infinity, alignment: .leading) }
                CardView { RAMDetails(store: store, palette: p).frame(maxWidth: .infinity, alignment: .leading) }
            }
            Text(L10n.t("ai.monitor.history.note")).font(.caption).foregroundColor(p.textSecondary)
        }
    }
}

struct AIChart: View {
    let title: String
    let color: Color
    let values: [(Date, Double?)]
    let palette: Palette

    var body: some View {
        let data = values.compactMap { d, v in v.map { (d, $0) } }
        CardView {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(title).font(.callout.weight(.semibold))
                    Spacer()
                    if let last = data.last { Text(verbatim: Fmt.percent(last.1)).font(.callout.monospacedDigit()).foregroundColor(color) }
                }
                if data.count < 2 {
                    Text(L10n.t("ai.chart.collecting")).font(.caption).foregroundColor(palette.textSecondary).frame(maxWidth: .infinity, minHeight: 110)
                } else {
                    Chart {
                        ForEach(Array(data.enumerated()), id: \.offset) { _, d in
                            LineMark(x: .value("t", d.0), y: .value("v", d.1)).foregroundStyle(color).interpolationMethod(.monotone)
                            AreaMark(x: .value("t", d.0), y: .value("v", d.1)).foregroundStyle(color.opacity(0.12)).interpolationMethod(.monotone)
                        }
                    }
                    .chartYScale(domain: 0...100)
                    .chartYAxis { AxisMarks(position: .leading, values: [0, 50, 100]) { v in
                        AxisGridLine().foregroundStyle(palette.border.opacity(0.5))
                        AxisValueLabel { if let d = v.as(Double.self) { Text(verbatim: "\(Int(d))%").font(.system(size: 9)).foregroundColor(palette.textSecondary) } }
                    } }
                    .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                        AxisValueLabel(format: .dateTime.hour().minute().second(), centered: false).foregroundStyle(palette.textSecondary)
                    } }
                    .environment(\.locale, Locale(identifier: "ru_RU"))
                    .frame(height: 120)
                }
            }
        }
    }
}
