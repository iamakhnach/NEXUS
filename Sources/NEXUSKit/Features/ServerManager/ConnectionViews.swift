import SwiftUI

/// Индикатор состояния соединения сервера (нейтральный, если сервер не выбран).
struct ConnectionDot: View {
    let serverID: UUID?
    @EnvironmentObject private var manager: ConnectionManager
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        if let conn = manager.connection(for: serverID) {
            Inner(connection: conn)
        } else {
            StatusDot(color: themes.palette.textSecondary)
        }
    }

    private struct Inner: View {
        @ObservedObject var connection: ServerConnection
        @EnvironmentObject private var themes: ThemeStore
        var body: some View { StatusDot(color: themes.palette.color(for: connection.state)) }
    }
}

/// Строка «SSH: состояние (N мс)» — для сайдбара и статус-бара.
struct ConnectionSummary: View {
    @ObservedObject var connection: ServerConnection
    var prefix: String? = nil
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        HStack(spacing: 5) {
            StatusDot(color: p.color(for: connection.state))
            Text((prefix.map { "\($0): " } ?? "") + connection.state.title).lineLimit(1)
        }
    }
}

struct ConnectionLatencyText: View {
    @ObservedObject var connection: ServerConnection
    var body: some View {
        Text(verbatim: "\(L10n.t("status.latency")): " + (connection.state == .connected
            ? (connection.latencyMs.map { "\($0) \(L10n.t("unit.ms"))" } ?? L10n.t("status.unavailable"))
            : L10n.t("status.unavailable")))
    }
}

/// Показывается вместо данных раздела, пока сервер не подключён.
struct DisconnectedStateView: View {
    @ObservedObject var connection: ServerConnection
    let section: AppSection
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        VStack(spacing: 12) {
            EmptyStateView(
                systemImage: section.systemImage,
                title: connection.state.isBusy ? connection.state.title : L10n.t("placeholder.disconnected.title"),
                message: connection.lastError ?? L10n.t("placeholder.disconnected.hint"),
                expand: false)
            if connection.state.isBusy {
                ProgressView().controlSize(.small)
                Button(L10n.t("servers.cancel")) { connection.disconnect() }
            } else {
                Button(L10n.t("servers.connect")) { connection.connect() }
                    .buttonStyle(.clickingProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundColor(p.text)
    }
}

/// Кнопка быстрого подключения для списка серверов: «Подключиться» → «Подключение…» (отмена) → «Отключить».
struct ServerQuickConnectButton: View {
    let serverID: UUID
    var onConnect: () -> Void = {}
    @EnvironmentObject private var manager: ConnectionManager

    var body: some View {
        if let conn = manager.connection(for: serverID) { Inner(connection: conn, onConnect: onConnect) }
    }

    private struct Inner: View {
        @ObservedObject var connection: ServerConnection
        let onConnect: () -> Void

        var body: some View {
            switch connection.state {
            case .connected:
                Button(L10n.t("topbar.server.disconnect")) { connection.disconnect() }.buttonStyle(.clickingBordered).controlSize(.small)
            case .connecting, .awaitingHostKey, .reconnecting:
                Button { connection.disconnect() } label: {
                    HStack(spacing: 5) { ProgressView().controlSize(.mini); Text(L10n.t("topbar.server.cancel")) }
                }.buttonStyle(.clickingBordered).controlSize(.small).help(L10n.t("topbar.server.cancel.help"))
            case .disconnected, .failed:
                Button(L10n.t("topbar.server.connect")) { onConnect(); connection.connect() }.buttonStyle(.clickingProminent).controlSize(.small)
            }
        }
    }
}
