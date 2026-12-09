import SwiftUI

/// Пометка достоверности показателя: подтверждено / приблизительно / недоступно, источник и время получения.
struct MetricBadge: View {
    let confidence: AIMetricConfidence
    let source: AIMetricSource?
    var updatedAt: Date?
    var note: String?
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        let color: Color = confidence == .confirmed ? p.success : (confidence == .approximate ? p.warning : p.textSecondary)
        let icon = confidence == .confirmed ? "checkmark.seal" : (confidence == .approximate ? "plusminus.circle" : "questionmark.circle")
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 9))
            Text(verbatim: confidence.title + (source.map { " · " + $0.title } ?? "")).font(.system(size: 9.5)).lineLimit(1)
        }
        .foregroundColor(color).padding(.horizontal, 6).padding(.vertical, 1.5).background(color.opacity(0.13)).clipShape(Capsule())
        .help([note, updatedAt.map { L10n.t("ai.metric.updated", Fmt.dateTime($0)) }].compactMap { $0 }.joined(separator: "\n"))
    }
}

/// Диагностика выбранного экземпляра: распределение слоёв и буферов, история запусков и (по мере реализации) память процесса, телеметрия runtime.
struct AIInstanceDiagView: View {
    @ObservedObject var studio: AIStudioStore
    @ObservedObject var controller: AIInstanceController
    @ObservedObject var launches: AILaunchStore
    @ObservedObject var telemetry: AIInstanceTelemetryStore
    @ObservedObject var monitor: AIServerMonitorStore
    @EnvironmentObject private var themes: ThemeStore
    @Binding var instanceID: String
    @State private var selectedLaunch: String?
    @State private var capturing = false
    @State private var showLines = false
    @State private var confirmMetrics = false
    @State private var metricsNote: String?

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Picker(L10n.t("ai.studio.diag.instance"), selection: $instanceID) { ForEach(studio.registry.instances) { Text(verbatim: $0.name).tag($0.id) } }.frame(width: 300).disabled(studio.registry.instances.isEmpty)
                let info = controller.status(instanceID)
                Text(info.status.title).font(.caption.weight(.semibold)).foregroundColor(info.status == .running ? p.success : p.textSecondary)
                Spacer()
                Button { Task { await capture() } } label: { Label(L10n.t("ai.studio.layers.reread"), systemImage: "arrow.clockwise") }.disabled(capturing || instanceID.isEmpty || controller.status(instanceID).pid == nil)
                    .help(L10n.t("ai.studio.layers.reread.help"))
            }
            if studio.registry.instances.isEmpty {
                Text(L10n.t("ai.studio.diag.emptyHint")).font(.callout).foregroundColor(p.textSecondary)
            } else {
                processCard
                layersCard
                memoryCard
                runtimeCard
                historyCard
            }
        }
        .task(id: "\(instanceID)-\(controller.status(instanceID).pid ?? 0)") {
            // Медленный уровень: журнал запуска читается один раз на запуск (по PID), а не на каждое обновление.
            guard !instanceID.isEmpty, let pid = controller.status(instanceID).pid else { return }
            if launches.records(instanceID: instanceID).first(where: { $0.pid == pid }) == nil { await capture() }
        }
    }

    private func capture() async { capturing = true; _ = await controller.captureLaunch(instanceID); capturing = false }

    private var current: AILaunchRecord? {
        if let s = selectedLaunch, let r = launches.records(instanceID: instanceID).first(where: { $0.id == s }) { return r }
        return launches.latest(instanceID: instanceID)
    }

    // MARK: Распределение слоёв

    private var layersCard: some View {
        let inst = studio.instance(instanceID)
        let art = inst.flatMap { studio.artifact($0.artifactID) }
        let spec = try? studio.launchSpec(for: instanceID)
        let rec = current
        let lay = rec?.layout
        return CardView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(L10n.t("ai.studio.layers.title")).font(.headline)
                    Spacer()
                    if let r = rec { Text(L10n.t("ai.studio.layers.launch", Fmt.dateTime(r.capturedAt), r.pid.map(String.init) ?? Fmt.dash)).font(.caption).foregroundColor(p.textSecondary) }
                }
                Text(L10n.t("ai.studio.layers.hint")).font(.caption).foregroundColor(p.textSecondary)
                // Заданное и подтверждённое — отдельно.
                HStack(alignment: .top, spacing: 24) {
                    fact(L10n.t("ai.studio.layers.requested"), spec.map { String($0.process.gpuLayers) }, badge: AnyView(MetricBadge(confidence: .confirmed, source: .config, updatedAt: nil, note: L10n.t("ai.studio.layers.requested.note"))))
                    fact(L10n.t("ai.studio.layers.gpu"), lay?.gpuLayers.map(String.init), badge: badge(lay?.gpuLayers != nil, rec?.capturedAt))
                    fact(L10n.t("ai.studio.layers.cpu"), lay?.cpuLayers.map(String.init), badge: badge(lay?.cpuLayers != nil, rec?.capturedAt))
                    fact(L10n.t("ai.studio.layers.total"), lay?.totalLayers.map(String.init), badge: badge(lay?.totalLayers != nil, rec?.capturedAt))
                }
                if lay?.totalLayers == nil, let b = art?.metadata?.blockCount {
                    HStack(spacing: 6) {
                        Text(L10n.t("ai.studio.layers.fromFile", b)).font(.caption).foregroundColor(p.textSecondary)
                        MetricBadge(confidence: .approximate, source: .fileMetadata, updatedAt: art?.modifiedAt, note: L10n.t("ai.studio.layers.fromFile.note"))
                    }
                }
                if let g = lay?.gpuLayers, let t = lay?.totalLayers, t > 0 { UsageBar(fraction: Double(g) / Double(t), color: p.accent) }
                if lay == nil || lay?.hasData == false {
                    Label(unavailableReason, systemImage: "questionmark.circle").font(.callout).foregroundColor(p.textSecondary)
                } else if let lay {
                    deviceTable(lay)
                    kvRow(lay)
                    HStack(spacing: 18) {
                        small(L10n.t("ai.studio.layers.ctx"), lay.contextSize.map(String.init))
                        small("batch", lay.batchSize.map(String.init)); small("ubatch", lay.ubatchSize.map(String.init))
                        small(L10n.t("ai.profile.threads"), lay.threads.map(String.init)); small("flash attention", lay.flashAttention)
                    }
                    if let spec, let r = rec, mismatch(spec.process, r).isEmpty == false {
                        ForEach(mismatch(spec.process, r), id: \.self) { Label($0, systemImage: "exclamationmark.triangle").font(.caption).foregroundColor(p.warning) }
                    }
                    if !lay.problems.isEmpty {
                        ForEach(lay.problems, id: \.self) { Label($0, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundColor(p.warning).textSelection(.enabled) }
                    }
                    DisclosureGroup(L10n.t("ai.studio.layers.sources"), isExpanded: $showLines) {
                        Text(verbatim: lay.sourceLines.joined(separator: "\n")).font(.system(size: 10.5, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8).background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
                    }.font(.caption)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var unavailableReason: String {
        let info = controller.status(instanceID)
        if info.pid == nil && launches.latest(instanceID: instanceID) == nil { return L10n.t("ai.studio.layers.notRunning") }
        return L10n.t("ai.studio.layers.noLog")
    }

    private func badge(_ ok: Bool, _ at: Date?) -> AnyView {
        AnyView(MetricBadge(confidence: ok ? .confirmed : .unavailable, source: ok ? .runtimeLog : nil, updatedAt: at, note: ok ? nil : L10n.t("ai.studio.layers.noLog")))
    }

    /// Расхождения между заданным и подтверждённым (наблюдение, без каких-либо действий).
    private func mismatch(_ prof: AIModelProfile, _ r: AILaunchRecord) -> [String] {
        var out: [String] = []
        let l = r.layout
        if let g = l.gpuLayers, let t = l.totalLayers, prof.gpuLayers >= 0, prof.gpuLayers < t, g != prof.gpuLayers { out.append(L10n.t("ai.studio.layers.mismatch.ngl", prof.gpuLayers, g)) }
        if let c = l.contextSize, c != prof.contextSize { out.append(L10n.t("ai.studio.layers.mismatch.ctx", prof.contextSize, c)) }
        if let t = l.threads, prof.threads > 0, t != prof.threads { out.append(L10n.t("ai.studio.layers.mismatch.threads", prof.threads, t)) }
        return out
    }

    private func fact(_ k: String, _ v: String?, badge: AnyView) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(k).font(.caption).foregroundColor(p.textSecondary)
            Text(verbatim: v ?? L10n.t("ai.metric.unavailable")).font(.system(size: 20, weight: .semibold, design: .rounded).monospacedDigit()).foregroundColor(v == nil ? p.textSecondary : p.text)
            badge
        }
    }

    private func small(_ k: String, _ v: String?) -> some View {
        VStack(alignment: .leading, spacing: 1) { Text(k).font(.caption2).foregroundColor(p.textSecondary); Text(verbatim: v ?? L10n.t("ai.metric.unavailable")).font(.callout.monospacedDigit()).foregroundColor(v == nil ? p.textSecondary : p.text) }
    }

    @ViewBuilder private func deviceTable(_ l: AILaunchLayout) -> some View {
        if !l.devices.isEmpty { Text(L10n.t("ai.studio.layers.devices", l.devices.joined(separator: " · "))).font(.caption).foregroundColor(p.textSecondary) }
        if l.buffers.isEmpty { Text(L10n.t("ai.studio.layers.noBuffers")).font(.caption).foregroundColor(p.textSecondary) }
        else {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 4) {
                GridRow {
                    Text(L10n.t("ai.studio.layers.device")).font(.caption.weight(.semibold)); Text(L10n.t("ai.studio.layers.weights")).font(.caption.weight(.semibold))
                    Text("KV Cache").font(.caption.weight(.semibold)); Text(L10n.t("ai.studio.layers.compute")).font(.caption.weight(.semibold)); Text(L10n.t("ai.studio.layers.output")).font(.caption.weight(.semibold))
                }
                ForEach(l.deviceNames, id: \.self) { d in
                    GridRow {
                        HStack(spacing: 4) { Text(verbatim: d).font(.system(size: 12, design: .monospaced)); Text(AILaunchLayout.isGPUDevice(d) ? "GPU" : "RAM").font(.system(size: 9)).padding(.horizontal, 4).background((AILaunchLayout.isGPUDevice(d) ? p.accent : p.textSecondary).opacity(0.2)).clipShape(Capsule()) }
                        cell(l.bufferMiB(device: d, kind: .model)); cell(l.bufferMiB(device: d, kind: .kv)); cell(l.bufferMiB(device: d, kind: .compute)); cell(l.bufferMiB(device: d, kind: .output))
                    }
                }
            }
        }
    }

    private func cell(_ v: Double?) -> some View { Text(verbatim: v.map { Fmt.bytes(UInt64($0 * 1_048_576)) } ?? Fmt.dash).font(.callout.monospacedDigit()).foregroundColor(v == nil ? p.textSecondary : p.text) }

    @ViewBuilder private func kvRow(_ l: AILaunchLayout) -> some View {
        HStack(spacing: 18) {
            small("KV Cache", l.kvTotalMiB.map { Fmt.bytes(UInt64($0 * 1_048_576)) })
            small(L10n.t("ai.studio.layers.kvType"), (l.kvTypeK.map { "K \($0)" } ?? "") + (l.kvTypeV.map { " · V \($0)" } ?? ""))
            small(L10n.t("ai.studio.layers.kvPlacement"), kvPlacement(l))
        }
    }

    /// Размещение KV Cache — по устройствам буферов KV из журнала.
    private func kvPlacement(_ l: AILaunchLayout) -> String? {
        let kv = l.buffers.filter { $0.kind == .kv }
        if kv.isEmpty { return nil }
        return kv.map { "\($0.device) \(Fmt.bytes(UInt64($0.mib * 1_048_576)))" }.joined(separator: " · ")
    }

    // MARK: Процесс

    private var processCard: some View {
        let info = controller.status(instanceID)
        let detail = telemetry.details[instanceID]
        let inst = studio.instance(instanceID)
        let rt = inst.flatMap { studio.runtime($0.runtimeID) }
        let art = inst.flatMap { studio.artifact($0.artifactID) }
        let lay = current?.layout
        let now = detail?.date
        return CardView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L10n.t("ai.studio.proc.title")).font(.headline)
                    Spacer()
                    if let t = telemetry.lastUpdate { Text(L10n.t("ai.studio.diag.updated", Fmt.time(t))).font(.caption).foregroundColor(p.textSecondary) }
                }
                if telemetry.isSlowedDown { Label(L10n.t("ai.studio.diag.slowed", Int(telemetry.effectiveInterval)), systemImage: "tortoise").font(.caption).foregroundColor(p.warning) }
                if let i = telemetry.issue { Label(i, systemImage: "wifi.exclamationmark").font(.caption).foregroundColor(p.warning) }
                if detail == nil { Label(info.pid == nil ? L10n.t("ai.studio.proc.notRunning") : L10n.t("ai.studio.diag.collecting"), systemImage: "questionmark.circle").font(.callout).foregroundColor(p.textSecondary) }
                Grid(alignment: .leading, horizontalSpacing: 26, verticalSpacing: 8) {
                    GridRow {
                        row("PID", detail.map { String($0.pid) }, .confirmed, .os, now)
                        row(L10n.t("ai.info.uptime"), info.uptimeSeconds.map { Fmt.duration(Double($0)) }, .confirmed, .os, info.lastUpdate)
                        row(L10n.t("ai.info.api"), apiText(info.apiHealth), info.apiHealth == nil ? .unavailable : .confirmed, .runtimeAPI, info.lastUpdate)
                    }
                    GridRow {
                        row(L10n.t("ai.studio.instances.runtime"), rt.map { $0.name + ($0.version.flatMap { $0.split(separator: "\n").first.map { " · " + $0 } } ?? "") }, rt == nil ? .unavailable : .confirmed, .config, rt?.detectedAt)
                        row(L10n.t("ai.studio.proc.endpoint"), detail.flatMap { d in d.argValue("--port").map { (d.argValue("--host") ?? "") + ":" + $0 } }, detail == nil ? .unavailable : .confirmed, .os, now)
                        row(L10n.t("ai.studio.proc.osThreads"), detail?.osThreads.map(String.init), detail?.osThreads == nil ? .unavailable : .confirmed, .os, now)
                    }
                    GridRow {
                        row(L10n.t("ai.studio.proc.nThreads"), threadsText(lay, detail), threadsText(lay, detail) == nil ? .unavailable : .confirmed, lay?.threads != nil ? .runtimeLog : .os, lay?.threads != nil ? current?.capturedAt : now)
                        row(L10n.t("ai.studio.layers.ctx"), ctxText(lay, detail), ctxText(lay, detail) == nil ? .unavailable : .confirmed, ctxSource(lay, detail), now ?? current?.capturedAt)
                        row("batch / ubatch", batchText(lay, detail), batchText(lay, detail) == nil ? .unavailable : .confirmed, lay?.batchSize != nil ? .runtimeLog : .os, lay?.batchSize != nil ? current?.capturedAt : now)
                    }
                }
                fullWidth(L10n.t("ai.studio.proc.exe"), detail?.exePath, .os, now)
                fullWidth(L10n.t("ai.studio.proc.model"), detail?.modelPathArgument, .os, now)
                if let d = detail, let m = d.modelPathArgument, let a = art, m != a.path { Label(L10n.t("ai.studio.proc.modelDiffers", a.path), systemImage: "exclamationmark.triangle").font(.caption).foregroundColor(p.warning) }
                if let d = detail, !d.arguments.isEmpty {
                    DisclosureGroup(L10n.t("ai.studio.proc.args")) {
                        Text(verbatim: d.arguments.dropFirst().joined(separator: " ")).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8).background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
                        Text(L10n.t("ai.studio.proc.args.hint")).font(.caption2).foregroundColor(p.textSecondary)
                    }.font(.caption)
                }
                let probs = telemetry.problems[instanceID] ?? []
                if !probs.isEmpty {
                    Text(L10n.t("ai.studio.proc.problems")).font(.caption.weight(.semibold)).foregroundColor(p.textSecondary)
                    ForEach(probs.suffix(6)) { l in Text(verbatim: l.text).font(.system(size: 10.5, design: .monospaced)).foregroundColor(l.level == .error ? p.error : p.warning).textSelection(.enabled).lineLimit(2) }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func apiText(_ h: AIHealth?) -> String {
        switch h { case .ok?: return L10n.t("ai.api.ready"); case .loading?: return L10n.t("ai.api.loading"); case .unauthorized?: return L10n.t("ai.api.unauthorized"); case .error(let c)?: return L10n.t("ai.api.code", c); case .unreachable?: return L10n.t("ai.api.down"); case nil: return L10n.t("ai.metric.unavailable") }
    }

    private func row(_ k: String, _ v: String?, _ c: AIMetricConfidence, _ s: AIMetricSource, _ at: Date?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(k).font(.caption).foregroundColor(p.textSecondary)
            Text(verbatim: v ?? L10n.t("ai.metric.unavailable")).font(.callout.monospacedDigit()).foregroundColor(v == nil ? p.textSecondary : p.text).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            MetricBadge(confidence: v == nil ? .unavailable : c, source: v == nil ? nil : s, updatedAt: at)
        }.frame(minWidth: 170, alignment: .leading)
    }

    private func fullWidth(_ k: String, _ v: String?, _ s: AIMetricSource, _ at: Date?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(k).font(.caption).foregroundColor(p.textSecondary).frame(width: 150, alignment: .leading)
            Text(verbatim: v ?? L10n.t("ai.metric.unavailable")).font(.system(size: 11.5, design: .monospaced)).foregroundColor(v == nil ? p.textSecondary : p.text).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
            Spacer()
            MetricBadge(confidence: v == nil ? .unavailable : .confirmed, source: v == nil ? nil : s, updatedAt: at)
        }
    }

    // Значения берутся из журнала запуска, а если процесс запущен не из NEXUS и журнала нет — из аргументов командной строки процесса (ОС) или /props runtime.
    private func threadsText(_ lay: AILaunchLayout?, _ d: AIProcessDetail?) -> String? {
        if let t = lay?.threads { return "\(t)" + (lay?.threadsBatch.map { " (batch \($0))" } ?? "") }
        return d?.argValue("-t", "--threads").map { v in v + (d?.argValue("-tb", "--threads-batch").map { " (batch \($0))" } ?? "") }
    }

    private func ctxText(_ lay: AILaunchLayout?, _ d: AIProcessDetail?) -> String? {
        if let c = lay?.contextSize { return String(c) }
        if let a = d?.argValue("-c", "--ctx-size") { return a }
        return telemetry.runtime[instanceID]?.props?.contextSize.map { String($0) }
    }

    private func ctxSource(_ lay: AILaunchLayout?, _ d: AIProcessDetail?) -> AIMetricSource {
        if lay?.contextSize != nil { return .runtimeLog }
        return d?.argValue("-c", "--ctx-size") != nil ? .os : .runtimeAPI
    }

    private func batchText(_ lay: AILaunchLayout?, _ d: AIProcessDetail?) -> String? {
        if let b = lay?.batchSize, let u = lay?.ubatchSize { return "\(b) / \(u)" }
        let b = d?.argValue("-b", "--batch-size"), u = d?.argValue("-ub", "--ubatch-size")
        if b == nil && u == nil { return nil }
        return (b ?? "—") + " / " + (u ?? "—")
    }

    // MARK: Память

    /// Память процесса и системная память показываются раздельно и не суммируются друг с другом.
    private var memoryCard: some View {
        let detail = telemetry.details[instanceID]
        let art = studio.instance(instanceID).flatMap { studio.artifact($0.artifactID) }
        let snap = monitor.snapshot
        let hist = telemetry.histories[instanceID] ?? []
        return CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.t("ai.studio.mem.title")).font(.headline)
                HStack(alignment: .top, spacing: 28) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.t("ai.studio.mem.process")).font(.callout.weight(.semibold))
                        mem(L10n.t("ai.studio.mem.gguf"), detail?.modelFileBytes ?? art?.sizeBytes, detail?.modelFileBytes != nil ? .os : .fileMetadata, detail?.modelFileBytes != nil ? detail?.date : art?.modifiedAt)
                        mem("RSS", detail?.rssBytes, .os, detail?.date)
                        mem(L10n.t("ai.studio.mem.anon"), detail?.rssAnonBytes, .os, detail?.date)
                        mem(L10n.t("ai.studio.mem.file"), detail?.rssFileBytes, .os, detail?.date)
                        mem("SWAP " + L10n.t("ai.studio.mem.ofProcess"), detail?.swapBytes, .os, detail?.date)
                        mem(L10n.t("ai.studio.mem.peak"), detail?.peakRSSBytes, .os, detail?.date)
                        mem(L10n.t("ai.studio.mem.procVRAM"), detail?.vramBytes, .driver, detail?.date)
                        if detail?.amdGTTBytes != nil { mem("GTT " + L10n.t("ai.studio.mem.ofProcess"), detail?.amdGTTBytes, .driver, detail?.date) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.t("ai.studio.mem.system")).font(.callout.weight(.semibold))
                        mem(L10n.t("ai.studio.mem.ramUsed"), snap?.base.memory?.used, .os, snap?.date)
                        mem(L10n.t("ai.studio.mem.ramAvail"), snap?.base.memory?.available, .os, snap?.date)
                        mem(L10n.t("ai.studio.mem.ramTotal"), snap?.base.memory?.total, .os, snap?.date)
                        mem("SWAP", snap?.base.memory.map { $0.swapUsed }, .os, snap?.date)
                        ForEach(snap?.base.gpus ?? []) { g in mem("VRAM \(g.name)", g.memoryUsedMiB.flatMap { u in g.memoryTotalMiB.map { _ in UInt64(u * 1_048_576) } }, .driver, snap?.date, of: g.memoryTotalMiB.map { UInt64($0 * 1_048_576) }) }
                        ForEach(snap?.otherGPUs ?? []) { g in mem("VRAM \(g.title)", g.vramUsedBytes, .driver, snap?.date, of: g.vramTotalBytes) }
                        if snap == nil { Text(L10n.t("ai.studio.diag.collecting")).font(.caption).foregroundColor(p.textSecondary) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                Text(L10n.t("ai.studio.mem.hint")).font(.caption).foregroundColor(p.textSecondary)
                SeriesChart(title: L10n.t("ai.studio.mem.chart"), unit: .bytes, palette: p, series: [
                    ("RSS", p.chart[0], hist.compactMap { h in h.rssBytes.map { (h.date, Double($0)) } }),
                    (L10n.t("ai.studio.mem.anon"), p.chart[2], hist.compactMap { h in h.anonBytes.map { (h.date, Double($0)) } }),
                    (L10n.t("ai.studio.mem.file"), p.chart[4], hist.compactMap { h in h.fileBytes.map { (h.date, Double($0)) } }),
                    ("VRAM", p.chart[1], hist.compactMap { h in h.vramBytes.map { (h.date, Double($0)) } })])
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func mem(_ k: String, _ v: UInt64?, _ s: AIMetricSource, _ at: Date?, of total: UInt64? = nil) -> some View {
        HStack(spacing: 8) {
            Text(k).font(.callout).foregroundColor(p.textSecondary).lineLimit(1)
            Spacer(minLength: 6)
            Text(verbatim: v.map { Fmt.bytes($0) + (total.map { " / " + Fmt.bytes($0) } ?? "") } ?? L10n.t("ai.metric.unavailable")).font(.callout.monospacedDigit()).foregroundColor(v == nil ? p.textSecondary : p.text)
            MetricBadge(confidence: v == nil ? .unavailable : .confirmed, source: v == nil ? nil : s, updatedAt: at)
        }
    }

    // MARK: Runtime: производительность и очередь

    private var runtimeCard: some View {
        let lay = current?.layout
        let m = telemetry.metrics(instanceID, logContext: lay?.contextSize)
        let info = controller.status(instanceID)
        let inst = studio.instance(instanceID)
        let cfg = inst.flatMap { studio.config($0.configID) }
        let load = controller.startupDurations[instanceID]
        let hist = telemetry.runtimeHistory[instanceID] ?? []
        let external: Bool = { if case .external = info.status { return true }; return false }()
        return CardView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(L10n.t("ai.studio.rt.title")).font(.headline)
                    Spacer()
                    if let t = telemetry.runtime[instanceID]?.date { Text(L10n.t("ai.studio.diag.updated", Fmt.time(t))).font(.caption).foregroundColor(p.textSecondary) }
                }
                Text(L10n.t("ai.studio.rt.hint")).font(.caption).foregroundColor(p.textSecondary)
                if !m.metricsEnabled, telemetry.runtime[instanceID] != nil {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "info.circle").foregroundColor(p.accent)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.t("ai.studio.rt.needMetrics")).font(.callout)
                            if external { Text(L10n.t("ai.studio.rt.externalNote")).font(.caption).foregroundColor(p.textSecondary) }
                            else if cfg?.values["--metrics"] == "on" { Text(L10n.t("ai.studio.rt.enabledPendingRestart")).font(.caption).foregroundColor(p.warning) }
                            else if cfg != nil { Button(L10n.t("ai.studio.rt.enable")) { confirmMetrics = true }.controlSize(.small) }
                            if let n = metricsNote { Text(verbatim: n).font(.caption).foregroundColor(p.warning) }
                        }
                    }.padding(8).background(p.accent.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 8))
                }
                Text(L10n.t("ai.studio.rt.instance")).font(.callout.weight(.semibold))
                Grid(alignment: .leading, horizontalSpacing: 26, verticalSpacing: 8) {
                    GridRow {
                        metric(L10n.t("ai.studio.rt.genInstant"), m.generationInstant, unit: L10n.t("ai.chat.tps"))
                        metric(L10n.t("ai.studio.rt.promptInstant"), m.promptInstant, unit: L10n.t("ai.chat.tps"))
                        metric(L10n.t("ai.studio.rt.active"), m.activeRequests)
                        metric(L10n.t("ai.studio.rt.queue"), m.queueLength)
                    }
                    GridRow {
                        metric(L10n.t("ai.studio.rt.genAvg"), m.generationAverage, unit: L10n.t("ai.chat.tps"))
                        metric(L10n.t("ai.studio.rt.promptAvg"), m.promptAverage, unit: L10n.t("ai.chat.tps"))
                        metric(L10n.t("ai.studio.rt.kv"), m.kvUsagePercent, unit: "%")
                        metric(L10n.t("ai.studio.rt.slots"), m.totalSlots)
                    }
                    GridRow {
                        metric(L10n.t("ai.studio.layers.ctx"), m.contextCapacity)
                        metric(L10n.t("ai.studio.rt.ctxUsed"), m.contextUsed)
                        loadCell(load)
                        metric(L10n.t("ai.studio.rt.build"), m.buildInfo)
                    }
                }
                if let used = m.contextUsed.value, let cap = m.contextCapacity.value, cap > 0 { UsageBar(fraction: Double(used) / Double(cap), color: p.level(Double(used) / Double(cap) * 100)) }
                Text(L10n.t("ai.studio.rt.requestNote")).font(.caption).foregroundColor(p.textSecondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 360), spacing: 12, alignment: .top)], spacing: 12) {
                    SeriesChart(title: L10n.t("ai.studio.rt.chart.gen"), unit: .tokensPerSecond, palette: p, series: [
                        (L10n.t("ai.studio.rt.genInstant"), p.chart[1], hist.compactMap { h in h.generationInstant.map { (h.date, $0) } }),
                        (L10n.t("ai.studio.rt.genAvg"), p.chart[0], hist.compactMap { h in h.generationAverage.map { (h.date, $0) } })])
                    SeriesChart(title: L10n.t("ai.studio.rt.chart.prompt"), unit: .tokensPerSecond, palette: p, series: [
                        (L10n.t("ai.studio.rt.promptInstant"), p.chart[4], hist.compactMap { h in h.promptInstant.map { (h.date, $0) } })])
                    SeriesChart(title: L10n.t("ai.studio.rt.chart.kv"), unit: .percent, palette: p, series: [("KV", p.chart[2], hist.compactMap { h in h.kvUsagePercent.map { (h.date, $0) } })])
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .confirmationDialog(L10n.t("ai.studio.rt.enable.title"), isPresented: $confirmMetrics, titleVisibility: .visible) {
            Button(L10n.t("ai.studio.rt.enable.confirm")) {
                if let cid = inst?.configID { let users = studio.enableMetrics(configID: cid); metricsNote = L10n.t("ai.studio.rt.enabled", users.map(\.name).joined(separator: ", ")) }
            }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        } message: {
            let users = studio.registry.instances.filter { $0.configID == inst?.configID }.map(\.name).joined(separator: ", ")
            Text(L10n.t("ai.studio.rt.enable.message", cfg?.name ?? "", users))
        }
    }

    private func metric<V: Equatable & Sendable>(_ k: String, _ m: AIMetric<V>, unit: String? = nil) -> some View {
        let text: String? = m.value.map { v in
            if let d = v as? Double { return (unit == "%" ? Fmt.percent(d) : Fmt.decimal(d, decimals: 1) + (unit.map { " " + $0 } ?? "")) }
            return "\(v)"
        }
        return VStack(alignment: .leading, spacing: 2) {
            Text(k).font(.caption).foregroundColor(p.textSecondary)
            Text(verbatim: text ?? L10n.t("ai.metric.unavailable")).font(.callout.monospacedDigit()).foregroundColor(text == nil ? p.textSecondary : p.text).lineLimit(1)
            MetricBadge(confidence: m.confidence, source: m.source, updatedAt: m.updatedAt, note: m.note)
        }.frame(minWidth: 150, alignment: .leading)
    }

    private func loadCell(_ v: TimeInterval?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L10n.t("ai.studio.rt.loadTime")).font(.caption).foregroundColor(p.textSecondary)
            Text(verbatim: v.map { Fmt.decimal($0, decimals: 1) + " " + L10n.t("unit.sec") } ?? L10n.t("ai.metric.unavailable")).font(.callout.monospacedDigit()).foregroundColor(v == nil ? p.textSecondary : p.text)
            MetricBadge(confidence: v == nil ? .unavailable : .confirmed, source: v == nil ? nil : .app, updatedAt: nil, note: v == nil ? L10n.t("ai.studio.rt.loadTime.none") : L10n.t("ai.studio.rt.loadTime.note"))
        }.frame(minWidth: 150, alignment: .leading)
    }

    // MARK: История запусков

    private var historyCard: some View {
        let list = launches.records(instanceID: instanceID)
        return CardView {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("ai.studio.layers.history")).font(.headline)
                Text(L10n.t("ai.studio.layers.history.hint")).font(.caption).foregroundColor(p.textSecondary)
                if list.isEmpty { UnavailableView(message: L10n.t("ai.studio.layers.history.empty")) }
                ForEach(list) { r in
                    Button { selectedLaunch = r.id } label: {
                        HStack(spacing: 14) {
                            Image(systemName: (current?.id == r.id) ? "largecircle.fill.circle" : "circle").foregroundColor(p.accent)
                            Text(verbatim: Fmt.dateTime(r.capturedAt)).font(.callout.weight(.medium)).frame(width: 150, alignment: .leading)
                            Text(L10n.t("ai.studio.layers.history.row", r.layout.gpuLayers.map(String.init) ?? Fmt.dash, r.layout.totalLayers.map(String.init) ?? Fmt.dash, r.requested["-ngl"] ?? Fmt.dash)).font(.caption)
                            Text(verbatim: r.layout.kvTotalMiB.map { "KV " + Fmt.bytes(UInt64($0 * 1_048_576)) } ?? "").font(.caption).foregroundColor(p.textSecondary)
                            Text(verbatim: r.layout.contextSize.map { "ctx \($0)" } ?? "").font(.caption).foregroundColor(p.textSecondary)
                            Spacer()
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).textSelection(.disabled)
                    Divider().opacity(0.4)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
