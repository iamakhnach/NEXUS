import SwiftUI

struct AIStudioRoute: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var manager: ConnectionManager
    @EnvironmentObject private var workspace: AdminWorkspace
    @EnvironmentObject private var hub: AIStudioHub

    var body: some View {
        if let id = app.selectedServerID, let conn = manager.connection(for: id) {
            AIStudioScreen(connection: conn, bundle: workspace.bundle(for: conn)).id(conn.id)
        } else {
            EmptyStateView(systemImage: AppSection.ai.systemImage, title: L10n.t("placeholder.noServer"), message: L10n.t("placeholder.noServer.hint"))
        }
    }
}

enum StudioTab: String, CaseIterable, Identifiable {
    case chat, models, instances, diagnostics, settings
    var id: String { rawValue }
    var title: String { L10n.t("ai.studio.tab.\(rawValue)") }
    var icon: String {
        switch self {
        case .chat: return "bubble.left.and.bubble.right"
        case .models: return "shippingbox"
        case .instances: return "play.rectangle.on.rectangle"
        case .diagnostics: return "waveform.path.ecg"
        case .settings: return "gearshape"
        }
    }
}

/// AI Studio: чат, каталог моделей, экземпляры, диагностика и настройки. NEXUS управляет инфраструктурой ИИ, а не одной моделью.
struct AIStudioScreen: View {
    @ObservedObject var connection: ServerConnection
    let bundle: AdminBundle
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var hub: AIStudioHub
    @Environment(\.openWindow) private var openWindow
    @AppStorage("aiStudio.tab") private var tabRaw = StudioTab.chat.rawValue
    @State private var editorArtifact: String?
    @State private var showInstanceEditor = false

    private var tab: StudioTab { StudioTab(rawValue: tabRaw) ?? .chat }
    private var p: Palette { themes.palette }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "brain.head.profile").foregroundColor(p.accent)
                Text(L10n.t("ai.studio.title")).font(.headline)
                Picker("", selection: Binding(get: { tab }, set: { tabRaw = $0.rawValue })) {
                    ForEach(StudioTab.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().frame(minWidth: 420, maxWidth: 620)
                Spacer()
                HStack(spacing: 5) {
                    StatusDot(color: connection.state == .connected ? p.success : p.warning)
                    Text(verbatim: connection.profile.name).font(.caption).foregroundColor(p.textSecondary)
                }
                Button { openWindow(id: "ai-chat") } label: { Label(L10n.t("ai.studio.chatWindow"), systemImage: "macwindow.badge.plus") }.help(L10n.t("ai.studio.chatWindow.help"))
            }
            .padding(.horizontal, 14).padding(.vertical, 9).background(p.backgroundSecondary)
            Rectangle().fill(p.border).frame(height: 1)
            if tab != .chat && tab != .settings && connection.state != .connected {
                Label(L10n.t("ai.studio.offline"), systemImage: "wifi.exclamationmark").font(.caption).foregroundColor(p.warning)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 5).background(p.warning.opacity(0.12))
            }
            content
        }
        .background(p.background)
        .privilegePrompt(bundle.executor)
        .onAppear { bundle.instances.startPolling(interval: hub.settings.settings.refreshInterval) }
        .onDisappear { bundle.instances.stopPolling() }
        .onChange(of: hub.settings.settings.refreshInterval) { v in bundle.instances.startPolling(interval: v) }
    }

    @ViewBuilder private var content: some View {
        switch tab {
        case .chat: AIChatView(hub: hub)
        case .models:
            ScrollView { AIModelsTab(studio: bundle.studio, runner: bundle.runner, connection: connection, createInstance: { id in editorArtifact = id; tabRaw = StudioTab.instances.rawValue; showInstanceEditor = true }).padding(16) }
        case .instances:
            ScrollView { AIInstancesTab(studio: bundle.studio, controller: bundle.instances, runner: bundle.runner, connection: connection, editorArtifact: $editorArtifact, showEditor: $showInstanceEditor).padding(16) }
        case .diagnostics:
            AIDiagnosticsScreen(monitor: bundle.monitor, studio: bundle.studio, controller: bundle.instances, legacy: bundle.ai, launches: bundle.launches, telemetry: bundle.telemetry, alerts: bundle.alerts, connection: connection)
        case .settings:
            ScrollView { AIStudioSettingsTab(hub: hub, settings: hub.settings, studio: bundle.studio).padding(16) }
        }
    }
}

// MARK: - Каталог моделей

struct AIModelsTab: View {
    @ObservedObject var studio: AIStudioStore
    let runner: AdminRunner
    @ObservedObject var connection: ServerConnection
    let createInstance: (String) -> Void
    @EnvironmentObject private var themes: ThemeStore
    @State private var scanning = false
    @State private var message: String?
    @State private var problems: [String] = []
    @State private var showPaths = false
    @State private var showAdd = false

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L10n.t("ai.studio.models.title")).font(.headline)
                Spacer()
                Button { showPaths = true } label: { Label(L10n.t("ai.studio.models.paths"), systemImage: "folder.badge.gearshape") }
                Button { showAdd = true } label: { Label(L10n.t("ai.studio.models.add"), systemImage: "plus") }
                Button { Task { await scan() } } label: { Label(L10n.t("ai.studio.models.refresh"), systemImage: "arrow.clockwise") }.buttonStyle(.borderedProminent)
                    .disabled(scanning || connection.state != .connected)
            }
            Text(L10n.t("ai.studio.models.hint", connection.profile.name)).font(.caption).foregroundColor(p.textSecondary)
            if scanning { HStack(spacing: 8) { ProgressView().controlSize(.small); Text(L10n.t("ai.studio.models.scanning")).font(.callout).foregroundColor(p.textSecondary) } }
            if let m = message { Text(verbatim: m).font(.callout).foregroundColor(p.warning) }
            ForEach(problems, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").font(.caption).foregroundColor(p.warning) }
            if studio.registry.artifacts.isEmpty {
                CardView {
                    VStack(spacing: 6) {
                        Image(systemName: "shippingbox").font(.system(size: 28)).foregroundColor(p.textSecondary)
                        Text(L10n.t("ai.studio.models.empty")).font(.callout).foregroundColor(p.textSecondary).multilineTextAlignment(.center)
                    }.frame(maxWidth: .infinity).padding(.vertical, 12)
                }
            } else {
                ForEach(studio.registry.artifacts) { a in card(a) }
            }
        }
        .sheet(isPresented: $showPaths) { SearchPathsSheet(studio: studio) }
        .sheet(isPresented: $showAdd) { AddModelSheet(studio: studio, runner: runner, connection: connection) }
    }

    private func card(_ a: AIModelArtifact) -> some View {
        let used = studio.instances(using: a.id)
        return CardView {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: a.name).font(.system(size: 14, weight: .semibold))
                    Text(a.format.title).font(.caption2).padding(.horizontal, 5).padding(.vertical, 1).background(p.accent.opacity(0.2)).clipShape(Capsule())
                    if a.source == .manual { Text(L10n.t("ai.studio.models.manual")).font(.caption2).foregroundColor(p.textSecondary) }
                    if a.missing { Label(L10n.t("ai.studio.models.missing"), systemImage: "questionmark.folder").font(.caption).foregroundColor(p.warning) }
                    Spacer()
                    Button { createInstance(a.id) } label: { Label(L10n.t("ai.studio.instances.create"), systemImage: "play.rectangle") }.disabled(a.missing)
                    Menu {
                        Button(L10n.t("ai.studio.models.reread")) { Task { await reread(a) } }
                        Button(L10n.t("ai.studio.models.remove"), role: .destructive) { if let e = studio.removeArtifact(a.id) { message = e } }
                    } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
                }
                HStack(spacing: 18) {
                    fact(L10n.t("ai.studio.models.size"), a.sizeBytes.map { Fmt.bytes($0) })
                    fact(L10n.t("ai.studio.models.arch"), a.metadata?.architecture)
                    fact(L10n.t("ai.studio.models.quant"), a.metadata?.quantization)
                    fact(L10n.t("ai.studio.models.params"), a.metadata?.sizeLabel)
                    fact(L10n.t("ai.studio.models.ctx"), a.metadata?.contextLength.map { String($0) })
                    fact(L10n.t("ai.studio.models.modified"), a.modifiedAt.map { Fmt.dateTime($0) })
                }
                Text(verbatim: a.path).font(.system(size: 11, design: .monospaced)).foregroundColor(p.textSecondary).textSelection(.enabled).lineLimit(2)
                if let e = a.metadataError { Label(L10n.t("ai.studio.models.metaError", e), systemImage: "exclamationmark.triangle").font(.caption).foregroundColor(p.warning) }
                if !used.isEmpty { Text(L10n.t("ai.studio.models.usedBy", used.map(\.name).joined(separator: ", "))).font(.caption).foregroundColor(p.textSecondary) }
            }
        }
    }

    private func fact(_ k: String, _ v: String?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(.caption2).foregroundColor(p.textSecondary)
            Text(verbatim: v ?? Fmt.dash).font(.callout)
        }
    }

    private func scan() async {
        message = nil; problems = []
        let roots = studio.registry.searchPaths
        guard !roots.isEmpty else { message = L10n.t("ai.studio.models.noPaths"); return }
        scanning = true
        defer { scanning = false }
        do {
            let res = try await AIModelCatalog.scan(roots: roots, serverID: studio.serverID, runner: runner)
            studio.mergeDiscovered(res.artifacts, scannedRoots: roots)
            problems = res.rootProblems
            if res.truncated { message = L10n.t("ai.studio.models.truncated", AIModelCatalog.maxFiles) }
            if res.skipped > 0 { problems.append(L10n.t("ai.studio.models.skipped", res.skipped)) }
        } catch { message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
    }

    private func reread(_ a: AIModelArtifact) async {
        do { var n = try await AIModelCatalog.inspect(path: a.path, serverID: studio.serverID, runner: runner); n.source = a.source; studio.updateArtifact(n) }
        catch { message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
    }
}

struct SearchPathsSheet: View {
    @ObservedObject var studio: AIStudioStore
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("ai.studio.models.paths")).font(.headline)
            Text(L10n.t("ai.studio.models.paths.hint")).font(.caption).foregroundColor(themes.palette.textSecondary)
            TextEditor(text: $text).font(.system(size: 12, design: .monospaced)).frame(height: 130).overlay(RoundedRectangle(cornerRadius: 6).stroke(themes.palette.border))
            HStack { Spacer(); Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction); Button(L10n.t("common.save")) { studio.setSearchPaths(text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }); dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(18).frame(width: 520).onAppear { text = studio.registry.searchPaths.joined(separator: "\n") }
    }
}

struct AddModelSheet: View {
    @ObservedObject var studio: AIStudioStore
    let runner: AdminRunner
    @ObservedObject var connection: ServerConnection
    @Environment(\.dismiss) private var dismiss
    @State private var path = ""
    @State private var error: String?
    @State private var busy = false
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("ai.studio.models.add")).font(.headline)
            Text(L10n.t("ai.studio.models.add.hint")).font(.caption).foregroundColor(themes.palette.textSecondary)
            TextField("~/Models/model.gguf", text: $path).textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
            if let e = error { Text(verbatim: e).font(.callout).foregroundColor(themes.palette.error) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("ai.studio.models.addButton")) { Task { await add() } }.keyboardShortcut(.defaultAction).disabled(busy || path.isEmpty)
            }
        }.padding(18).frame(width: 520)
    }

    private func add() async {
        error = nil
        let pth = path.trimmingCharacters(in: .whitespaces)
        if let e = studio.addManualArtifact(path: pth) { error = e; return }
        // Если сервер доступен, сразу читаем размер и метаданные; недоступен — модель остаётся в каталоге без них.
        if connection.state == .connected {
            busy = true
            defer { busy = false }
            do { var a = try await AIModelCatalog.inspect(path: pth, serverID: studio.serverID, runner: runner); a.source = .manual; studio.updateArtifact(a) }
            catch { studio.removeArtifact(AIModelArtifact.makeID(pth)); self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription; return }
        }
        dismiss()
    }
}
