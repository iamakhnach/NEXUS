import SwiftUI
import AppKit

/// Что показать на экране «Метрики»: подсказку, состояние подключения или сам экран.
struct MetricsRoute: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var manager: ConnectionManager

    var body: some View {
        if let id = app.selectedServerID, let conn = manager.connection(for: id),
           let agent = manager.agent(for: id), let service = manager.metrics(for: id) {
            Content(connection: conn, agent: agent, service: service)
        } else {
            EmptyStateView(systemImage: AppSection.metrics.systemImage,
                           title: L10n.t("placeholder.noServer"), message: L10n.t("placeholder.noServer.hint"))
        }
    }

    private struct Content: View {
        @ObservedObject var connection: ServerConnection
        let agent: AgentManager
        let service: MetricsService

        var body: some View {
            if connection.state == .connected {
                MetricsScreen(connection: connection, agent: agent, service: service)
            } else {
                DisconnectedStateView(connection: connection, section: .metrics)
            }
        }
    }
}

struct MetricsScreen: View {
    @ObservedObject var connection: ServerConnection
    @ObservedObject var agent: AgentManager
    @ObservedObject var service: MetricsService

    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var prefs: MetricsStore

    @State private var enabled: [String: Set<SeriesKey>] = [:]
    @State private var compareSelection: Set<SeriesKey> = []
    @State private var compareSeeded = false
    /// Не @StateObject: движение мыши не должно перерисовывать весь экран.
    @State private var hover = ChartHoverModel()
    @State private var showCustom = false
    @State private var showAgent = false
    @State private var tableChartID: String?
    @State private var customFrom = Date().addingTimeInterval(-3600)
    @State private var customTo = Date()
    @State private var banner: (text: String, error: Bool)?

    private var p: Palette { themes.palette }
    private var group: MetricGroup { prefs.settings.group }

    // MARK: Графики выбранной группы

    private var charts: [ChartSpec] {
        if group == .compare {
            let candidates = MetricsCatalog.compareCandidates(available: service.available)
            let chosen = candidates.filter { compareSelection.contains($0.key) }
            return [ChartSpec(id: "compare", titleKey: "metrics.chart.compare", unit: .percent, series: chosen.isEmpty ? [] : chosen)]
        }
        return MetricsCatalog.charts(for: group, available: service.available)
    }

    private func enabledKeys(_ c: ChartSpec) -> Set<SeriesKey> {
        if group == .compare { return Set(c.series.map(\.key)) }
        return enabled[c.id] ?? Set(c.series.filter(\.defaultOn).map(\.key))
    }

    private var requestedKeys: Set<SeriesKey> {
        charts.reduce(into: Set<SeriesKey>()) { $0.formUnion(enabledKeys($1)) }
    }

    private struct LoadID: Hashable {
        var group: MetricGroup
        var keys: Set<SeriesKey>
        var range: String
        var offset: Int
        var available: Int
        var agentRunning: Bool
    }

    private var loadID: LoadID {
        LoadID(group: group, keys: requestedKeys, range: "\(service.range)", offset: Int(service.offset),
               available: service.available.count, agentRunning: agent.state != .unknown)
    }

    // MARK: Содержимое

    var body: some View {
        VStack(spacing: 0) {
            if !agentUsable {
                agentRequired
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        controls
                        if group == .compare { compareSelector }
                        content
                    }
                    .padding(20)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let b = banner {
                Text(b.text).font(.callout).padding(.horizontal, 14).padding(.vertical, 8)
                    .background(b.error ? p.error : p.success).foregroundColor(p.background)
                    .clipShape(Capsule()).padding(.bottom, 16)
            }
        }
        .sheet(isPresented: $showAgent) {
            AgentPanelView(agent: agent, serverName: connection.profile.name).environmentObject(themes)
        }
        .task(id: connection.state == .connected) { await prepare() }
        .task(id: loadID) {
            guard agentUsable, !service.available.isEmpty else { return }
            service.load(requestedKeys, maxPoints: 600)
        }
        .onAppear { applyPrefs() }
        .onChange(of: prefs.settings.refreshSeconds) { service.setAutoRefresh(seconds: $0) }
        .onChange(of: service.available.count) { _ in seedCompare() }
        .onDisappear { service.stop() }
    }

    private var agentUsable: Bool {
        switch agent.state {
        case .running, .stopped: return true
        default: return false
        }
    }

    private func prepare() async {
        if agent.needsCheck { await agent.refresh() }
        await service.reloadCatalog()
        service.setAutoRefresh(seconds: prefs.settings.refreshSeconds)
        seedCompare()
    }

    private func applyPrefs() {
        if case .preset(let s) = service.range, s != prefs.settings.presetSeconds, service.offset == 0 {
            service.setPreset(prefs.settings.presetSeconds)
        } else if service.available.isEmpty { service.setPreset(prefs.settings.presetSeconds) }
    }

    private func seedCompare() {
        guard !compareSeeded, !service.available.isEmpty else { return }
        compareSeeded = true
        let have = Set(service.available.map { SeriesKey($0.name, $0.label) })
        compareSelection = Set([SeriesKey("cpu.usage"), SeriesKey("mem.usedPct"), SeriesKey("net.rx"), SeriesKey("disk.read")].filter { have.contains($0) })
    }

    // MARK: Нет агента

    private var agentRequired: some View {
        VStack(spacing: 14) {
            EmptyStateView(systemImage: "chart.xyaxis.line", title: L10n.t("metrics.needAgent.title"),
                           message: needAgentMessage, expand: false)
            if agent.state == .checking { ProgressView().controlSize(.small) }
            Button(L10n.t("metrics.needAgent.open")) { showAgent = true }.buttonStyle(.clickingProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var needAgentMessage: String {
        switch agent.state {
        case .notInstalled: return L10n.t("metrics.needAgent.notInstalled")
        case .unsupported(let os): return L10n.t("agent.error.unsupportedPlatform", os)
        case .incompatible(let d), .failed(let d): return d
        default: return L10n.t("metrics.needAgent.checking")
        }
    }

    // MARK: Панель управления

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(L10n.t("section.metrics")).font(.title2.weight(.bold))
                Text(connection.profile.name).foregroundColor(p.textSecondary)
                Spacer()
                if service.phase == .loading { ProgressView().controlSize(.small) }
                exportMenu
                Button { service.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .help(L10n.t("metrics.reload"))
                Button { showAgent = true } label: { Image(systemName: "antenna.radiowaves.left.and.right") }
                    .help(L10n.t("agent.open"))
            }
            Picker("", selection: Binding(get: { prefs.settings.group }, set: { prefs.settings.group = $0 })) {
                ForEach(MetricGroup.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()

            HStack(spacing: 10) {
                Picker(L10n.t("metrics.interval"), selection: Binding(
                    get: { if case .preset(let s) = service.range { return s } else { return -1 } },
                    set: { v in
                        if v == -1 { customFrom = service.window.from; customTo = service.window.to; showCustom = true }
                        else { service.setPreset(v); prefs.settings.presetSeconds = v }
                    })) {
                    ForEach(MetricsService.presets, id: \.self) { Text(presetTitle($0)).tag($0) }
                    Text(L10n.t("metrics.interval.custom")).tag(-1.0)
                }
                .frame(width: 210)
                .popover(isPresented: $showCustom) { customRange }

                Button { service.pan(fraction: -0.5) } label: { Image(systemName: "chevron.left") }
                    .help(L10n.t("metrics.pan.back"))
                Button { service.pan(fraction: 0.5) } label: { Image(systemName: "chevron.right") }
                    .disabled(service.isLive).help(L10n.t("metrics.pan.forward"))
                Button(L10n.t("metrics.live")) { service.goLive() }.disabled(service.isLive)
                    .help(L10n.t("metrics.live.help"))

                Text(verbatim: windowText).font(.callout.monospacedDigit()).foregroundColor(p.textSecondary).lineLimit(1)
                Spacer()
                Picker(L10n.t("metrics.refresh"), selection: Binding(
                    get: { prefs.settings.refreshSeconds }, set: { prefs.settings.refreshSeconds = $0 })) {
                    ForEach(MetricsService.refreshChoices, id: \.self) {
                        Text($0 == 0 ? L10n.t("metrics.refresh.off") : "\($0) \(L10n.t("unit.sec"))").tag($0)
                    }
                }
                .frame(width: 190)
            }
            Text(L10n.t("metrics.hint")).font(.caption).foregroundColor(p.textSecondary)
        }
    }

    private func presetTitle(_ s: TimeInterval) -> String {
        switch s {
        case 300: return L10n.t("metrics.preset.5m")
        case 900: return L10n.t("metrics.preset.15m")
        case 3600: return L10n.t("metrics.preset.1h")
        case 21600: return L10n.t("metrics.preset.6h")
        case 43200: return L10n.t("metrics.preset.12h")
        case 86400: return L10n.t("metrics.preset.24h")
        case 604800: return L10n.t("metrics.preset.7d")
        default: return L10n.t("metrics.preset.30d")
        }
    }

    private var windowText: String {
        "\(Fmt.dateTime(service.window.from)) — \(Fmt.dateTime(service.window.to))"
    }

    private var customRange: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("metrics.interval.custom")).font(.headline)
            DatePicker(L10n.t("metrics.custom.from"), selection: $customFrom, in: ...Date(), displayedComponents: [.date, .hourAndMinute])
            DatePicker(L10n.t("metrics.custom.to"), selection: $customTo, in: ...Date(), displayedComponents: [.date, .hourAndMinute])
            if customTo.timeIntervalSince(customFrom) < 10 {
                Text(L10n.t("metrics.custom.invalid")).font(.caption).foregroundColor(p.warning)
            }
            HStack {
                Spacer()
                Button(L10n.t("common.cancel")) { showCustom = false }
                Button(L10n.t("metrics.custom.apply")) {
                    service.setCustom(from: customFrom, to: customTo)
                    showCustom = false
                }
                .buttonStyle(.clickingProminent)
                .disabled(customTo.timeIntervalSince(customFrom) < 10)
            }
        }
        .padding(16).frame(width: 340).background(p.card).foregroundColor(p.text)
    }

    // MARK: Экспорт

    private var exportMenu: some View {
        Menu {
            Button(L10n.t("metrics.export.csv")) { export(json: false) }
            Button(L10n.t("metrics.export.json")) { export(json: true) }
        } label: { Label(L10n.t("metrics.export"), systemImage: "square.and.arrow.up") }
            .disabled(requestedKeys.isEmpty || service.data.isEmpty)
            .help(L10n.t("metrics.export.help"))
    }

    private func exportColumns() -> [MetricsExport.Column] {
        var cols: [MetricsExport.Column] = []
        for c in charts {
            for s in c.series where enabledKeys(c).contains(s.key) {
                if let r = service.data[s.key], !r.points.isEmpty {
                    cols.append(.init(title: s.title, key: s.key, unit: s.unit, points: r.points))
                }
            }
        }
        return cols
    }

    private func export(json: Bool) {
        let cols = exportColumns()
        guard !cols.isEmpty else { toast(L10n.t("metrics.export.empty"), error: true); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [json ? .json : .commaSeparatedText]
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "nexus-\(connection.profile.name)-\(group.rawValue)-\(stamp).\(json ? "json" : "csv")"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = json
                ? try MetricsExport.json(cols, from: service.window.from, to: service.window.to, server: connection.profile.name)
                : Data(MetricsExport.csv(cols).utf8)
            try data.write(to: url, options: .atomic)
            toast(L10n.t("metrics.export.done"), error: false)
        } catch {
            toast(error.localizedDescription, error: true)
        }
    }

    private func toast(_ text: String, error: Bool) {
        withAnimation { banner = (text, error) }
        Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            withAnimation { if banner?.text == text { banner = nil } }
        }
    }

    // MARK: Графики, события, таблица

    @ViewBuilder private var content: some View {
        if case .failed(let m) = service.phase {
            Label(m, systemImage: "exclamationmark.triangle.fill").foregroundColor(p.error)
        }
        if charts.isEmpty || (group != .compare && charts.allSatisfy { $0.series.isEmpty }) {
            EmptyStateView(systemImage: "chart.xyaxis.line", title: L10n.t("metrics.empty.title"),
                           message: L10n.t("metrics.empty.message"), expand: false)
        } else {
            ForEach(charts) { c in
                MetricsChartCard(
                    spec: c, enabled: enabledKeys(c), data: service.data, window: service.window,
                    normalized: group == .compare, rawRetentionHours: agent.status?.config.rawRetentionHours,
                    hover: hover,
                    toggle: { key in
                        guard group != .compare else { return }
                        var set = enabledKeys(c)
                        if set.contains(key) { set.remove(key) } else { set.insert(key) }
                        enabled[c.id] = set
                    },
                    onZoom: { service.zoom(to: $0) })
            }
            EventsCard(charts: charts, enabled: enabledKeys, data: service.data, window: service.window,
                       onZoom: { span in
                           let pad = max(span.duration * 0.5, 60)
                           service.zoom(to: TimeSpan(from: span.from.addingTimeInterval(-pad), to: min(span.to.addingTimeInterval(pad), Date())))
                       })
            ValuesTable(charts: charts, enabled: enabledKeys, data: service.data, selected: $tableChartID)
        }
    }

    // MARK: Сравнение

    private var compareSelector: some View {
        let candidates = MetricsCatalog.compareCandidates(available: service.available)
        return CardView {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("metrics.compare.title")).font(.headline)
                Text(L10n.t("metrics.compare.hint")).font(.caption).foregroundColor(p.textSecondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 8, alignment: .leading)], alignment: .leading, spacing: 4) {
                    ForEach(candidates) { s in
                        Toggle(isOn: Binding(
                            get: { compareSelection.contains(s.key) },
                            set: { on in if on { compareSelection.insert(s.key) } else { compareSelection.remove(s.key) } })) {
                            Text(verbatim: s.title).font(.callout).lineLimit(1)
                        }
                        .toggleStyle(.checkbox)
                    }
                }
            }
        }
    }
}

// MARK: - События и аномалии

private struct EventsCard: View {
    let charts: [ChartSpec]
    let enabled: (ChartSpec) -> Set<SeriesKey>
    let data: [SeriesKey: MetricsService.SeriesResult]
    let window: TimeSpan
    let onZoom: (TimeSpan) -> Void

    @EnvironmentObject private var themes: ThemeStore
    private var p: Palette { themes.palette }

    private var events: [Anomaly] {
        var out: [Anomaly] = []
        var gapSeen = false
        for c in charts {
            let list = c.series.filter { enabled(c).contains($0.key) }
            for (i, s) in list.enumerated() {
                guard let r = data[s.key], !r.points.isEmpty else { continue }
                var loadSpans: [TimeSpan] = []
                if let th = s.highThreshold {
                    loadSpans = MetricsAnalysis.highLoad(r.points, threshold: th, bucketMs: r.bucketMs)
                    for span in loadSpans {
                        let peak = r.points.filter { Int64(span.from.timeIntervalSince1970 * 1000)...Int64(span.to.timeIntervalSince1970 * 1000) ~= $0.t }.map(\.max).max()
                        out.append(Anomaly(kind: .highLoad, span: span, seriesTitle: s.title,
                                           detail: L10n.t("metrics.event.highLoad", s.unit.format(th), Fmt.duration(span.duration), peak.map { s.unit.format($0) } ?? Fmt.dash),
                                           peak: peak))
                    }
                }
                if i == 0, c.unit != .count {
                    // Всплеск внутри уже найденного периода высокой нагрузки отдельно не показываем.
                    for sp in MetricsAnalysis.spikes(r.points, bucketMs: r.bucketMs)
                    where !loadSpans.contains(where: { MetricsAnalysis.overlaps($0, sp.span) }) {
                        out.append(Anomaly(kind: .spike, span: sp.span, seriesTitle: s.title,
                                           detail: L10n.t("metrics.event.spike", s.unit.format(sp.peak)), peak: sp.peak))
                    }
                }
                if !gapSeen {
                    gapSeen = true
                    for g in MetricsAnalysis.gaps(r.points, bucketMs: r.bucketMs) {
                        out.append(Anomaly(kind: .gap, span: g, seriesTitle: s.title,
                                           detail: L10n.t("metrics.event.gap", Fmt.duration(g.duration)), peak: nil))
                    }
                }
            }
        }
        return out.sorted { $0.span.from > $1.span.from }
    }

    var body: some View {
        let list = events
        CardView {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("metrics.events.title")).font(.headline)
                if list.isEmpty {
                    Text(L10n.t("metrics.events.none")).font(.callout).foregroundColor(p.textSecondary)
                }
                ForEach(list.prefix(40)) { e in
                    Button { onZoom(e.span) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: icon(e.kind)).foregroundColor(color(e.kind)).frame(width: 18)
                            Text(verbatim: Fmt.dateTime(e.span.from)).font(.caption.monospacedDigit()).foregroundColor(p.textSecondary)
                            Text(verbatim: e.seriesTitle).font(.callout).lineLimit(1)
                            Text(verbatim: e.detail).font(.callout).foregroundColor(p.textSecondary).lineLimit(1)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.clickingPlain).textSelection(.disabled)
                    .help(L10n.t("metrics.events.zoomHint"))
                }
                if list.count > 40 {
                    Text(L10n.t("metrics.events.more", list.count - 40)).font(.caption).foregroundColor(p.textSecondary)
                }
            }
        }
    }

    private func icon(_ k: Anomaly.Kind) -> String {
        switch k { case .highLoad: return "flame"; case .spike: return "bolt"; case .gap: return "wifi.slash" }
    }
    private func color(_ k: Anomaly.Kind) -> Color {
        switch k { case .highLoad: return p.error; case .spike: return p.warning; case .gap: return p.textSecondary }
    }
}

// MARK: - Таблица значений

private struct ValuesTable: View {
    let charts: [ChartSpec]
    let enabled: (ChartSpec) -> Set<SeriesKey>
    let data: [SeriesKey: MetricsService.SeriesResult]
    @Binding var selected: String?

    @EnvironmentObject private var themes: ThemeStore
    private var p: Palette { themes.palette }
    static let maxRows = 400

    private var chart: ChartSpec? { charts.first { $0.id == selected } ?? charts.first }

    var body: some View {
        CardView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L10n.t("metrics.table.title")).font(.headline)
                    Spacer()
                    if charts.count > 1 {
                        Picker("", selection: Binding(get: { chart?.id ?? "" }, set: { selected = $0 })) {
                            ForEach(charts) { Text($0.title).tag($0.id) }
                        }
                        .labelsHidden().frame(width: 260)
                    }
                }
                if let chart { table(chart) }
            }
        }
    }

    @ViewBuilder private func table(_ c: ChartSpec) -> some View {
        let cols = c.series.filter { enabled(c).contains($0.key) && !(data[$0.key]?.points.isEmpty ?? true) }.prefix(6)
        var times = Set<Int64>()
        let lookups: [[Int64: AgentHistoryPoint]] = cols.map { s in
            var m: [Int64: AgentHistoryPoint] = [:]
            for pt in data[s.key]?.points ?? [] { m[pt.t] = pt; times.insert(pt.t) }
            return m
        }
        let all = times.sorted(by: >)
        let stride = max(1, all.count / Self.maxRows)
        let rows = all.enumerated().filter { $0.offset % stride == 0 }.map(\.element)
        if cols.isEmpty {
            Text(L10n.t("metrics.noDataRange")).font(.callout).foregroundColor(p.textSecondary)
        } else {
            ScrollView([.vertical]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text(L10n.t("metrics.table.time")).frame(width: 150, alignment: .leading)
                        ForEach(Array(cols.enumerated()), id: \.offset) { _, s in
                            Text(verbatim: s.title).frame(maxWidth: .infinity, alignment: .trailing).lineLimit(1)
                        }
                    }
                    .font(.caption.weight(.semibold)).foregroundColor(p.textSecondary).padding(.vertical, 4)
                    Divider().overlay(p.border)
                    ForEach(rows, id: \.self) { t in
                        HStack {
                            Text(verbatim: Fmt.dateTime(Date(timeIntervalSince1970: Double(t) / 1000)))
                                .frame(width: 150, alignment: .leading)
                            ForEach(Array(cols.enumerated()), id: \.offset) { i, s in
                                Text(verbatim: lookups[i][t].map { s.unit.format($0.v) } ?? Fmt.dash)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                            }
                        }
                        .font(.caption.monospacedDigit()).padding(.vertical, 2)
                    }
                }
            }
            .frame(height: 260)
            if stride > 1 {
                Text(L10n.t("metrics.table.sampled", rows.count, all.count)).font(.caption).foregroundColor(p.textSecondary)
            }
        }
    }
}
