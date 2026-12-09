import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Выбирает, что показать на экране «Обзор»: подсказку, состояние подключения или Dashboard.
struct DashboardRoute: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var manager: ConnectionManager

    var body: some View {
        if let id = app.selectedServerID, let conn = manager.connection(for: id),
           let service = manager.monitoring(for: id), let agent = manager.agent(for: id) {
            Content(connection: conn, service: service, agent: agent)
        } else {
            EmptyStateView(systemImage: AppSection.dashboard.systemImage,
                           title: L10n.t("placeholder.noServer"), message: L10n.t("placeholder.noServer.hint"))
        }
    }

    private struct Content: View {
        @ObservedObject var connection: ServerConnection
        let service: MonitoringService
        let agent: AgentManager

        var body: some View {
            if connection.state == .connected || service.snapshot != nil {
                DashboardView(connection: connection, service: service, agent: agent)
            } else {
                DisconnectedStateView(connection: connection, section: .dashboard)
            }
        }
    }
}

struct DashboardView: View {
    @ObservedObject var connection: ServerConnection
    @ObservedObject var service: MonitoringService
    @ObservedObject var agent: AgentManager

    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var dashboard: DashboardStore

    @State private var showCustomize = false
    @State private var showAgent = false
    @State private var busy = false
    @State private var banner: Banner?

    struct Banner: Equatable { var text: String; var isError: Bool }

    var body: some View {
        let p = themes.palette
        VStack(spacing: 0) {
            if case .unsupported(let os) = service.phase {
                EmptyStateView(systemImage: "exclamationmark.triangle",
                               title: L10n.t("dashboard.unsupported.title"),
                               message: L10n.t("dashboard.unsupported.message", os))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        toolbar(p)
                        HeaderCard(connection: connection, service: service, agent: agent, openAgent: { showAgent = true })
                        if service.snapshot == nil {
                            collecting(p)
                        } else {
                            CardGridLayout {
                                ForEach(dashboard.visibleCards) { card in
                                    cardView(card)
                                        .layoutValue(key: CardSpan.self, value: dashboard.isWide(card) ? 2 : 1)
                                        .onDrag { NSItemProvider(object: card.rawValue as NSString) }
                                        .onDrop(of: [.plainText], delegate: CardDropDelegate(target: card, store: dashboard))
                                }
                            }
                        }
                    }
                    .padding(20)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let b = banner {
                Text(b.text)
                    .font(.callout)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(b.isError ? p.error : p.success)
                    .foregroundColor(p.background)
                    .clipShape(Capsule())
                    .padding(.bottom, 16)
                    .transition(.opacity)
            }
        }
        .sheet(isPresented: $showAgent) {
            AgentPanelView(agent: agent, serverName: connection.profile.name).environmentObject(themes)
        }
        .onAppear { service.start(interval: dashboard.interval) }
        .onDisappear { service.stop() }
        .onChange(of: dashboard.interval) { service.setInterval($0) }
    }

    @ViewBuilder
    private func cardView(_ card: DashboardCard) -> some View {
        switch card {
        case .cpu: CPUCardView(service: service)
        case .memory: MemoryCardView(service: service)
        case .gpu: GPUCardView(service: service)
        case .disks: DisksCardView(service: service)
        case .network: NetworkCardView(service: service)
        case .temperature: TemperatureCardView(service: service)
        case .processes: ProcessesCardView(service: service)
        }
    }

    private func collecting(_ p: Palette) -> some View {
        VStack(spacing: 10) {
            if case .failed(let message) = service.phase {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundColor(p.warning)
                Text(L10n.t("dashboard.error.title")).font(.headline)
                Text(message).foregroundColor(p.textSecondary).multilineTextAlignment(.center)
            } else {
                ProgressView()
                Text(L10n.t("dashboard.collecting")).foregroundColor(p.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 220)
    }

    private var isAgentSource: Bool { if case .agent = service.dataSource { return true } else { return false } }

    // MARK: Панель действий

    private func toolbar(_ p: Palette) -> some View {
        HStack(spacing: 10) {
            Text(L10n.t("section.dashboard")).font(.title2.weight(.bold))
            Spacer()

            if busy { ProgressView().controlSize(.small) }

            Picker(L10n.t("dashboard.interval"), selection: Binding(
                get: { dashboard.interval }, set: { dashboard.setInterval($0) })) {
                ForEach(MonitoringService.intervals, id: \.self) { Text(verbatim: "\(Int($0)) \(L10n.t("unit.sec"))").tag($0) }
            }
            .frame(width: 150)
            .disabled(isAgentSource)
            .help(isAgentSource ? L10n.t("dashboard.interval.agentHelp") : L10n.t("dashboard.interval.help"))

            Menu {
                Button(L10n.t("dashboard.report.briefCopy")) { copy(.brief) }
                Button(L10n.t("dashboard.report.fullCopy")) { copy(.full) }
                Divider()
                Menu(L10n.t("dashboard.report.save")) {
                    Button(L10n.t("dashboard.report.saveBriefTXT")) { save(.brief, json: false) }
                    Button(L10n.t("dashboard.report.saveFullTXT")) { save(.full, json: false) }
                    Button(L10n.t("dashboard.report.saveFullJSON")) { save(.full, json: true) }
                    Button(L10n.t("dashboard.report.saveBriefJSON")) { save(.brief, json: true) }
                }
            } label: {
                Label(L10n.t("dashboard.report.copy"), systemImage: "doc.on.clipboard")
            } primaryAction: { copy(.full) }
            .disabled(busy || connection.state != .connected)
            .help(L10n.t("dashboard.report.help"))

            Button { showAgent = true } label: {
                Image(systemName: "antenna.radiowaves.left.and.right")
            }
            .help(L10n.t("agent.open"))

            PowerControls(connection: connection)

            Button { showCustomize.toggle() } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .help(L10n.t("dashboard.customize"))
            .popover(isPresented: $showCustomize) { CustomizePopover().environmentObject(dashboard).environmentObject(themes) }
        }
    }

    // MARK: Отчёт

    private func report(_ detail: ReportDetail) async throws -> ServerReport {
        let (info, snap) = try await service.collectForReport()
        return ReportBuilder.make(profile: connection.profile, info: info, snapshot: snap, detail: detail)
    }

    private func copy(_ detail: ReportDetail) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let r = try await report(detail)
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(ReportBuilder.text(r), forType: .string)
                show(L10n.t("dashboard.report.copied"), error: false)
            } catch {
                show((error as? LocalizedError)?.errorDescription ?? error.localizedDescription, error: true)
            }
        }
    }

    private func save(_ detail: ReportDetail, json: Bool) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let r = try await report(detail)
                let panel = NSSavePanel()
                panel.allowedContentTypes = [json ? .json : .plainText]
                let stamp = ISO8601DateFormatter().string(from: r.generatedAt).replacingOccurrences(of: ":", with: "-")
                panel.nameFieldStringValue = "nexus-\(r.server.name)-\(stamp).\(json ? "json" : "txt")"
                guard panel.runModal() == .OK, let url = panel.url else { return }
                let data = json ? try ReportBuilder.json(r) : Data(ReportBuilder.text(r).utf8)
                try data.write(to: url, options: .atomic)
                show(L10n.t("dashboard.report.saved"), error: false)
            } catch {
                show((error as? LocalizedError)?.errorDescription ?? error.localizedDescription, error: true)
            }
        }
    }

    private func show(_ text: String, error: Bool) {
        withAnimation { banner = Banner(text: text, isError: error) }
        Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            withAnimation { if banner?.text == text { banner = nil } }
        }
    }
}

// MARK: - Перетаскивание карточек

private struct CardDropDelegate: DropDelegate {
    let target: DashboardCard
    let store: DashboardStore

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [.plainText]).first else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let raw = object as? String, let card = DashboardCard(rawValue: raw) else { return }
            Task { @MainActor in store.move(card, before: target) }
        }
        return true
    }
}

// MARK: - Шапка

private struct HeaderCard: View {
    @ObservedObject var connection: ServerConnection
    @ObservedObject var service: MonitoringService
    @ObservedObject var agent: AgentManager
    let openAgent: () -> Void
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        let info = service.info
        CardView {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    StatusDot(color: p.color(for: connection.state))
                    Text(connection.profile.name).font(.title3.weight(.semibold))
                    Text(connection.state.title).font(.caption).foregroundColor(p.color(for: connection.state))
                    Spacer()
                    HStack(spacing: 4) {
                        if service.isStale {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(p.warning)
                            Text(L10n.t("dashboard.stale")).foregroundColor(p.warning)
                        }
                        Text(verbatim: "\(L10n.t("dashboard.updated")): \(Fmt.time(service.lastUpdate))")
                            .foregroundColor(p.textSecondary)
                    }
                    .font(.caption)
                }
                if let e = service.lastError, service.isStale {
                    Text(e).font(.caption).foregroundColor(p.error)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), alignment: .leading)], alignment: .leading, spacing: 6) {
                    item(L10n.t("dashboard.info.os"), info?.distribution ?? info?.os)
                    item(L10n.t("dashboard.info.kernel"), info?.kernel)
                    item(L10n.t("dashboard.info.arch"), info?.architecture)
                    item(L10n.t("dashboard.info.address"), info?.addresses.isEmpty == false
                         ? info!.addresses.prefix(2).joined(separator: ", ") : connection.profile.host)
                    item(L10n.t("dashboard.info.uptime"), Fmt.duration(service.snapshot?.uptime))
                    item(L10n.t("dashboard.info.ssh"), connection.state.title)
                    Button(action: openAgent) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(L10n.t("dashboard.info.agent")).font(.caption).foregroundColor(p.textSecondary)
                            Text(verbatim: agentText).font(.callout).lineLimit(1)
                            Image(systemName: "chevron.right").font(.caption2).foregroundColor(p.textSecondary)
                        }
                    }
                    .buttonStyle(.plain).textSelection(.disabled)
                    .help(L10n.t("agent.open"))
                    item(L10n.t("dashboard.info.source"), sourceText)
                    item(L10n.t("dashboard.info.latency"),
                         connection.latencyMs.map { "\($0) \(L10n.t("unit.ms"))" } ?? Fmt.dash)
                }
            }
        }
    }

    private var agentText: String {
        switch agent.state {
        case .running(let v), .stopped(let v): return "\(agent.state.title) · v\(v)"
        default: return agent.state.title
        }
    }

    private var sourceText: String {
        switch service.dataSource {
        case .agent: return L10n.t("dashboard.source.agent")
        case .ssh: return L10n.t("dashboard.source.ssh")
        }
    }

    private func item(_ title: String, _ value: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).font(.caption).foregroundColor(themes.palette.textSecondary)
            Text(verbatim: value ?? Fmt.dash).font(.callout).lineLimit(1).truncationMode(.middle)
        }
    }
}

// MARK: - Настройка карточек

private struct CustomizePopover: View {
    @EnvironmentObject private var dashboard: DashboardStore
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("dashboard.customize")).font(.headline)
            ForEach(dashboard.settings.order) { card in
                HStack(spacing: 8) {
                    Toggle("", isOn: Binding(get: { !dashboard.isHidden(card) },
                                             set: { dashboard.setHidden(card, !$0) }))
                        .labelsHidden()
                    Label(card.title, systemImage: card.systemImage)
                    Spacer()
                    Toggle(L10n.t("dashboard.customize.wide"), isOn: Binding(
                        get: { dashboard.isWide(card) }, set: { dashboard.setWide(card, $0) }))
                        .toggleStyle(.checkbox).font(.caption)
                    Button { dashboard.move(card, by: -1) } label: { Image(systemName: "chevron.up") }
                        .disabled(dashboard.settings.order.first == card)
                    Button { dashboard.move(card, by: 1) } label: { Image(systemName: "chevron.down") }
                        .disabled(dashboard.settings.order.last == card)
                }
            }
            Divider()
            HStack {
                Text(L10n.t("dashboard.customize.hint")).font(.caption).foregroundColor(p.textSecondary)
                Spacer()
                Button(L10n.t("dashboard.customize.reset")) { dashboard.resetLayout() }
            }
        }
        .padding(16)
        .frame(width: 420)
        .background(p.card)
        .foregroundColor(p.text)
    }
}
