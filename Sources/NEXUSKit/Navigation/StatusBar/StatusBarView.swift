import SwiftUI

/// Нижняя панель. Показываются только реально известные значения;
/// недоступные обозначаются «—», а не нулями. Агент мониторинга — этап 4.
struct StatusBarView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var manager: ConnectionManager
    @EnvironmentObject private var terminal: TerminalWorkspace

    @State private var showDetails = false

    var body: some View {
        let p = themes.palette
        let unavailable = L10n.t("status.unavailable")
        let conn = manager.connection(for: app.selectedServerID)
        HStack(spacing: 14) {
            if let conn {
                Button { showDetails.toggle() } label: {
                    ConnectionSummary(connection: conn, prefix: L10n.t("status.ssh"))
                }
                .buttonStyle(.clickingPlain).textSelection(.disabled)
                .help(L10n.t("status.details"))
                .popover(isPresented: $showDetails) {
                    ConnectionDetailsView(connection: conn).environmentObject(themes).textSelection(.enabled)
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
            // Счётчики показываются, только когда есть что считать. Операции видны на значке в шапке.
            if manager.connectedCount > 0 { Text(verbatim: "\(L10n.t("status.connections")): \(manager.connectedCount)") }
            if terminal.runningCount() > 0 { Text(verbatim: "\(L10n.t("status.terminals")): \(terminal.runningCount())") }
        }
        .font(.caption)
        .foregroundColor(p.textSecondary)
        .padding(.horizontal, 12)
        .frame(height: 26)
        .textSelection(.enabled)
        .background(p.background)
    }

    private func divider(_ p: Palette) -> some View {
        Text(verbatim: "·").foregroundColor(p.textSecondary.opacity(0.6))
    }
}

private struct AgentStatusText: View {
    @ObservedObject var agent: AgentManager
    var body: some View { Text(verbatim: "\(L10n.t("status.agent")): \(agent.state.title)") }
}
