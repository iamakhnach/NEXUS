import SwiftUI

private func sheetHeader(_ title: String) -> some View { Text(title).font(.headline) }

// MARK: - Экземпляр

struct InstanceEditorSheet: View {
    @ObservedObject var studio: AIStudioStore
    let existing: AIInstance?
    let artifactID: String?
    var readOnly = false
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themes: ThemeStore
    @State private var name = ""
    @State private var art = ""
    @State private var cfg = ""
    @State private var rt = ""
    @EnvironmentObject private var hub: AIStudioHub
    @State private var host = "0.0.0.0"
    @State private var port = 8080
    @State private var keyFile = ""
    @State private var error: String?

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            sheetHeader(existing == nil ? L10n.t("ai.studio.instances.new") : L10n.t("ai.studio.instances.edit"))
            Form {
                TextField(L10n.t("ai.profile.name"), text: $name)
                Picker(L10n.t("ai.studio.instances.model"), selection: $art) { ForEach(studio.registry.artifacts.filter { !$0.missing || $0.id == art }) { Text(verbatim: $0.name + ($0.metadata?.quantization.map { " · " + $0 } ?? "")).tag($0.id) } }
                Picker(L10n.t("ai.studio.instances.config"), selection: $cfg) { ForEach(studio.registry.configs) { Text(verbatim: $0.name).tag($0.id) } }
                Picker(L10n.t("ai.studio.instances.runtime"), selection: $rt) { ForEach(studio.registry.runtimes) { Text(verbatim: $0.name + " (" + $0.binaryPath + ")").tag($0.id) } }
                TextField(L10n.t("ai.profile.host"), text: $host)
                HStack {
                    TextField(L10n.t("ai.profile.port"), value: $port, format: .number.grouping(.never)).frame(width: 140)
                    Button(L10n.t("ai.studio.instances.freePort")) { port = studio.nextFreePort(from: port, host: host) }
                }
                TextField(L10n.t("ai.profile.keyFile"), text: $keyFile)
            }
            .disabled(readOnly)
            Text(L10n.t(readOnly ? "ai.studio.instances.readOnly" : "ai.profile.keyHint")).font(.caption).foregroundColor(p.textSecondary)
            if let e = error { Text(verbatim: e).font(.callout).foregroundColor(p.error) }
            HStack {
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                if !readOnly {
                    Button(L10n.t("common.save")) { save() }.keyboardShortcut(.defaultAction).disabled(name.isEmpty || art.isEmpty || cfg.isEmpty || rt.isEmpty)
                }
            }
        }
        .padding(18).frame(width: 560)
        .onAppear {
            if let e = existing {
                name = e.name; art = e.artifactID; cfg = e.configID; rt = e.runtimeID; host = e.host; port = e.port; keyFile = e.apiKeyFile
            } else {
                art = artifactID ?? studio.registry.artifacts.first?.id ?? ""
                cfg = studio.registry.configs.first?.id ?? ""
                rt = studio.registry.runtimes.first?.id ?? ""
                name = studio.artifact(art)?.name ?? ""
                let d = hub.settings.settings
                host = d.defaultHost; keyFile = d.defaultKeyFile
                port = studio.nextFreePort(from: d.defaultPortStart, host: host)
            }
        }
    }

    private func save() {
        error = nil
        if var e = existing {
            e.name = name; e.artifactID = art; e.configID = cfg; e.runtimeID = rt; e.host = host; e.port = port; e.apiKeyFile = keyFile
            if let m = studio.updateInstance(e) { error = m; return }
        } else {
            if case .failure(let f) = studio.createInstance(name: name, artifactID: art, configID: cfg, runtimeID: rt, host: host, port: port, apiKeyFile: keyFile) { error = f.errorDescription; return }
        }
        dismiss()
    }
}

// MARK: - Конфигурации запуска

struct AIConfigsPane: View {
    @ObservedObject var studio: AIStudioStore
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var hub: AIStudioHub
    @State private var editing: AILaunchConfig?
    @State private var message: String?

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.t("ai.studio.configs.title")).font(.headline)
                Spacer()
                Button { editing = newConfig() } label: { Label(L10n.t("ai.studio.configs.new"), systemImage: "plus") }.buttonStyle(.clickingProminent)
            }
            Text(L10n.t("ai.studio.configs.hint")).font(.caption).foregroundColor(p.textSecondary)
            if let m = message { Text(verbatim: m).font(.callout).foregroundColor(p.warning) }
            if studio.registry.configs.isEmpty { CardView { Text(L10n.t("ai.studio.configs.empty")).font(.callout).foregroundColor(p.textSecondary).frame(maxWidth: .infinity).padding(.vertical, 10) } }
            ForEach(studio.registry.configs) { c in
                let users = studio.registry.instances.filter { $0.configID == c.id }
                CardView {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(verbatim: c.name).font(.system(size: 14, weight: .semibold))
                            Text(c.runtime.title).font(.caption2).padding(.horizontal, 5).background(p.accent.opacity(0.2)).clipShape(Capsule())
                            Spacer()
                            Button(L10n.t("ai.studio.instances.edit")) { editing = c }
                            Button(L10n.t("ai.profile.duplicate")) { var n = c; n.id = studio.newID("cfg-"); n.name += " (копия)"; editing = n }
                            Button(L10n.t("ai.profile.delete"), role: .destructive) { message = studio.removeConfig(c.id) }
                        }
                        Text(verbatim: summary(c)).font(.system(size: 11, design: .monospaced)).foregroundColor(p.textSecondary).textSelection(.enabled)
                        if !users.isEmpty { Text(L10n.t("ai.studio.models.usedBy", users.map(\.name).joined(separator: ", "))).font(.caption).foregroundColor(p.textSecondary) }
                    }
                }
            }
        }
        .sheet(item: $editing) { c in LaunchConfigEditorSheet(studio: studio, draft: c, defaults: hub.settings.settings.defaultLaunchValues) }
    }

    private func newConfig() -> AILaunchConfig {
        let rt = AIRuntimes.runtime(for: .llamaCpp)
        return AILaunchConfig(id: studio.newID("cfg-"), name: "", values: rt.defaultValues().merging(hub.settings.settings.defaultLaunchValues) { $1 })
    }

    private func summary(_ c: AILaunchConfig) -> String {
        let rt = AIRuntimes.runtime(for: c.runtime)
        let items = rt.parameters.compactMap { d in c.values[d.flag].map { "\(d.flag) \($0)" } }
        return (items + c.extraArgs).joined(separator: "  ")
    }
}

struct LaunchConfigEditorSheet: View {
    @ObservedObject var studio: AIStudioStore
    @State var draft: AILaunchConfig
    let defaults: [String: String]
    @State private var extra = ""
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themes: ThemeStore

    private var rt: AIRuntime { AIRuntimes.runtime(for: draft.runtime) }

    var body: some View {
        let p = themes.palette
        VStack(alignment: .leading, spacing: 10) {
            sheetHeader(L10n.t("ai.studio.configs.edit"))
            TextField(L10n.t("ai.profile.name"), text: $draft.name).textFieldStyle(.roundedBorder)
            Text(L10n.t("ai.studio.configs.params", rt.kind.title)).font(.callout.weight(.semibold))
            ForEach(rt.parameters) { d in
                HStack {
                    Toggle(isOn: Binding(get: { d.kind == .flag && d.defaultValue == "on" ? draft.values[d.flag] != "off" : draft.values[d.flag] != nil }, set: { on in
                        if d.kind == .flag && d.defaultValue == "on" { draft.values[d.flag] = on ? nil : "off" } else { draft.values[d.flag] = on ? (d.defaultValue ?? defaultFor(d)) : nil }
                    })) { Text(verbatim: "\(d.flag) " + L10n.t(d.titleKey).replacingOccurrences(of: " (\(d.flag))", with: "")) }.toggleStyle(.checkbox).frame(width: 230, alignment: .leading)
                    if draft.values[d.flag] != nil && !(d.kind == .flag && d.defaultValue == "on") {
                        switch d.kind {
                        case .int: TextField("", text: Binding(get: { draft.values[d.flag] ?? "" }, set: { draft.values[d.flag] = $0 })).textFieldStyle(.roundedBorder).frame(width: 110)
                        case .choice(let list): Picker("", selection: Binding(get: { draft.values[d.flag] ?? list[0] }, set: { draft.values[d.flag] = $0 })) { ForEach(list, id: \.self) { Text($0).tag($0) } }.labelsHidden().frame(width: 110)
                        case .flag: Text(L10n.t("ai.studio.configs.flagOn")).font(.caption).foregroundColor(p.success)
                        }
                    } else if d.kind == .flag && d.defaultValue == "on" {
                        let on = draft.values[d.flag] != "off"
                        Text(on ? L10n.t("ai.studio.configs.defaultOn") : L10n.t("ai.studio.configs.disabled")).font(.caption).foregroundColor(on ? p.success : p.textSecondary)
                    } else { Text(L10n.t("ai.studio.configs.unset")).font(.caption).foregroundColor(p.textSecondary) }
                }
            }
            Text(L10n.t("ai.profile.extra")).font(.callout)
            TextEditor(text: $extra).font(.system(size: 12, design: .monospaced)).frame(height: 60).overlay(RoundedRectangle(cornerRadius: 6).stroke(p.border))
            Text(L10n.t("ai.profile.extraHint")).font(.caption).foregroundColor(p.textSecondary)
            HStack {
                Stepper(L10n.t("ai.profile.startTimeout") + ": \(draft.startTimeoutSeconds)", value: $draft.startTimeoutSeconds, in: 10...3600, step: 10)
                Stepper(L10n.t("ai.profile.stopTimeout") + ": \(draft.stopTimeoutSeconds)", value: $draft.stopTimeoutSeconds, in: 3...300, step: 5)
            }
            if let e = error { Text(verbatim: e).font(.callout).foregroundColor(p.error) }
            HStack { Spacer(); Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction); Button(L10n.t("common.save")) { save() }.keyboardShortcut(.defaultAction) }
        }
        .padding(18).frame(width: 620)
        .onAppear { extra = draft.extraArgs.joined(separator: "\n") }
    }

    private func defaultFor(_ d: AIParamDescriptor) -> String {
        switch d.kind { case .int(let lo, _): return d.flag == "-t" || d.flag == "-tb" ? "4" : String(lo); case .choice(let l): return l[0]; case .flag: return "on" }
    }

    private func save() {
        var c = draft
        c.extraArgs = extra.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // Проверка вместе с шаблоном запуска: дополнительные аргументы не должны менять управляемые параметры.
        var probe = AIModelProfile(id: "probe", name: "probe", host: "127.0.0.1")
        probe.extraArgs = c.extraArgs
        if let e = probe.validationError { error = e; return }
        if let e = studio.saveConfig(c) { error = e; return }
        dismiss()
    }
}

// MARK: - Runtime

struct AIRuntimesPane: View {
    @EnvironmentObject private var hub: AIStudioHub
    @ObservedObject var studio: AIStudioStore
    let runner: AdminRunner
    @ObservedObject var connection: ServerConnection
    @EnvironmentObject private var themes: ThemeStore
    @State private var found: [String] = []
    @State private var busy: String?
    @State private var devices: [String: [String]] = [:]
    @State private var message: String?
    @State private var showAdd = false

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.t("ai.studio.runtimes.title")).font(.headline)
                Spacer()
                Button { Task { await discover() } } label: { Label(L10n.t("ai.studio.runtimes.discover"), systemImage: "magnifyingglass") }.disabled(busy != nil || connection.state != .connected)
                Button { showAdd = true } label: { Label(L10n.t("ai.studio.runtimes.add"), systemImage: "plus") }
            }
            Text(L10n.t("ai.studio.runtimes.hint")).font(.caption).foregroundColor(p.textSecondary)
            if let m = message { Text(verbatim: m).font(.callout).foregroundColor(p.warning) }
            ForEach(found.filter { path in !studio.registry.runtimes.contains { $0.binaryPath == path } }, id: \.self) { path in
                HStack {
                    Image(systemName: "sparkle.magnifyingglass").foregroundColor(p.accent)
                    Text(verbatim: path).font(.system(size: 12, design: .monospaced))
                    Spacer()
                    Button(L10n.t("ai.studio.runtimes.addFound")) { add(path) }
                }.padding(8).background(p.accent.opacity(0.1)).clipShape(RoundedRectangle(cornerRadius: 8))
            }
            if studio.registry.runtimes.isEmpty && found.isEmpty { CardView { Text(L10n.t("ai.studio.runtimes.empty")).font(.callout).foregroundColor(p.textSecondary).frame(maxWidth: .infinity).padding(.vertical, 10) } }
            ForEach(studio.registry.runtimes) { r in
                CardView {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(verbatim: r.name).font(.system(size: 14, weight: .semibold))
                            Text(r.kind.title).font(.caption2).padding(.horizontal, 5).background(p.accent.opacity(0.2)).clipShape(Capsule())
                            Spacer()
                            if busy == r.id { ProgressView().controlSize(.small) }
                            Button(L10n.t("ai.studio.runtimes.check")) { Task { await detect(r) } }.disabled(busy != nil || connection.state != .connected)
                            Button(L10n.t("ai.profile.delete"), role: .destructive) { message = studio.removeRuntime(r.id) }
                        }
                        Text(verbatim: r.binaryPath).font(.system(size: 11, design: .monospaced)).foregroundColor(p.textSecondary).textSelection(.enabled)
                        HStack(spacing: 18) {
                            fact(L10n.t("ai.devices.version"), r.version?.split(separator: "\n").first.map(String.init))
                            fact(L10n.t("ai.studio.runtimes.checked"), r.detectedAt.map { Fmt.dateTime($0) })
                        }
                        if let e = r.lastError { Label(e, systemImage: "exclamationmark.triangle").font(.caption).foregroundColor(p.warning) }
                        if let d = devices[r.id], !d.isEmpty {
                            Text(L10n.t("ai.devices.llama")).font(.caption.weight(.semibold)).foregroundColor(p.textSecondary)
                            ForEach(d, id: \.self) { Text(verbatim: $0).font(.system(size: 11, design: .monospaced)).textSelection(.enabled) }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showAdd) { AddRuntimeSheet(studio: studio) }
    }

    private func fact(_ k: String, _ v: String?) -> some View {
        VStack(alignment: .leading, spacing: 1) { Text(k).font(.caption2).foregroundColor(p.textSecondary); Text(verbatim: v ?? Fmt.dash).font(.callout) }
    }

    private func discover() async {
        busy = "discover"; message = nil
        defer { busy = nil }
        let rt = LlamaCppRuntime()
        do {
            let r = try await runner.run(rt.discoverScript(extraDirectories: hub.settings.settings.runtimeSearchDirs + studio.registry.runtimes.map { ($0.binaryPath as NSString).deletingLastPathComponent }), timeout: 30)
            found = rt.parseDiscovery(r.stdout)
            if found.isEmpty { message = L10n.t("ai.studio.runtimes.noneFound") }
        } catch { message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
    }

    private func add(_ path: String) {
        let dir = (path as NSString).deletingLastPathComponent
        let r = AIRuntimeInstall(id: studio.newID("rt-"), serverID: studio.serverID, kind: .llamaCpp, name: "llama.cpp", binaryPath: path, cliPath: (dir.isEmpty ? "" : dir + "/") + "llama-cli")
        if let e = studio.saveRuntime(r) { message = e; return }
        Task { await detect(r) }
    }

    private func detect(_ r: AIRuntimeInstall) async {
        busy = r.id
        defer { busy = nil }
        let res = await AIRuntimes.runtime(for: r.kind).detect(r, runner: runner)
        _ = studio.saveRuntime(res.install)
        devices[r.id] = res.devices?.llamaDevices ?? []
    }
}

struct AddRuntimeSheet: View {
    @ObservedObject var studio: AIStudioStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = "llama.cpp"
    @State private var binary = ""
    @State private var cli = ""
    @State private var error: String?
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            sheetHeader(L10n.t("ai.studio.runtimes.add"))
            TextField(L10n.t("ai.profile.name"), text: $name).textFieldStyle(.roundedBorder)
            TextField(L10n.t("ai.profile.binary") + " (~/llama.cpp/build/bin/llama-server)", text: $binary).textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
                .onChange(of: binary) { v in if cli.isEmpty || cli.hasSuffix("llama-cli") { let d = (v as NSString).deletingLastPathComponent; cli = d.isEmpty ? "" : d + "/llama-cli" } }
            TextField(L10n.t("ai.profile.cli"), text: $cli).textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
            if let e = error { Text(verbatim: e).font(.callout).foregroundColor(themes.palette.error) }
            HStack { Spacer(); Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("common.save")) {
                    let r = AIRuntimeInstall(id: studio.newID("rt-"), serverID: studio.serverID, kind: .llamaCpp, name: name, binaryPath: binary, cliPath: cli)
                    if let e = studio.saveRuntime(r) { error = e } else { dismiss() }
                }.keyboardShortcut(.defaultAction).disabled(binary.isEmpty) }
        }.padding(18).frame(width: 560)
    }
}

// MARK: - Подключения (endpoint'ы)

struct AIEndpointsPane: View {
    @ObservedObject var studio: AIStudioStore
    @EnvironmentObject private var hub: AIStudioHub
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var manager: ConnectionManager
    @State private var editing: AIEndpoint?
    @State private var results: [String: String] = [:]
    @State private var message: String?

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.t("ai.studio.endpoints.title")).font(.headline)
                Spacer()
                Button { editing = AIEndpoint(id: studio.newID("ep-"), name: "", serverID: studio.serverID, kind: .openAICompatible, baseURL: "http://", access: .direct) } label: { Label(L10n.t("ai.studio.endpoints.add"), systemImage: "plus") }.buttonStyle(.clickingProminent)
            }
            Text(L10n.t("ai.studio.endpoints.hint")).font(.caption).foregroundColor(p.textSecondary)
            if let m = message { Text(verbatim: m).font(.callout).foregroundColor(p.warning) }
            if studio.registry.endpoints.isEmpty { CardView { Text(L10n.t("ai.studio.endpoints.empty")).font(.callout).foregroundColor(p.textSecondary).frame(maxWidth: .infinity).padding(.vertical, 10) } }
            ForEach(studio.registry.endpoints) { e in
                CardView {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(verbatim: e.name).font(.system(size: 14, weight: .semibold))
                            Text(e.kind.title).font(.caption2).padding(.horizontal, 5).background(p.accent.opacity(0.2)).clipShape(Capsule())
                            Text(e.access == .viaSSH ? L10n.t("ai.studio.endpoints.viaSSH") : L10n.t("ai.studio.endpoints.direct")).font(.caption2).foregroundColor(p.textSecondary)
                            if e.instanceID != nil { Text(L10n.t("ai.studio.endpoints.owned")).font(.caption2).foregroundColor(p.textSecondary) }
                            Spacer()
                            Button(L10n.t("ai.api.check")) { Task { await test(e) } }
                            if e.instanceID == nil {
                                Button(L10n.t("ai.studio.instances.edit")) { editing = e }
                                Button(L10n.t("ai.profile.delete"), role: .destructive) { message = studio.removeEndpoint(e.id); if message == nil { hub.deleteKey(e.id) } }
                            }
                        }
                        HStack(spacing: 6) { Text(verbatim: e.baseURL).font(.system(size: 11, design: .monospaced)).foregroundColor(p.textSecondary).textSelection(.enabled); CopyButton(text: e.baseURL) }
                        HStack(spacing: 14) {
                            Text(keyText(e)).font(.caption).foregroundColor(p.textSecondary)
                            if !e.cachedModels.isEmpty { Text(L10n.t("ai.studio.endpoints.models", e.cachedModels.joined(separator: ", "))).font(.caption).foregroundColor(p.textSecondary).lineLimit(1) }
                        }
                        if let r = results[e.id] { Text(verbatim: r).font(.caption).foregroundColor(r.hasPrefix("✓") ? p.success : p.warning) }
                    }
                }
            }
        }
        .sheet(item: $editing) { e in EndpointEditorSheet(studio: studio, hub: hub, draft: e) }
    }

    private func keyText(_ e: AIEndpoint) -> String {
        if e.access == .viaSSH { return e.remoteKeyFile.map { L10n.t("ai.studio.endpoints.keyFile", $0) } ?? L10n.t("ai.studio.endpoints.noKey") }
        return hub.hasKey(e.id) ? L10n.t("ai.studio.endpoints.keyKeychain") : L10n.t("ai.studio.endpoints.noKey")
    }

    private func test(_ e: AIEndpoint) async {
        guard let server = hub.serverProfiles.first(where: { $0.id == studio.serverID }) else { return }
        results[e.id] = L10n.t("ai.api.checking")
        switch await hub.loadModels(AIEndpointRef(server: server, endpoint: e)) {
        case .success(let list): results[e.id] = "✓ " + L10n.t("ai.studio.endpoints.ok", list.count)
        case .failure(let err): results[e.id] = err.errorDescription ?? ""
        }
    }
}

struct EndpointEditorSheet: View {
    @ObservedObject var studio: AIStudioStore
    let hub: AIStudioHub
    @State var draft: AIEndpoint
    @State private var key = ""
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        VStack(alignment: .leading, spacing: 10) {
            sheetHeader(L10n.t("ai.studio.endpoints.edit"))
            Form {
                TextField(L10n.t("ai.profile.name"), text: $draft.name)
                Picker(L10n.t("ai.studio.endpoints.kind"), selection: $draft.kind) { ForEach(AIEndpoint.Kind.allCases, id: \.self) { Text($0.title).tag($0) } }
                TextField(L10n.t("ai.studio.endpoints.url"), text: $draft.baseURL).font(.system(size: 12, design: .monospaced))
                Picker(L10n.t("ai.studio.endpoints.access"), selection: $draft.access) {
                    Text(L10n.t("ai.studio.endpoints.direct")).tag(AIEndpoint.Access.direct)
                    Text(L10n.t("ai.studio.endpoints.viaSSH")).tag(AIEndpoint.Access.viaSSH)
                }
                if draft.access == .direct {
                    SecureField(L10n.t("ai.studio.endpoints.key"), text: $key)
                    Text(hub.hasKey(draft.id) ? L10n.t("ai.studio.endpoints.keySaved") : L10n.t("ai.studio.endpoints.keyNone")).font(.caption).foregroundColor(p.textSecondary)
                } else {
                    TextField(L10n.t("ai.profile.keyFile"), text: Binding(get: { draft.remoteKeyFile ?? "" }, set: { draft.remoteKeyFile = $0.isEmpty ? nil : $0 }))
                }
            }
            Text(draft.access == .direct ? L10n.t("ai.studio.endpoints.directHint") : L10n.t("ai.studio.endpoints.sshHint")).font(.caption).foregroundColor(p.textSecondary).fixedSize(horizontal: false, vertical: true)
            if let e = error { Text(verbatim: e).font(.callout).foregroundColor(p.error) }
            HStack { Spacer(); Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction); Button(L10n.t("common.save")) { save() }.keyboardShortcut(.defaultAction) }
        }.padding(18).frame(width: 560)
    }

    private func save() {
        var e = draft
        if e.access == .direct { e.keyAccount = AIStudioHub.keyAccount(e.id); e.remoteKeyFile = nil } else { e.keyAccount = nil }
        if let m = studio.saveEndpoint(e) { error = m; return }
        if e.access == .direct, !key.isEmpty { do { try hub.setKey(key, endpointID: e.id) } catch { self.error = error.localizedDescription; return } }
        key = ""
        dismiss()
    }
}

// MARK: - Настройки

struct AIStudioSettingsTab: View {
    @ObservedObject var hub: AIStudioHub
    @ObservedObject var settings: AIStudioSettingsStore
    @ObservedObject var studio: AIStudioStore
    @State private var showPaths = false
    @State private var dirsText = ""
    @EnvironmentObject private var themes: ThemeStore
    @State private var confirmClear = false
    @State private var showLaunch = false

    private var p: Palette { themes.palette }

    private var runtimeCard: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.t("ai.studio.settings.runtime")).font(.headline)
                if studio.registry.runtimes.isEmpty { Text(L10n.t("ai.studio.runtimes.empty")).font(.callout).foregroundColor(p.textSecondary) }
                ForEach(studio.registry.runtimes) { r in
                    HStack(spacing: 8) {
                        Image(systemName: r.lastError == nil ? "checkmark.circle" : "exclamationmark.triangle").foregroundColor(r.lastError == nil ? p.success : p.warning)
                        Text(verbatim: r.name).font(.callout.weight(.semibold))
                        Text(verbatim: r.binaryPath).font(.system(size: 11, design: .monospaced)).foregroundColor(p.textSecondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                Text(L10n.t("ai.studio.settings.runtimeDirs")).font(.callout)
                TextEditor(text: $dirsText).font(.system(size: 12, design: .monospaced)).frame(height: 60).overlay(RoundedRectangle(cornerRadius: 6).stroke(p.border))
                    .onChange(of: dirsText) { v in settings.settings.runtimeSearchDirs = v.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
                Text(L10n.t("ai.studio.settings.runtimeDirs.hint")).font(.caption).foregroundColor(p.textSecondary)
                Divider()
                Text(L10n.t("ai.studio.settings.modelPaths")).font(.callout)
                ForEach(studio.registry.searchPaths, id: \.self) { Text(verbatim: $0).font(.system(size: 11, design: .monospaced)).foregroundColor(p.textSecondary) }
                if studio.registry.searchPaths.isEmpty { Text(L10n.t("ai.studio.models.noPaths")).font(.caption).foregroundColor(p.textSecondary) }
                Button(L10n.t("ai.studio.models.paths")) { showPaths = true }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { dirsText = settings.settings.runtimeSearchDirs.joined(separator: "\n") }
        .sheet(isPresented: $showPaths) { SearchPathsSheet(studio: studio) }
    }

    private var launchCard: some View {
        let rt = AIRuntimes.runtime(for: .llamaCpp)
        return CardView {
            VStack(alignment: .leading, spacing: 8) {
                // Список флагов длинный и нужен редко: по умолчанию свёрнут, в строке видно, сколько задано.
                Button { showLaunch.toggle() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: showLaunch ? "chevron.down" : "chevron.right").font(.caption).foregroundColor(p.textSecondary).frame(width: 12)
                        Text(L10n.t("ai.studio.settings.launch")).font(.headline)
                        Spacer()
                        if !settings.settings.defaultLaunchValues.isEmpty { Text(L10n.t("ai.studio.settings.launch.changed", settings.settings.defaultLaunchValues.count)).font(.caption).foregroundColor(p.textSecondary) }
                    }.contentShape(Rectangle())
                }.buttonStyle(.clickingPlain).textSelection(.disabled)
                if showLaunch {
                Text(L10n.t("ai.studio.settings.launch.hint")).font(.caption).foregroundColor(p.textSecondary)
                ForEach(rt.parameters) { d in
                    HStack {
                        Toggle(isOn: Binding(get: { d.kind == .flag && d.defaultValue == "on" ? settings.settings.defaultLaunchValues[d.flag] != "off" : settings.settings.defaultLaunchValues[d.flag] != nil }, set: { on in
                            if d.kind == .flag && d.defaultValue == "on" { settings.settings.defaultLaunchValues[d.flag] = on ? nil : "off" } else if on { settings.settings.defaultLaunchValues[d.flag] = d.defaultValue ?? (d.flag == "-t" || d.flag == "-tb" ? "4" : (d.kind.firstChoice ?? "1")) } else { settings.settings.defaultLaunchValues[d.flag] = nil }
                        })) { Text(verbatim: "\(d.flag) " + L10n.t(d.titleKey).replacingOccurrences(of: " (\(d.flag))", with: "")) }.toggleStyle(.checkbox).frame(width: 230, alignment: .leading)
                        if settings.settings.defaultLaunchValues[d.flag] != nil && !(d.kind == .flag && d.defaultValue == "on") {
                            switch d.kind {
                            case .int: TextField("", text: Binding(get: { settings.settings.defaultLaunchValues[d.flag] ?? "" }, set: { settings.settings.defaultLaunchValues[d.flag] = $0 })).textFieldStyle(.roundedBorder).frame(width: 110)
                            case .choice(let l): Picker("", selection: Binding(get: { settings.settings.defaultLaunchValues[d.flag] ?? l[0] }, set: { settings.settings.defaultLaunchValues[d.flag] = $0 })) { ForEach(l, id: \.self) { Text($0).tag($0) } }.labelsHidden().frame(width: 110)
                            case .flag: Text(L10n.t("ai.studio.configs.flagOn")).font(.caption).foregroundColor(p.success)
                            }
                        } else { Text(d.defaultValue.map { L10n.t("ai.studio.settings.schemaDefault", $0) } ?? L10n.t("ai.studio.configs.unset")).font(.caption).foregroundColor(p.textSecondary) }
                    }
                }
                Button(L10n.t("ai.profile.reset")) { settings.settings.defaultLaunchValues = [:] }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var instanceDefaultsCard: some View {
        CardView {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("ai.studio.settings.instanceDefaults")).font(.headline)
                HStack { Text(L10n.t("ai.profile.host")).frame(width: 200, alignment: .leading); TextField("", text: $settings.settings.defaultHost).textFieldStyle(.roundedBorder).frame(width: 220) }
                HStack { Text(L10n.t("ai.studio.settings.portStart")).frame(width: 200, alignment: .leading); TextField("", value: $settings.settings.defaultPortStart, format: .number.grouping(.never)).textFieldStyle(.roundedBorder).frame(width: 100) }
                HStack { Text(L10n.t("ai.profile.keyFile")).frame(width: 200, alignment: .leading); TextField("", text: $settings.settings.defaultKeyFile).textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced)) }
                Text(L10n.t("ai.profile.keyHint")).font(.caption).foregroundColor(p.textSecondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var keysCard: some View {
        CardView {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("ai.studio.settings.keys")).font(.headline)
                Text(L10n.t("ai.studio.settings.keys.hint")).font(.caption).foregroundColor(p.textSecondary)
                let direct = hub.endpoints().filter { $0.endpoint.access == .direct }
                if direct.isEmpty { Text(L10n.t("ai.studio.settings.keys.none")).font(.callout).foregroundColor(p.textSecondary) }
                ForEach(direct) { ref in
                    HStack {
                        Text(verbatim: ref.endpoint.name).font(.callout.weight(.semibold))
                        Text(hub.hasKey(ref.endpoint.id) ? L10n.t("ai.studio.endpoints.keyKeychain") : L10n.t("ai.studio.endpoints.noKey")).font(.caption).foregroundColor(p.textSecondary)
                        Spacer()
                        if hub.hasKey(ref.endpoint.id) { Button(L10n.t("ai.studio.settings.keys.delete"), role: .destructive) { hub.deleteKey(ref.endpoint.id) } }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            runtimeCard
            launchCard
            instanceDefaultsCard
            keysCard
            CardView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L10n.t("ai.studio.settings.chat")).font(.headline)
                    Picker(L10n.t("ai.studio.settings.enter"), selection: $settings.settings.enterSends) {
                        Text(L10n.t("ai.studio.settings.enterSends")).tag(true)
                        Text(L10n.t("ai.studio.settings.enterNewline")).tag(false)
                    }.pickerStyle(.radioGroup)
                    Text(L10n.t("ai.chat.systemPrompt") + " (" + L10n.t("ai.studio.settings.forNew") + ")").font(.callout)
                    TextEditor(text: $settings.settings.defaultSystemPrompt).font(.system(size: 12)).frame(height: 70).overlay(RoundedRectangle(cornerRadius: 6).stroke(p.border))
                    HStack {
                        Toggle(L10n.t("ai.chat.temperature"), isOn: Binding(get: { settings.settings.defaultParams.temperature != nil }, set: { settings.settings.defaultParams.temperature = $0 ? 0.7 : nil })).toggleStyle(.checkbox)
                        if let t = settings.settings.defaultParams.temperature { Slider(value: Binding(get: { t }, set: { settings.settings.defaultParams.temperature = ($0 * 20).rounded() / 20 }), in: 0...2).frame(width: 160); Text(verbatim: String(format: "%.2f", t)).font(.caption.monospacedDigit()) }
                    }
                    HStack {
                        Toggle("top_p", isOn: Binding(get: { settings.settings.defaultParams.topP != nil }, set: { settings.settings.defaultParams.topP = $0 ? 0.95 : nil })).toggleStyle(.checkbox)
                        if let t = settings.settings.defaultParams.topP { Slider(value: Binding(get: { t }, set: { settings.settings.defaultParams.topP = ($0 * 20).rounded() / 20 }), in: 0...1).frame(width: 160); Text(verbatim: String(format: "%.2f", t)).font(.caption.monospacedDigit()) }
                    }
                    HStack {
                        Toggle(L10n.t("ai.chat.maxTokens"), isOn: Binding(get: { settings.settings.defaultParams.maxTokens != nil }, set: { settings.settings.defaultParams.maxTokens = $0 ? 1024 : nil })).toggleStyle(.checkbox)
                        if let m = settings.settings.defaultParams.maxTokens { Stepper(value: Binding(get: { m }, set: { settings.settings.defaultParams.maxTokens = $0 }), in: 16...131072, step: 64) { Text(verbatim: "\(m)").monospacedDigit() } }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            CardView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L10n.t("ai.studio.settings.history")).font(.headline)
                    Picker(L10n.t("ai.studio.settings.retention"), selection: $settings.settings.historyRetentionDays) {
                        Text(L10n.t("ai.studio.settings.forever")).tag(0); Text(L10n.t("ai.studio.settings.days", 30)).tag(30); Text(L10n.t("ai.studio.settings.days", 90)).tag(90); Text(L10n.t("ai.studio.settings.days", 365)).tag(365)
                    }.frame(width: 320)
                    Text(L10n.t("ai.studio.settings.historyHint")).font(.caption).foregroundColor(p.textSecondary)
                    Button(role: .destructive) { confirmClear = true } label: { Label(L10n.t("ai.studio.settings.clear"), systemImage: "trash") }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            CardView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L10n.t("ai.studio.settings.monitoring")).font(.headline)
                    Picker(L10n.t("ai.studio.settings.interval"), selection: $settings.settings.refreshInterval) {
                        ForEach(AIStudioSettings.intervals, id: \.self) { Text(verbatim: "\(Int($0)) \(L10n.t("unit.sec"))").tag($0) }
                    }.frame(width: 260)
                    Picker(L10n.t("ai.studio.settings.monitorInterval"), selection: $settings.settings.monitorInterval) {
                        ForEach(AIStudioSettings.intervals, id: \.self) { Text(verbatim: "\(Int($0)) \(L10n.t("unit.sec"))").tag($0) }
                    }.frame(width: 260)
                    Text(L10n.t("ai.studio.settings.intervalHint")).font(.caption).foregroundColor(p.textSecondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(L10n.t("ai.studio.settings.where")).font(.caption).foregroundColor(p.textSecondary)
        }
        .confirmationDialog(L10n.t("ai.studio.settings.clearConfirm"), isPresented: $confirmClear, titleVisibility: .visible) {
            Button(L10n.t("ai.studio.settings.clear"), role: .destructive) { for c in hub.chat.conversations { hub.chat.delete(c.id) } }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        } message: { Text(L10n.t("ai.studio.settings.clearMessage")) }
    }
}

// MARK: - Инструменты (каталог команд и журнал)

/// Каталог системных команд и журнал выбранного экземпляра. Используют проверенные экраны; профиль для них собирается из экземпляра.
struct AIToolsHost: View {
    @ObservedObject var studio: AIStudioStore
    @ObservedObject var legacy: AIStore
    @ObservedObject var connection: ServerConnection
    @EnvironmentObject private var themes: ThemeStore
    @State private var instanceID = ""
    @State private var pane = "commands"
    @State private var error: String?

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Picker(L10n.t("ai.studio.diag.instance"), selection: $instanceID) { ForEach(studio.registry.instances) { Text(verbatim: $0.name).tag($0.id) } }.frame(width: 280).disabled(studio.registry.instances.isEmpty)
                Picker("", selection: $pane) { Text(L10n.t("ai.tab.diagnostics")).tag("commands"); Text(L10n.t("ai.tab.logs")).tag("logs") }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            if let e = error { Text(verbatim: e).font(.callout).foregroundColor(p.error) }
            if studio.registry.instances.isEmpty {
                Text(L10n.t("ai.studio.diag.emptyHint")).font(.callout).foregroundColor(p.textSecondary)
            } else if pane == "logs" { AILogsTab(store: legacy) } else { AIDiagnosticsTab(store: legacy, connection: connection) }
        }
        .onAppear {
            if instanceID.isEmpty || studio.instance(instanceID) == nil { instanceID = studio.registry.instances.first?.id ?? "" }
            bridge()
        }
        .onChange(of: instanceID) { _ in bridge() }
    }

    private func bridge() {
        error = nil
        guard !instanceID.isEmpty else { return }
        do {
            let spec = try studio.launchSpec(for: instanceID)
            if let e = legacy.saveProfile(spec.process) { error = e; return }
            legacy.selectedID = instanceID
        } catch { self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
    }
}

extension AIParamDescriptor.Kind {
    var firstChoice: String? { if case .choice(let l) = self { return l.first }; return nil }
}
