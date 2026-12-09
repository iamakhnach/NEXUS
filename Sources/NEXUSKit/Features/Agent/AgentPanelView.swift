import SwiftUI

/// Окно управления агентом мониторинга на сервере.
struct AgentPanelView: View {
    @ObservedObject var agent: AgentManager
    let serverName: String

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themes: ThemeStore

    @State private var confirmInstall = false
    @State private var confirmUninstall = false
    @State private var draft = AgentConfig.default

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(L10n.t("agent.title"), systemImage: "antenna.radiowaves.left.and.right").font(.title3.weight(.semibold))
                Spacer()
                Button(L10n.t("common.close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(L10n.t("agent.subtitle", serverName)).font(.callout).foregroundColor(p.textSecondary)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    statusCard
                    if agent.status != nil { storageCard }
                    if let e = agent.lastError {
                        Label(e, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundColor(p.error)
                    }
                    if let n = agent.note {
                        Label(n, systemImage: "info.circle").font(.callout).foregroundColor(p.warning)
                    }
                    Text(L10n.t("agent.explain")).font(.caption).foregroundColor(p.textSecondary)
                }
            }
        }
        .padding(20)
        .frame(width: 560, height: 640)
        .background(p.background)
        .foregroundColor(p.text)
        .onAppear { syncDraft(); if agent.needsCheck { Task { await agent.refresh() } } }
        .onChange(of: agent.status) { _ in syncDraft() }
        .confirmationDialog(
            agent.installedVersion == nil ? L10n.t("agent.install.title") : L10n.t("agent.update.title"),
            isPresented: $confirmInstall, titleVisibility: .visible
        ) {
            Button(agent.installedVersion == nil ? L10n.t("agent.install") : L10n.t("agent.update")) {
                Task { await agent.install() }
            }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.t("agent.install.message", agent.release?.version ?? "?", agent.installer.directory))
        }
        .confirmationDialog(L10n.t("agent.uninstall.title"), isPresented: $confirmUninstall, titleVisibility: .visible) {
            Button(L10n.t("agent.uninstall.keep")) { Task { await agent.uninstall(purge: false) } }
            Button(L10n.t("agent.uninstall.purge"), role: .destructive) { Task { await agent.uninstall(purge: true) } }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        } message: { Text(L10n.t("agent.uninstall.message")) }
    }

    // MARK: Состояние и действия

    private var statusCard: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    StatusDot(color: stateColor)
                    Text(agent.state.title).font(.headline)
                    if let v = agent.installedVersion { Text(verbatim: "v\(v)").foregroundColor(p.textSecondary) }
                    if agent.updateAvailable, let r = agent.release {
                        Text(L10n.t("agent.updateAvailable", r.version))
                            .font(.caption).padding(.horizontal, 7).padding(.vertical, 2)
                            .background(p.warning.opacity(0.25)).clipShape(Capsule())
                    }
                    Spacer()
                    if agent.isBusy { ProgressView().controlSize(.small) }
                }
                if let step = agent.step {
                    Text(step.title).font(.callout).foregroundColor(p.textSecondary)
                }
                detailLine

                HStack(spacing: 8) {
                    switch agent.state {
                    case .notInstalled:
                        Button(L10n.t("agent.install")) { confirmInstall = true }
                            .buttonStyle(.clickingProminent).disabled(agent.release == nil || agent.isBusy)
                        if agent.release == nil { Text(L10n.t("agent.noBinaries")).font(.caption).foregroundColor(p.error) }
                    case .running:
                        if agent.updateAvailable { Button(L10n.t("agent.update")) { confirmInstall = true }.buttonStyle(.clickingProminent) }
                        Button(L10n.t("agent.stop")) { Task { await agent.stopService() } }
                        Button(L10n.t("agent.uninstall")) { confirmUninstall = true }
                    case .stopped:
                        Button(L10n.t("agent.start")) { Task { await agent.startService() } }.buttonStyle(.clickingProminent)
                        if agent.updateAvailable { Button(L10n.t("agent.update")) { confirmInstall = true } }
                        Button(L10n.t("agent.uninstall")) { confirmUninstall = true }
                    case .incompatible, .failed:
                        Button(L10n.t("agent.reinstall")) { confirmInstall = true }.disabled(agent.release == nil)
                        Button(L10n.t("agent.uninstall")) { confirmUninstall = true }
                    case .unsupported, .unknown, .checking:
                        EmptyView()
                    }
                    Button { Task { await agent.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                        .help(L10n.t("agent.refresh"))
                }
                .disabled(agent.isBusy)
            }
        }
    }

    @ViewBuilder private var detailLine: some View {
        switch agent.state {
        case .unsupported(let os):
            Text(L10n.t("agent.error.unsupportedPlatform", os)).font(.callout).foregroundColor(p.textSecondary)
        case .incompatible(let d), .failed(let d):
            Text(d).font(.callout).foregroundColor(p.error).fixedSize(horizontal: false, vertical: true)
        case .running:
            if let d = agent.status?.daemon {
                Text(L10n.t("agent.mode.\(d.mode ?? "none")")).font(.callout).foregroundColor(p.textSecondary)
                if let last = d.lastSampleMs {
                    Text(verbatim: "\(L10n.t("agent.lastSample")): \(Fmt.time(Date(timeIntervalSince1970: Double(last) / 1000)))")
                        .font(.caption).foregroundColor(p.textSecondary)
                }
            }
        case .stopped:
            Text(L10n.t("agent.stopped.hint")).font(.callout).foregroundColor(p.textSecondary)
        default:
            EmptyView()
        }
    }

    private var stateColor: Color {
        switch agent.state {
        case .running: return p.success
        case .stopped, .checking: return p.warning
        case .failed, .incompatible: return p.error
        default: return p.textSecondary
        }
    }

    // MARK: Хранение

    private var storageCard: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.t("agent.storage")).font(.headline)
                if let db = agent.status?.db {
                    MetricRow(title: L10n.t("agent.db.size"), value: "\(Fmt.bytes(UInt64(max(0, db.sizeBytes)))) / \(draft.maxDbMb) \(L10n.t("unit.mb"))")
                    MetricRow(title: L10n.t("agent.db.rows"), value: "\(db.rawRows) + \(db.aggRows)")
                    MetricRow(title: L10n.t("agent.db.period"), value: period(db))
                    MetricRow(title: L10n.t("agent.db.series"), value: "\(db.metrics)")
                }
                Divider().overlay(p.border)
                picker(L10n.t("agent.cfg.interval"), $draft.intervalSec, AgentConfig.intervalChoices) { "\($0) \(L10n.t("unit.sec"))" }
                picker(L10n.t("agent.cfg.retention"), $draft.retentionDays, AgentConfig.retentionChoices) { "\($0) \(L10n.t("unit.days"))" }
                picker(L10n.t("agent.cfg.raw"), $draft.rawRetentionHours, AgentConfig.rawChoices) { "\($0) \(L10n.t("unit.hours"))" }
                picker(L10n.t("agent.cfg.size"), $draft.maxDbMb, AgentConfig.sizeChoices) { "\($0) \(L10n.t("unit.mb"))" }
                HStack {
                    Text(L10n.t("agent.cfg.hint")).font(.caption).foregroundColor(p.textSecondary)
                    Spacer()
                    Button(L10n.t("agent.prune")) { Task { await agent.pruneNow() } }
                    Button(L10n.t("agent.apply")) { Task { await agent.apply(config: draft) } }
                        .buttonStyle(.clickingProminent)
                        .disabled(draft == agent.status?.config || !agent.isRunning || agent.isBusy)
                }
            }
        }
    }

    private func picker(_ title: String, _ value: Binding<Int>, _ choices: [Int], _ label: @escaping (Int) -> String) -> some View {
        HStack {
            Text(title).foregroundColor(p.textSecondary)
            Spacer()
            Picker("", selection: value) {
                // Значение, заданное вне списка (например, из файла), остаётся доступным.
                ForEach(Array(Set(choices + [value.wrappedValue])).sorted(), id: \.self) { Text(label($0)).tag($0) }
            }
            .labelsHidden().frame(width: 130)
            .disabled(!agent.isRunning)
        }
    }

    private func period(_ db: AgentStatus.DB) -> String {
        guard let o = db.oldestMs, let n = db.newestMs else { return Fmt.dash }
        func d(_ ms: Int64) -> String { Fmt.dateTime(Date(timeIntervalSince1970: Double(ms) / 1000)) }
        return "\(d(o)) — \(d(n))"
    }

    private func syncDraft() { if let c = agent.status?.config { draft = c } }
}
