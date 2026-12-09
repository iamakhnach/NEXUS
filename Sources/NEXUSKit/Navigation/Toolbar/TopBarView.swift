import SwiftUI

struct TopBarView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var notifications: NotificationCenterStore
    @EnvironmentObject private var servers: ServerStore
    @EnvironmentObject private var ops: OperationsStore

    @State private var showServers = false
    @State private var showNotifications = false
    @State private var showOperations = false

    var body: some View {
        let p = themes.palette
        HStack(spacing: 12) {
            // Место под кнопки окна (светофор).
            Spacer().frame(width: 62)

            HStack(spacing: 6) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .foregroundColor(p.accent)
                Text(L10n.t("app.name")).font(.headline.weight(.bold))
            }

            serverSwitcher(p)

            Spacer(minLength: 8)

            Button { app.isPaletteVisible = true } label: {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                    Text(L10n.t("topbar.search.placeholder")).lineLimit(1)
                    Spacer(minLength: 12)
                    Text("⌘K").font(.caption).foregroundColor(p.textSecondary)
                }
                .foregroundColor(p.textSecondary)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .frame(minWidth: 140, idealWidth: 280, maxWidth: 320)
                .background(p.card)
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(p.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)

            Spacer(minLength: 8)

            iconButton("arrow.triangle.2.circlepath", help: L10n.t("topbar.operations"),
                       badge: ops.operations.count, p: p) { showOperations.toggle() }
                .popover(isPresented: $showOperations) { operationsPopover(p) }

            iconButton("bell", help: L10n.t("topbar.notifications"), badge: notifications.unreadCount, p: p) {
                showNotifications.toggle()
            }
            .popover(isPresented: $showNotifications) {
                NotificationsPopover(store: notifications, palette: p)
            }

            iconButton("gearshape", help: L10n.t("topbar.settings"), badge: 0, p: p) {
                app.selectedSection = .settings
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(p.backgroundSecondary)
    }

    // MARK: - Переключатель серверов

    private func serverSwitcher(_ p: Palette) -> some View {
        let current = servers.server(id: app.selectedServerID)
        return Button { showServers.toggle() } label: {
            HStack(spacing: 6) {
                ConnectionDot(serverID: app.selectedServerID)
                Text(current?.name ?? L10n.t("topbar.server.none")).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2)
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(p.card)
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(p.border, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showServers) { serverList(p) }
    }

    private func serverList(_ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if servers.servers.isEmpty {
                Text(L10n.t("topbar.servers.empty"))
                    .foregroundColor(p.textSecondary)
                    .padding(.vertical, 8).padding(.horizontal, 10)
            } else {
                ForEach(servers.servers) { s in
                    HStack(spacing: 4) {
                        Button {
                            app.selectedServerID = s.id
                            showServers = false
                        } label: {
                            HStack(spacing: 8) {
                                ConnectionDot(serverID: s.id)
                                RoundedRectangle(cornerRadius: 1.5).fill(p.color(for: s.colorTag)).frame(width: 3, height: 28)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(s.name).foregroundColor(p.text)
                                    Text(verbatim: "\(s.username)@\(s.host):\(s.port)")
                                        .font(.caption).foregroundColor(p.textSecondary)
                                    Text(lastConnectedText(s))
                                        .font(.caption2).foregroundColor(p.textSecondary)
                                }
                                Spacer()
                                if s.id == app.selectedServerID {
                                    Image(systemName: "checkmark").foregroundColor(p.accent)
                                }
                            }
                            .padding(.vertical, 4).padding(.horizontal, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        // Быстрое подключение прямо из списка: выбирает сервер и сразу начинает соединение.
                        ServerQuickConnectButton(serverID: s.id) {
                            app.selectedServerID = s.id
                        }
                    }
                }
            }
            Rectangle().fill(p.border).frame(height: 1)
            Button {
                app.selectedSection = .servers
                showServers = false
            } label: {
                Label(L10n.t("topbar.servers.manage"), systemImage: "server.rack")
                    .padding(.vertical, 4).padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(8)
        .frame(minWidth: 280)
        .background(p.card)
        .foregroundColor(p.text)
    }

    private func lastConnectedText(_ s: ServerProfile) -> String {
        guard let d = s.lastConnectedAt else { return L10n.t("topbar.neverConnected") }
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateStyle = .short
        f.timeStyle = .short
        return L10n.t("topbar.lastConnected", f.string(from: d))
    }

    // MARK: - Фоновые операции

    private func operationsPopover(_ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if ops.operations.isEmpty {
                Text(L10n.t("topbar.operations.empty")).foregroundColor(p.textSecondary)
            } else {
                ForEach(ops.operations) { op in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(op.title).foregroundColor(p.text)
                        if let progress = op.progress { ProgressView(value: progress) }
                    }
                }
            }
        }
        .padding(16).frame(minWidth: 260, alignment: .leading)
        .background(p.card)
    }

    private func iconButton(_ name: String, help: String, badge: Int, p: Palette,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .frame(width: 28, height: 28)
                .foregroundColor(p.textSecondary)
                .overlay(alignment: .topTrailing) {
                    if badge > 0 {
                        Text(verbatim: "\(badge)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(p.background)
                            .padding(.horizontal, 4)
                            .background(p.accent).clipShape(Capsule())
                    }
                }
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
