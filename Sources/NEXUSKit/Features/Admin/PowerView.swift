import SwiftUI

/// Кнопка питания сервера для панели Dashboard: перезагрузка, выключение, отмена запланированного действия.
struct PowerControls: View {
    @ObservedObject var connection: ServerConnection
    @EnvironmentObject private var admin: AdminWorkspace
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let bundle = admin.bundle(for: connection)
        PowerButton(power: bundle.power, executor: bundle.executor, serverName: connection.profile.name, connected: connection.state == .connected, palette: themes.palette)
    }
}

private struct PowerButton: View {
    @ObservedObject var power: PowerStore
    let executor: PrivilegedExecutor
    let serverName: String
    let connected: Bool
    let palette: Palette

    @State private var asking: PowerAction?
    @State private var immediate = false
    @State private var confirmed = false
    @State private var now = Date()
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 8) {
            if let p = power.pending {
                Button { power.cancel() } label: {
                    Label(L10n.t("power.cancelButton", p.action.title.lowercased(), max(0, Int(p.fires.timeIntervalSince(now)))), systemImage: "xmark.circle")
                }
                .help(L10n.t("power.cancelHelp")).disabled(power.busy)
            }
            if power.busy || power.waitingForReturn { ProgressView().controlSize(.small).help(power.waitingForReturn ? L10n.t("power.waiting") : "") }
            Menu {
                ForEach(PowerAction.allCases, id: \.self) { a in
                    Button { immediate = false; confirmed = false; asking = a } label: { Label(a.title + "…", systemImage: a.systemImage) }
                }
            } label: {
                Image(systemName: "power")
            }
            .menuStyle(.borderlessButton).frame(width: 32)
            .disabled(!connected || power.busy || power.pending != nil)
            .help(L10n.t("power.help"))
        }
        .onReceive(tick) { now = $0 }
        .privilegePrompt(executor)
        .sheet(item: Binding(get: { asking.map { Ask(action: $0) } }, set: { if $0 == nil { asking = nil } })) { ask in
            VStack(alignment: .leading, spacing: 12) {
                Label(L10n.t("power.confirm.title", ask.action.title, serverName), systemImage: ask.action.systemImage).font(.headline)
                Text(L10n.t(ask.action == .reboot ? "power.confirm.reboot" : "power.confirm.shutdown")).font(.callout)
                if ask.action == .shutdown { Text(L10n.t("power.confirm.shutdownWarn")).font(.callout).foregroundColor(palette.warning) }
                Toggle(L10n.t("power.immediate"), isOn: $immediate).toggleStyle(.checkbox)
                Text(L10n.t(immediate ? "power.immediate.hint" : "power.delayed.hint", PowerScript.delayMinutes)).font(.caption).foregroundColor(palette.textSecondary)
                Toggle(L10n.t("power.confirm.check", serverName), isOn: $confirmed).toggleStyle(.checkbox)
                Text(L10n.t("power.sudo.hint")).font(.caption).foregroundColor(palette.textSecondary)
                HStack {
                    Spacer()
                    Button(L10n.t("common.cancel")) { asking = nil }.keyboardShortcut(.cancelAction)
                    Button(ask.action.title, role: .destructive) { power.request(ask.action, immediate: immediate); asking = nil }
                        .keyboardShortcut(.defaultAction).disabled(!confirmed)
                }
            }
            .padding(20).frame(width: 470)
        }
    }

    private struct Ask: Identifiable { let action: PowerAction; var id: String { action.rawValue } }
}
