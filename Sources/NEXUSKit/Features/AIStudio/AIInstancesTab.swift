import SwiftUI

enum InstancesPane: String, CaseIterable, Identifiable {
    case instances, configs, runtimes, endpoints
    var id: String { rawValue }
    var title: String { L10n.t("ai.studio.pane.\(rawValue)") }
}

struct AIInstancesTab: View {
    @ObservedObject var studio: AIStudioStore
    @ObservedObject var controller: AIInstanceController
    let runner: AdminRunner
    @ObservedObject var connection: ServerConnection
    @Binding var editorArtifact: String?
    @Binding var showEditor: Bool
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var hub: AIStudioHub
    @State private var pane: InstancesPane = .instances
    @State private var editing: AIInstance?
    @State private var logsFor: AIInstance?
    private enum InstanceAction: String {
        case stop, restart, delete
    }

    private struct PendingAction {
        let action: InstanceAction
        let instanceID: String
    }

    @State private var pendingAction: PendingAction?
    @State private var confirmAction = false
    @State private var apiResults: [String: String] = [:]
    /// Раскрыты ли проверки запуска: пока пользователь не трогал, раскрыты только при замечаниях.
    @State private var checksOpen: [String: Bool] = [:]

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Picker("", selection: $pane) { ForEach(InstancesPane.allCases) { Text($0.title).tag($0) } }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 520)
                Spacer(minLength: 0)
                if pane == .instances { newButton }
            }
            if let n = controller.notice { HStack { Text(verbatim: n).font(.callout); Spacer(); Button { controller.notice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.clickingPlain).textSelection(.disabled) }
                .padding(8).background(p.warning.opacity(0.18)).clipShape(RoundedRectangle(cornerRadius: 8)) }
            if let c = controller.connectionIssue, connection.state == .connected { Label(c, systemImage: "wifi.exclamationmark").font(.caption).foregroundColor(p.warning) }
            switch pane {
            case .instances: instancesPane
                .alert(L10n.t("ai.force.title"), isPresented: Binding(get: { controller.info.values.contains { $0.offerForceStop } }, set: { _ in })) {
                    Button(L10n.t("ai.force.confirm"), role: .destructive) { for (id, i) in controller.info where i.offerForceStop { Task { await controller.forceStop(id) } } }
                    Button(L10n.t("ai.force.wait"), role: .cancel) { for id in controller.info.keys { controller.dismissForce(id) } }
                } message: { Text(L10n.t("ai.studio.force.message")) }
            case .configs: AIConfigsPane(studio: studio)
            case .runtimes: AIRuntimesPane(studio: studio, runner: runner, connection: connection)
            case .endpoints: AIEndpointsPane(studio: studio)
            }
        }
        .sheet(isPresented: $showEditor, onDismiss: { editorArtifact = nil }) { InstanceEditorSheet(studio: studio, existing: nil, artifactID: editorArtifact) }
        .sheet(item: $editing) { instance in
            let info = controller.status(instance.id)
            InstanceEditorSheet(studio: studio, existing: instance, artifactID: nil,
                                readOnly: info.operation != nil || info.pid != nil || info.status == .running || info.status == .starting)
        }
        .sheet(item: $logsFor) { i in InstanceLogsSheet(controller: controller, instance: i) }
        .alert(pendingAction.map { L10n.t("ai.studio.instances.\($0.action.rawValue)Title") } ?? "",
               isPresented: $confirmAction, presenting: pendingAction) { request in
            Button(actionLabel(request.action), role: .destructive) {
                pendingAction = nil
                Task {
                    switch request.action {
                    case .stop: await controller.stop(request.instanceID)
                    case .restart: await controller.restart(request.instanceID)
                    case .delete:
                        if await controller.remove(request.instanceID) { hub.perf.removeInstance(request.instanceID) }
                    }
                }
            }
            Button(L10n.t("common.cancel"), role: .cancel) { pendingAction = nil }
        } message: { request in
            switch request.action {
            case .stop: Text(L10n.t("ai.stop.message"))
            case .restart: Text(L10n.t("ai.restart.message"))
            case .delete: Text(L10n.t("ai.studio.instances.deleteMessage"))
            }
        }

    }

    private func confirm(_ action: InstanceAction, for id: String) {
        pendingAction = PendingAction(action: action, instanceID: id)
        confirmAction = true
    }

    private func actionLabel(_ action: InstanceAction) -> String {
        switch action {
        case .stop: return L10n.t("ai.stop.confirm")
        case .restart: return L10n.t("ai.restart.confirm")
        case .delete: return L10n.t("ai.profile.delete")
        }
    }

    // MARK: Экземпляры

    private var missingPrerequisites: Bool { studio.registry.artifacts.isEmpty || studio.registry.runtimes.isEmpty || studio.registry.configs.isEmpty }

    private var newButton: some View {
        Button { editorArtifact = nil; showEditor = true } label: { Label(L10n.t("ai.studio.instances.new"), systemImage: "plus") }.buttonStyle(.clickingProminent)
            .disabled(missingPrerequisites)
    }

    private var instancesPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            if missingPrerequisites {
                Text(L10n.t("ai.studio.instances.prereq")).font(.caption).foregroundColor(p.textSecondary)
            }
            if studio.registry.instances.isEmpty {
                CardView { Text(L10n.t("ai.studio.instances.empty")).font(.callout).foregroundColor(p.textSecondary).frame(maxWidth: .infinity).padding(.vertical, 12) }
            }
            ForEach(studio.registry.instances) { card($0) }
        }
    }

    private func badge(_ s: AIInstanceStatus) -> some View {
        let color: Color = { switch s { case .running: return p.success; case .starting, .stopping: return p.warning; case .error: return p.error; case .external: return p.accent; case .stopped, .unknown: return p.textSecondary } }()
        return HStack(spacing: 5) { Circle().fill(color).frame(width: 8, height: 8); Text(s.title).font(.caption.weight(.semibold)).foregroundColor(color) }
            .padding(.horizontal, 9).padding(.vertical, 3).background(color.opacity(0.15)).clipShape(Capsule())
    }

    private func card(_ inst: AIInstance) -> some View {
        let info = controller.status(inst.id)
        let art = studio.artifact(inst.artifactID), cfg = studio.config(inst.configID), rt = studio.runtime(inst.runtimeID)
        let busy = info.operation != nil
        let running: Bool = { switch info.status { case .running, .starting: return true; default: return false } }()
        let spec = try? studio.launchSpec(for: inst.id)
        return CardView {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Text(verbatim: inst.name).font(.system(size: 15, weight: .semibold))
                    badge(info.status)
                    if let op = info.operation { ProgressView().controlSize(.small); Text(L10n.t("ai.studio.op.\(op)")).font(.caption).foregroundColor(p.textSecondary) }
                    Spacer()
                    Button { Task { await controller.start(inst.id) } } label: { Label(L10n.t("ai.start"), systemImage: "play.fill") }.buttonStyle(.clickingProminent)
                        .disabled(busy || running || connection.state != .connected)
                    Button { confirm(.stop, for: inst.id) } label: { Label(L10n.t("ai.stop"), systemImage: "stop.fill") }.disabled(busy || connection.state != .connected || !isRunningLike(info.status))
                    Button { confirm(.restart, for: inst.id) } label: { Image(systemName: "arrow.clockwise") }.help(L10n.t("ai.restart")).disabled(busy || connection.state != .connected || !running)
                    Button { logsFor = inst } label: {
                        Label(L10n.t("ai.studio.instances.logs"), systemImage: "doc.text")
                    }
                    Button { editing = inst } label: {
                        Label(L10n.t("ai.studio.instances.edit"), systemImage: "pencil")
                    }
                    Menu {
                        Button(L10n.t("ai.api.check")) { Task { await check(inst) } }
                        Button(L10n.t("ai.preflight")) { Task { await controller.preflight(inst.id) } }
                        if case .external = info.status { Button(L10n.t("ai.adopt")) { Task { await controller.adopt(inst.id) } } }
                        Button(L10n.t("ai.key.create")) { Task { await controller.createKey(inst.id) } }
                        Divider()
                        Button(L10n.t("ai.profile.delete"), role: .destructive) { confirm(.delete, for: inst.id) }.disabled(busy)
                    } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
                }
                if case .error(let m) = info.status { Label(m, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundColor(p.error).textSelection(.enabled) }
                if case .external(let pid) = info.status { Label(L10n.t("ai.external.info", pid), systemImage: "info.circle").font(.callout).foregroundColor(p.accent) }
                Grid(alignment: .leading, horizontalSpacing: 26, verticalSpacing: 6) {
                    GridRow {
                        fact(L10n.t("ai.studio.instances.model"), art.map { $0.name + ($0.metadata?.quantization.map { " · " + $0 } ?? "") } ?? "—")
                        fact(L10n.t("ai.studio.instances.runtime"), rt.map { $0.name + ($0.version.map { " · " + $0.split(separator: "\n").first.map(String.init)! } ?? "") } ?? "—")
                        fact(L10n.t("ai.studio.instances.config"), cfg?.name ?? "—")
                    }
                    GridRow {
                        fact("PID", info.pid.map(String.init) ?? Fmt.dash)
                        fact(L10n.t("ai.info.port"), String(inst.port))
                        fact(L10n.t("ai.info.uptime"), info.uptimeSeconds.map { Fmt.duration(Double($0)) } ?? Fmt.dash)
                    }
                    GridRow {
                        fact("RAM", info.rssBytes.map { Fmt.bytes($0) } ?? Fmt.dash)
                        fact("VRAM", info.vramMiB.map { Fmt.bytes(UInt64($0 * 1_048_576)) } ?? Fmt.dash)
                        fact(L10n.t("ai.info.api"), apiText(info.apiHealth))
                    }
                }
                HStack(spacing: 6) {
                    Text(verbatim: studio.endpoint(inst.endpointID)?.baseURL ?? "").font(.system(size: 11, design: .monospaced)).foregroundColor(p.textSecondary).textSelection(.enabled)
                    CopyButton(text: studio.endpoint(inst.endpointID)?.baseURL ?? "")
                    if let r = apiResults[inst.id] { Text(verbatim: r).font(.caption).foregroundColor(p.textSecondary) }
                }
                if let s = spec {
                    DisclosureGroup(L10n.t("ai.command.title")) {
                        HStack(alignment: .top) {
                            Text(verbatim: s.displayCommand).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            CopyButton(text: s.displayCommand)
                        }.padding(8).background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
                    }.font(.caption)
                }
                if !info.preflight.isEmpty {
                    let passed = info.preflight.filter { $0.status == .ok }.count
                    DisclosureGroup(isExpanded: Binding(get: { checksOpen[inst.id] ?? (passed < info.preflight.count) }, set: { checksOpen[inst.id] = $0 })) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(info.preflight) { c in
                                HStack(alignment: .top, spacing: 6) {
                                    Image(systemName: c.status == .ok ? "checkmark.circle.fill" : (c.status == .warn ? "exclamationmark.triangle.fill" : "xmark.octagon.fill")).foregroundColor(c.status == .ok ? p.success : (c.status == .warn ? p.warning : p.error)).font(.caption)
                                    Text(verbatim: c.message).font(.caption)
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    } label: { Text(L10n.t("ai.studio.instances.checks", passed, info.preflight.count)) }.font(.caption)
                }
                if !info.startLog.isEmpty {
                    Text(verbatim: info.startLog.joined(separator: "\n")).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(8).background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    private func isRunningLike(_ s: AIInstanceStatus) -> Bool { if case .error = s { return true }; if case .starting = s { return true }; return s == .running }

    private func apiText(_ h: AIHealth?) -> String {
        switch h {
        case .ok?: return L10n.t("ai.api.ready")
        case .loading?: return L10n.t("ai.api.loading")
        case .unauthorized?: return L10n.t("ai.api.unauthorized")
        case .error(let c)?: return L10n.t("ai.api.code", c)
        case .unreachable?: return L10n.t("ai.api.down")
        case nil: return Fmt.dash
        }
    }

    private func fact(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(.caption2).foregroundColor(p.textSecondary)
            Text(verbatim: v).font(.callout).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        }.frame(minWidth: 150, alignment: .leading)
    }

    private func check(_ inst: AIInstance) async {
        apiResults[inst.id] = L10n.t("ai.api.checking")
        guard let h = await controller.checkAPI(inst.id) else { apiResults[inst.id] = L10n.t("ai.studio.api.noAnswer"); return }
        var parts = ["/health: \(h.healthCode)", "/v1/models: \(h.modelsCode)"]
        if !h.models.isEmpty { parts.append(h.models.joined(separator: ", ")) }
        if let m = h.loadedModelPath { parts.append(L10n.t("ai.studio.api.loaded", (m as NSString).lastPathComponent)) }
        if let c = h.loadedContext { parts.append("ctx \(c)") }
        if let e = h.error { parts.append(e) }
        apiResults[inst.id] = parts.joined(separator: " · ")
    }
}

// MARK: - Журнал экземпляра

struct InstanceLogsSheet: View {
    @ObservedObject var controller: AIInstanceController
    let instance: AIInstance
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themes: ThemeStore
    @State private var lines: [AIParser.LogLine] = []
    @State private var lineCount = 300
    @State private var previous = false
    @State private var filter = ""
    @State private var loading = false

    var body: some View {
        let p = themes.palette
        let shown = lines.filter { filter.isEmpty || $0.text.localizedCaseInsensitiveContains(filter) }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.t("ai.studio.logs.title", instance.name)).font(.headline)
                Spacer()
                Picker("", selection: $lineCount) { Text("100").tag(100); Text("300").tag(300); Text("1000").tag(1000) }.labelsHidden().frame(width: 80)
                Toggle(L10n.t("ai.logs.previous"), isOn: $previous).toggleStyle(.checkbox)
                TextField(L10n.t("ai.logs.filter"), text: $filter).textFieldStyle(.roundedBorder).frame(width: 160)
                CopyButton(text: shown.map(\.text).joined(separator: "\n"))
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }.disabled(loading)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(shown) { l in
                            Text(verbatim: l.text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                                .foregroundColor(l.level == .error ? p.error : (l.level == .warning ? p.warning : p.text)).frame(maxWidth: .infinity, alignment: .leading).id(l.id)
                        }
                        if shown.isEmpty { Text(loading ? L10n.t("ai.logs.loading") : L10n.t("ai.logs.empty")).foregroundColor(p.textSecondary) }
                    }.padding(8)
                }
                .background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
                .onChange(of: lines.count) { _ in if let id = shown.last?.id { proxy.scrollTo(id, anchor: .bottom) } }
            }
            HStack { Text(L10n.t("ai.logs.hint")).font(.caption).foregroundColor(p.textSecondary); Spacer(); Button(L10n.t("common.close")) { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(16).frame(width: 760, height: 520)
        .task(id: "\(lineCount)-\(previous)") { await load() }
    }

    private func load() async {
        loading = true
        lines = await controller.logs(instance.id, lines: lineCount, previous: previous)
        loading = false
    }
}
