import SwiftUI
import Charts

// MARK: - Процессы ИИ

struct AIProcessesTab: View {
    @ObservedObject var store: AIStore
    @ObservedObject var connection: ServerConnection
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var terminal: TerminalWorkspace
    @EnvironmentObject private var app: AppState
    @State private var selected: Int?

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L10n.t("ai.procs.title")).font(.headline)
                Spacer()
                Button { Task { await store.loadProcesses() } } label: { Label(L10n.t("ai.refresh"), systemImage: "arrow.clockwise") }.disabled(store.heavyBusy != nil)
            }
            Text(L10n.t("ai.procs.hint")).font(.caption).foregroundColor(p.textSecondary)
            CardView {
                if store.processes.isEmpty {
                    UnavailableView(message: L10n.t("ai.procs.empty"))
                } else {
                    VStack(spacing: 0) {
                        headerRow
                        Divider()
                        ForEach(store.processes) { row in
                            Button { selected = row.pid; Task { await store.loadThreads(pid: row.pid) } } label: { line(row) }.buttonStyle(.clickingPlain).textSelection(.disabled)
                                .background(selected == row.pid ? p.accent.opacity(0.15) : Color.clear)
                            Divider().opacity(0.4)
                        }
                    }
                }
            }
            if let pid = selected, let row = store.processes.first(where: { $0.pid == pid }) { detail(row) }
        }
        .task { if store.processes.isEmpty { await store.loadProcesses() } }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            ForEach(cols, id: \.0) { c in Text(c.0).font(.caption.weight(.semibold)).foregroundColor(p.textSecondary).frame(width: c.1, alignment: c.2) }
            Text(L10n.t("ai.procs.command")).font(.caption.weight(.semibold)).foregroundColor(p.textSecondary).frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 5)
    }

    private var cols: [(String, CGFloat, Alignment)] {
        [(L10n.t("ai.procs.name"), 120, .leading), ("PID", 60, .trailing), ("CPU", 60, .trailing), ("RAM", 80, .trailing), ("GPU", 80, .trailing), (L10n.t("ai.procs.uptime"), 90, .trailing)]
    }

    private func line(_ r: AIParser.AIProcessRow) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: r.name).frame(width: 120, alignment: .leading).lineLimit(1)
            Text(verbatim: String(r.pid)).frame(width: 60, alignment: .trailing)
            Text(verbatim: Fmt.percent(r.cpu)).frame(width: 60, alignment: .trailing)
            Text(verbatim: Fmt.bytes(r.rssBytes)).frame(width: 80, alignment: .trailing)
            Text(verbatim: r.vramMiB.map { Fmt.bytes(UInt64($0 * 1_048_576)) } ?? Fmt.dash).frame(width: 80, alignment: .trailing)
            Text(verbatim: r.uptimeSeconds.map { Fmt.duration(Double($0)) } ?? Fmt.dash).frame(width: 90, alignment: .trailing)
            Text(verbatim: r.command).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading).foregroundColor(p.textSecondary)
        }
        .font(.callout.monospacedDigit()).padding(.vertical, 4).contentShape(Rectangle())
    }

    private func detail(_ r: AIParser.AIProcessRow) -> some View {
        CardView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(verbatim: "\(r.name) · PID \(r.pid)").font(.headline)
                    Spacer()
                    Button {
                        _ = terminal.openTab(server: connection.id, title: "top -H \(r.pid)", command: "top -H -p \(r.pid)")
                        app.selectedSection = .terminal
                    } label: { Label(L10n.t("ai.procs.topTerminal"), systemImage: "terminal") }
                }
                MetricRow(title: L10n.t("ai.procs.user"), value: r.user)
                MetricRow(title: "PPID", value: String(r.ppid))
                MetricRow(title: L10n.t("ai.procs.threads"), value: r.threads.map(String.init) ?? Fmt.dash)
                Text(verbatim: r.command).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8).background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
                Text(L10n.t("ai.threads.title")).font(.callout.weight(.semibold))
                if store.threads.isEmpty {
                    UnavailableView(message: L10n.t("ai.threads.empty"))
                } else {
                    ForEach(store.threads.prefix(40)) { t in
                        HStack(spacing: 8) {
                            Text(verbatim: String(t.tid)).frame(width: 70, alignment: .trailing)
                            Text(verbatim: t.name).frame(width: 140, alignment: .leading).lineLimit(1)
                            Text(verbatim: String(t.state)).frame(width: 20)
                            UsageBar(fraction: min(t.cpu, 100) / 100, color: p.level(t.cpu))
                            Text(verbatim: Fmt.percent(t.cpu)).frame(width: 60, alignment: .trailing)
                        }.font(.caption.monospacedDigit())
                    }
                }
            }
        }
    }
}

// MARK: - API и тест

struct AIAPITab: View {
    @ObservedObject var store: AIStore
    @EnvironmentObject private var themes: ThemeStore
    @State private var presetIndex = 0
    @State private var prompt = AIAPITab.presets[0].1
    @State private var maxTokens = 128

    static let presets: [(String, String)] = [
        ("ai.preset.hello", "Say hello in one short sentence."),
        ("ai.preset.math", "What is 17 * 23? Answer with just the number."),
        ("ai.preset.list", "List five uses of a local language model, one per line."),
        ("ai.preset.code", "Write a Python function that checks whether a string is a palindrome.")
    ]

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            healthCard
            testCard
        }
    }

    private var healthCard: some View {
        CardView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L10n.t("ai.api.title")).font(.headline)
                    Spacer()
                    Button { Task { await store.checkAPI() } } label: { Label(L10n.t("ai.api.check"), systemImage: "stethoscope") }.disabled(store.heavyBusy != nil)
                }
                Text(verbatim: store.profile.baseURL + "/v1").font(.system(size: 12, design: .monospaced)).foregroundColor(p.textSecondary).textSelection(.enabled)
                if let h = store.health {
                    row("/health", code: h.healthCode, seconds: h.healthSeconds, extra: h.healthBody)
                    row("/v1/models", code: h.modelsCode, seconds: h.modelsSeconds, extra: h.models.joined(separator: ", "))
                    if let e = h.error { Label(e, systemImage: "exclamationmark.triangle").font(.callout).foregroundColor(p.error) }
                } else {
                    UnavailableView(message: L10n.t("ai.api.notChecked"))
                }
                Text(L10n.t("ai.api.keyNote")).font(.caption).foregroundColor(p.textSecondary)
            }
        }
    }

    private func row(_ name: String, code: Int, seconds: Double, extra: String) -> some View {
        let ok = (200..<300).contains(code)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.octagon.fill").foregroundColor(ok ? p.success : p.error)
            Text(verbatim: name).font(.callout.weight(.medium)).frame(width: 110, alignment: .leading)
            Text(verbatim: code == 0 ? L10n.t("ai.api.noAnswer") : "HTTP \(code)").font(.callout.monospacedDigit())
            Text(verbatim: seconds > 0 ? "\(Fmt.decimal(seconds * 1000, decimals: 0)) мс" : "").font(.callout).foregroundColor(p.textSecondary)
            Text(verbatim: extra).font(.caption).foregroundColor(p.textSecondary).lineLimit(2).textSelection(.enabled)
        }
    }

    private var testCard: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.t("ai.test.title")).font(.headline)
                HStack {
                    Picker(L10n.t("ai.test.preset"), selection: $presetIndex) {
                        ForEach(Array(Self.presets.enumerated()), id: \.offset) { i, pr in Text(L10n.t(pr.0)).tag(i) }
                    }.frame(width: 320)
                    .onChange(of: presetIndex) { prompt = Self.presets[$0].1 }
                    Stepper(L10n.t("ai.test.maxTokens", maxTokens), value: $maxTokens, in: 16...4096, step: 16)
                }
                TextEditor(text: $prompt).font(.system(size: 12, design: .monospaced)).frame(height: 80)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(p.border))
                HStack {
                    Button { Task { await store.runGenerationTest(prompt: prompt, maxTokens: maxTokens) } } label: { Label(L10n.t("ai.test.run"), systemImage: "play.fill") }
                        .buttonStyle(.clickingProminent)
                        .disabled(store.heavyBusy != nil || store.benchRunning || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.state != .running)
                    if store.state != .running { Text(L10n.t("ai.test.needRunning")).font(.caption).foregroundColor(p.textSecondary) }
                }
                if let r = store.testResult { resultView(r) }
            }
        }
    }

    private func resultView(_ r: AITestResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Label(r.ok ? L10n.t("ai.test.success") : L10n.t("ai.test.failed"), systemImage: r.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .foregroundColor(r.ok ? p.success : p.error).font(.callout.weight(.semibold))
            if let e = r.error { Text(verbatim: e).font(.callout).foregroundColor(p.error).textSelection(.enabled) }
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 4) {
                GridRow { m(L10n.t("ai.test.time"), Fmt.decimal(r.totalSeconds) + " с"); m("HTTP", r.httpCode == 0 ? Fmt.dash : String(r.httpCode)) }
                GridRow { m(L10n.t("ai.test.tokensIn"), r.promptTokens.map(String.init) ?? Fmt.dash); m(L10n.t("ai.test.tokensOut"), r.completionTokens.map(String.init) ?? Fmt.dash) }
                GridRow { m(L10n.t("ai.test.speedGen"), r.generationPerSecond.map { Fmt.decimal($0, decimals: 1) + " ток/с" } ?? Fmt.dash)
                    m(L10n.t("ai.test.finish"), r.finishReason ?? Fmt.dash) }
            }
            if !r.content.isEmpty {
                Text(L10n.t("ai.test.answer")).font(.caption).foregroundColor(p.textSecondary)
                Text(verbatim: r.content).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8).background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
            }
            if !r.reasoning.isEmpty {
                DisclosureGroup(L10n.t("ai.test.reasoning")) {
                    Text(verbatim: r.reasoning).font(.caption).foregroundColor(p.textSecondary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func m(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(.caption).foregroundColor(p.textSecondary)
            Text(verbatim: v).font(.callout.monospacedDigit())
        }
    }
}

// MARK: - Производительность

struct AIBenchTab: View {
    @ObservedObject var store: AIStore
    @EnvironmentObject private var themes: ThemeStore
    @State private var promptTokens = 512
    @State private var genTokens = 128
    @State private var note = ""
    @State private var sweepFlag = "-t"
    @State private var sweepValues = "4, 6, 8"
    @State private var confirmSweep = false
    @State private var selection = Set<UUID>()

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            runCard
            sweepCard
            resultsCard
        }
        .confirmationDialog(L10n.t("ai.bench.sweep.confirmTitle"), isPresented: $confirmSweep, titleVisibility: .visible) {
            Button(L10n.t("ai.bench.sweep.confirm"), role: .destructive) {
                let vals = parsedValues
                Task { await store.runSweep(flag: sweepFlag, values: vals, promptTokens: promptTokens, generateTokens: genTokens) }
            }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        } message: { Text(L10n.t("ai.bench.sweep.confirmMessage", parsedValues.count, sweepFlag)) }
    }

    private var parsedValues: [String] {
        sweepValues.split(whereSeparator: { ", ;\n".contains($0) }).map { String($0) }.filter { !$0.isEmpty }.prefix(8).map { $0 }
    }

    private var runCard: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.t("ai.bench.title")).font(.headline)
                Text(L10n.t("ai.bench.hint")).font(.caption).foregroundColor(p.textSecondary)
                HStack(spacing: 16) {
                    Stepper(L10n.t("ai.bench.promptTokens", promptTokens), value: $promptTokens, in: 64...8192, step: 64)
                    Stepper(L10n.t("ai.bench.genTokens", genTokens), value: $genTokens, in: 16...2048, step: 16)
                }
                HStack {
                    TextField(L10n.t("ai.bench.note"), text: $note).textFieldStyle(.roundedBorder).frame(maxWidth: 320)
                    Button { Task { _ = await store.runBenchmark(promptTokens: promptTokens, generateTokens: genTokens, note: note); note = "" } } label: { Label(L10n.t("ai.bench.run"), systemImage: "speedometer") }
                        .buttonStyle(.clickingProminent).disabled(store.isBusy || store.heavyBusy != nil || store.state != .running)
                    if store.benchRunning { Button(L10n.t("ai.bench.cancel")) { store.cancelBenchmark() } }
                }
                if store.state != .running { Text(L10n.t("ai.bench.needRunning")).font(.caption).foregroundColor(p.textSecondary) }
            }
        }
    }

    private var sweepCard: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.t("ai.bench.sweep.title")).font(.headline)
                Text(L10n.t("ai.bench.sweep.hint")).font(.caption).foregroundColor(p.textSecondary)
                HStack {
                    Picker(L10n.t("ai.bench.sweep.flag"), selection: $sweepFlag) { ForEach(AIModelProfile.benchmarkFlags, id: \.self) { Text(verbatim: $0).tag($0) } }.frame(width: 190)
                    TextField(L10n.t("ai.bench.sweep.values"), text: $sweepValues).textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                    Button { confirmSweep = true } label: { Label(L10n.t("ai.bench.sweep.run"), systemImage: "arrow.triangle.2.circlepath") }
                        .disabled(store.isBusy || store.heavyBusy != nil || parsedValues.isEmpty || !(store.state == .running || store.state == .stopped))
                }
                Text(L10n.t("ai.bench.sweep.current", store.profile.benchmarkParameters[sweepFlag] ?? Fmt.dash)).font(.caption).foregroundColor(p.textSecondary)
            }
        }
    }

    private var resultsCard: some View {
        CardView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L10n.t("ai.bench.results")).font(.headline)
                    Spacer()
                    Button(role: .destructive) { store.deleteBenchmarks(selection); selection = [] } label: { Label(L10n.t("ai.bench.delete"), systemImage: "trash") }
                        .disabled(selection.isEmpty)
                }
                if store.benchmarks.isEmpty {
                    UnavailableView(message: L10n.t("ai.bench.empty"))
                } else {
                    chart
                    let best = store.benchmarks.compactMap(\.generationPerSecond).max()
                    ForEach(store.benchmarks) { b in
                        benchRow(b, best: best)
                        Divider().opacity(0.4)
                    }
                    Text(L10n.t("ai.bench.compareNote")).font(.caption).foregroundColor(p.textSecondary)
                }
            }
        }
    }

    private var chart: some View {
        let list = Array(store.benchmarks.filter { $0.ok && $0.generationPerSecond != nil }.prefix(10).reversed())
        return Group {
            if list.count >= 2 {
                Chart {
                    ForEach(Array(list.enumerated()), id: \.offset) { i, b in
                        BarMark(x: .value("n", "#\(i + 1)"), y: .value("ток/с", b.generationPerSecond ?? 0)).foregroundStyle(p.chart[1])
                    }
                }
                .chartYAxisLabel(L10n.t("ai.bench.chartY"))
                .frame(height: 120)
            }
        }
    }

    private func benchRow(_ b: AIBenchmarkResult, best: Double?) -> some View {
        let sel = selection.contains(b.id)
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Button { if sel { selection.remove(b.id) } else { selection.insert(b.id) } } label: { Image(systemName: sel ? "checkmark.square.fill" : "square") }.buttonStyle(.clickingPlain).textSelection(.disabled)
                Text(verbatim: Fmt.dateTime(b.date)).font(.callout.weight(.medium))
                if !b.note.isEmpty { Text(verbatim: b.note).font(.caption).foregroundColor(p.textSecondary) }
                Spacer()
                if !b.ok { Text(L10n.t("ai.test.failed")).font(.caption).foregroundColor(p.error) }
            }
            Text(verbatim: AIModelProfile.benchmarkFlags.compactMap { f in b.parameters[f].map { "\(f) \($0)" } }.joined(separator: "  ")).font(.system(size: 11, design: .monospaced)).foregroundColor(p.textSecondary)
            if let e = b.error { Text(verbatim: e).font(.caption).foregroundColor(p.error) }
            if b.ok {
                HStack(spacing: 14) {
                    stat(L10n.t("ai.bench.promptSpeed"), b.promptPerSecond.map { Fmt.decimal($0, decimals: 1) })
                    stat(L10n.t("ai.bench.genSpeed"), b.generationPerSecond.map { Fmt.decimal($0, decimals: 1) }, delta: delta(b, best))
                    stat(L10n.t("ai.bench.tokens"), "\(b.promptTokens.map(String.init) ?? "—") / \(b.generatedTokens.map(String.init) ?? "—")")
                    stat(L10n.t("ai.bench.time"), b.totalSeconds.map { Fmt.decimal($0, decimals: 1) + " с" })
                    stat("VRAM", b.peakVRAMMiB.map { Fmt.bytes(UInt64($0 * 1_048_576)) })
                    stat("RAM", b.peakRAMBytes.map { Fmt.bytes($0) })
                    stat(L10n.t("ai.bench.temp"), b.maxGPUTemperature.map { Fmt.temperature($0) })
                }
            }
        }
    }

    private func delta(_ b: AIBenchmarkResult, _ best: Double?) -> String? {
        guard let v = b.generationPerSecond, let best, v < best, let d = AIBenchmark.percentDifference(v, best) else { return nil }
        return String(format: "%.0f%%", d)
    }

    private func stat(_ k: String, _ v: String?, delta: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(.caption2).foregroundColor(p.textSecondary)
            HStack(spacing: 3) {
                Text(verbatim: v ?? Fmt.dash).font(.callout.monospacedDigit())
                if let delta { Text(verbatim: delta).font(.caption2).foregroundColor(p.warning) }
            }
        }
    }
}

// MARK: - Диагностика и каталог команд

struct AIDiagnosticsTab: View {
    @ObservedObject var store: AIStore
    @ObservedObject var connection: ServerConnection
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var terminal: TerminalWorkspace
    @EnvironmentObject private var app: AppState
    @State private var expanded: String?

    private var p: Palette { themes.palette }
    private var commands: [AICatalogCommand] { AICatalog.commands(for: store.profile) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            devicesCard
            ForEach(AICatalogCommand.Group.allCases, id: \.self) { g in
                let list = commands.filter { $0.group == g }
                if !list.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.t("ai.catalog.group.\(g.rawValue)")).font(.headline)
                        ForEach(list) { c in commandCard(c) }
                    }
                }
            }
        }
        .task { if store.devices == nil { await store.loadDevices() } }
    }

    private var devicesCard: some View {
        CardView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L10n.t("ai.devices.title")).font(.headline)
                    Spacer()
                    Button { Task { await store.loadDevices() } } label: { Label(L10n.t("ai.refresh"), systemImage: "arrow.clockwise") }.disabled(store.heavyBusy != nil)
                }
                if let d = store.devices {
                    section(L10n.t("ai.devices.pci"), d.pci)
                    section(L10n.t("ai.devices.nvidia"), d.nvidia)
                    section(L10n.t("ai.devices.llama"), d.llamaDevices)
                    if !d.vulkan.isEmpty { section("Vulkan", d.vulkan) }
                    if !d.backends.isEmpty { section(L10n.t("ai.devices.backends"), d.backends) }
                    if !d.versionLine.isEmpty { MetricRow(title: L10n.t("ai.devices.version"), value: d.versionLine) }
                    ForEach(d.notes, id: \.self) { Label($0, systemImage: "info.circle").font(.caption).foregroundColor(p.textSecondary) }
                } else {
                    UnavailableView(message: L10n.t("ai.devices.empty"))
                }
                Text(L10n.t("ai.devices.mixNote")).font(.caption).foregroundColor(p.textSecondary)
            }
        }
    }

    private func section(_ title: String, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.weight(.semibold)).foregroundColor(p.textSecondary)
            if lines.isEmpty { Text(Fmt.dash).font(.callout).foregroundColor(p.textSecondary) }
            ForEach(lines, id: \.self) { Text(verbatim: $0).font(.system(size: 12, design: .monospaced)).textSelection(.enabled) }
        }
    }

    private func commandCard(_ c: AICatalogCommand) -> some View {
        let res = store.catalogResults[c.id]
        return CardView {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: c.title).font(.callout.weight(.semibold))
                    if c.interactive { Text(L10n.t("ai.catalog.interactive")).font(.caption2).padding(.horizontal, 5).background(p.accent.opacity(0.2)).clipShape(Capsule()) }
                    if c.sudo { Text("sudo").font(.caption2).padding(.horizontal, 5).background(p.warning.opacity(0.25)).clipShape(Capsule()) }
                    Spacer()
                    CopyButton(text: c.command)
                    Button { run(c) } label: { Label(c.interactive ? L10n.t("ai.catalog.openTerminal") : L10n.t("ai.catalog.run"), systemImage: c.interactive ? "terminal" : "play.fill") }
                        .disabled(res?.running == true)
                }
                Text(verbatim: c.description).font(.caption).foregroundColor(p.textSecondary)
                Text(verbatim: c.command).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).foregroundColor(p.textSecondary)
                if let res {
                    if res.running { ProgressView().controlSize(.small) }
                    if let e = res.error { Text(verbatim: e).font(.caption).foregroundColor(p.error) }
                    if let h = res.hint { Text(verbatim: h).font(.caption).foregroundColor(p.warning) }
                    if !res.running && res.error == nil {
                        HStack {
                            Text(L10n.t("ai.catalog.exit", res.exitCode.map(String.init) ?? Fmt.dash)).font(.caption)
                                .foregroundColor(res.exitCode == 0 ? p.success : p.warning)
                            Text(verbatim: Fmt.time(res.date)).font(.caption).foregroundColor(p.textSecondary)
                            Spacer()
                            CopyButton(text: res.output)
                        }
                        ScrollView {
                            Text(verbatim: res.output.isEmpty ? L10n.t("ai.catalog.noOutput") : res.output).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 220).padding(8).background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
    }

    private func run(_ c: AICatalogCommand) {
        if c.interactive {
            _ = terminal.openTab(server: connection.id, title: c.title, command: c.command)
            app.selectedSection = .terminal
        } else {
            Task { await store.runCatalog(c) }
        }
    }
}

// MARK: - Журнал

struct AILogsTab: View {
    @ObservedObject var store: AIStore
    @EnvironmentObject private var themes: ThemeStore
    @State private var lines = 300
    @State private var follow = true
    @State private var previous = false
    @State private var filter = ""
    @State private var errorsOnly = false

    private var p: Palette { themes.palette }

    private var shown: [AIParser.LogLine] {
        store.logLines.filter { l in
            (!errorsOnly || l.level != .info) && (filter.isEmpty || l.text.localizedCaseInsensitiveContains(filter))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(L10n.t("ai.logs.title")).font(.headline)
                Picker("", selection: $lines) { Text("100").tag(100); Text("300").tag(300); Text("1000").tag(1000); Text("3000").tag(3000) }.labelsHidden().frame(width: 80)
                Toggle(L10n.t("ai.logs.previous"), isOn: $previous).toggleStyle(.checkbox)
                Toggle(L10n.t("ai.logs.errors"), isOn: $errorsOnly).toggleStyle(.checkbox)
                Toggle(L10n.t("ai.logs.follow"), isOn: $follow).toggleStyle(.checkbox)
                TextField(L10n.t("ai.logs.filter"), text: $filter).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
                Spacer()
                CopyButton(text: shown.map(\.text).joined(separator: "\n"))
                Button { Task { await store.loadLogs(lines: lines, previous: previous) } } label: { Image(systemName: "arrow.clockwise") }.disabled(store.logLoading)
            }
            Text(L10n.t("ai.logs.hint")).font(.caption).foregroundColor(p.textSecondary)
            CardView {
                if shown.isEmpty {
                    UnavailableView(message: store.logLoading ? L10n.t("ai.logs.loading") : L10n.t("ai.logs.empty"))
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 1) {
                                ForEach(shown) { l in
                                    Text(verbatim: l.text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                                        .foregroundColor(l.level == .error ? p.error : (l.level == .warning ? p.warning : p.text))
                                        .frame(maxWidth: .infinity, alignment: .leading).id(l.id)
                                }
                            }
                        }
                        .frame(height: 460)
                        .onChange(of: shown.last?.id) { id in if follow, let id { proxy.scrollTo(id, anchor: .bottom) } }
                        .onAppear { if let id = shown.last?.id { proxy.scrollTo(id, anchor: .bottom) } }
                    }
                }
            }
        }
        .task(id: "\(lines)-\(previous)") { await store.loadLogs(lines: lines, previous: previous) }
        .task(id: follow && !previous) {
            // «Следить»: журнал обновляется раз в 3 секунды, пока вкладка открыта и включён флажок.
            guard follow, !previous else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if Task.isCancelled { break }
                await store.loadLogs(lines: lines, previous: false)
            }
        }
    }
}
