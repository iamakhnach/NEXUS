import SwiftUI

/// Нижняя панель. Показываются только реально известные значения;
/// недоступные обозначаются «—», а не нулями. Агент мониторинга — этап 4.
struct StatusBarView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var manager: ConnectionManager
    @EnvironmentObject private var ops: OperationsStore
    @EnvironmentObject private var terminal: TerminalWorkspace

    @State private var showDetails = false

    var body: some View {
        let p = themes.palette
        let unavailable = L10n.t("status.unavailable")
        let conn = manager.connection(for: app.selectedServerID)
        HStack(spacing: 14) {
            Text(verbatim: "\(L10n.t("status.server")): \(conn?.profile.name ?? unavailable)").lineLimit(1)
            divider(p)
            if let conn {
                Button { showDetails.toggle() } label: {
                    ConnectionSummary(connection: conn, prefix: L10n.t("status.ssh"))
                }
                .buttonStyle(.plain)
                .help(L10n.t("status.details"))
                .popover(isPresented: $showDetails) {
                    ConnectionDetailsView(connection: conn).environmentObject(themes)
                }
            } else {
                HStack(spacing: 5) {
                    StatusDot(color: p.textSecondary)
                    Text(verbatim: "\(L10n.t("status.ssh")): \(ConnectionState.disconnected.title)")
                }
            }
            divider(p)
            if let id = app.selectedServerID, let agent = manager.agent(for: id) {
                AgentStatusText(agent: agent)
            } else {
                Text(verbatim: "\(L10n.t("status.agent")): \(unavailable)")
            }
            divider(p)
            if let conn { ConnectionLatencyText(connection: conn) }
            else { Text(verbatim: "\(L10n.t("status.latency")): \(unavailable)") }
            Spacer()
            Text(verbatim: "\(L10n.t("status.connections")): \(manager.connectedCount)")
            divider(p)
            Text(verbatim: "\(L10n.t("status.terminals")): \(terminal.runningCount())")
            divider(p)
            Text(verbatim: "\(L10n.t("status.operations")): \(ops.operations.count)")
        }
        .font(.caption)
        .foregroundColor(p.textSecondary)
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background(p.backgroundSecondary)
    }

    private func divider(_ p: Palette) -> some View {
        Rectangle().fill(p.border).frame(width: 1, height: 12)
    }
}

private struct AgentStatusText: View {
    @ObservedObject var agent: AgentManager
    var body: some View { Text(verbatim: "\(L10n.t("status.agent")): \(agent.state.title)") }
}
