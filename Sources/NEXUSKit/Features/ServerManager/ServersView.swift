import SwiftUI

/// Менеджер серверов: список профилей, подключение, избранное, группы.
struct ServersView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var servers: ServerStore
    @EnvironmentObject private var manager: ConnectionManager

    @State private var editor: ServerEditorView.Mode?

    private struct Group: Identifiable {
        let title: String
        let servers: [ServerProfile]
        var id: String { title }
    }

    private var groups: [Group] {
        var result: [Group] = []
        let favorites = servers.servers.filter { $0.isFavorite }
        if !favorites.isEmpty { result.append(Group(title: L10n.t("servers.group.favorites"), servers: favorites)) }
        let rest = servers.servers.filter { !$0.isFavorite }
        let named = Dictionary(grouping: rest.filter { $0.groups.first != nil }, by: { $0.groups.first! })
        for key in named.keys.sorted() { result.append(Group(title: key, servers: named[key] ?? [])) }
        let ungrouped = rest.filter { $0.groups.first == nil }
        if !ungrouped.isEmpty { result.append(Group(title: L10n.t("servers.group.none"), servers: ungrouped)) }
        return result
    }

    var body: some View {
        let p = themes.palette
        VStack(spacing: 0) {
            HStack {
                Text(L10n.t("servers.title")).font(.title2.weight(.bold))
                Spacer()
                Button { editor = .new } label: {
                    Label(L10n.t("servers.add"), systemImage: "plus")
                }
                .keyboardShortcut("n", modifiers: .command)
            }
            .padding(20)

            if servers.servers.isEmpty {
                EmptyStateView(systemImage: "server.rack",
                               title: L10n.t("servers.empty.title"),
                               message: L10n.t("servers.empty.hint"))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(groups) { group in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(group.title.uppercased())
                                    .font(.caption.weight(.semibold)).foregroundColor(p.textSecondary)
                                ForEach(group.servers) { s in
                                    if let conn = manager.connection(for: s.id) {
                                        ServerRow(connection: conn, onEdit: { editor = .edit(s) })
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 20).padding(.bottom, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .sheet(item: $editor) { mode in
            ServerEditorView(mode: mode)
                .environmentObject(themes).environmentObject(servers).environmentObject(manager)
        }
    }
}

private struct ServerRow: View {
    @ObservedObject var connection: ServerConnection
    let onEdit: () -> Void

    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var servers: ServerStore
    @EnvironmentObject private var manager: ConnectionManager
    @State private var confirmDelete = false

    var body: some View {
        let p = themes.palette
        let s = connection.profile
        let state = connection.state
        let selected = app.selectedServerID == s.id
        CardView {
                HStack(alignment: .top, spacing: 12) {
                    RoundedRectangle(cornerRadius: 2).fill(p.color(for: s.colorTag)).frame(width: 4)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(s.name).font(.headline)
                            if s.isFavorite { Image(systemName: "star.fill").foregroundColor(p.warning).font(.caption) }
                            if selected {
                                Text(L10n.t("servers.selected")).font(.caption2)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(p.selection).clipShape(Capsule())
                            }
                        }
                        Text(verbatim: "\(s.username)@\(s.host):\(s.port) · \(s.authMethod.title)")
                            .font(.callout).foregroundColor(p.textSecondary)
                        HStack(spacing: 5) {
                            StatusDot(color: p.color(for: state))
                            Text(state.title).font(.caption).foregroundColor(p.color(for: state))
                            if state == .connected, let ms = connection.latencyMs {
                                Text(verbatim: "· \(ms) \(L10n.t("unit.ms"))").font(.caption).foregroundColor(p.textSecondary)
                            }
                        }
                        if let err = connection.lastError, state != .connected {
                            Text(err).font(.caption).foregroundColor(p.error)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                    actions(p, state: state)
                }
        }
        .textSelection(.disabled)
        .contentShape(Rectangle())
        .onTapGesture { app.selectedServerID = s.id }
        .contextMenu {
            Button(L10n.t("servers.edit"), action: onEdit)
            Button(L10n.t("servers.duplicate")) { duplicate() }
            CopyMenuItem(title: L10n.t("copy.address"), value: "\(s.username)@\(s.host):\(s.port)")
            Divider()
            Button(L10n.t("servers.delete"), role: .destructive) { confirmDelete = true }
        }
        .confirmationDialog(L10n.t("servers.delete.confirm", s.name), isPresented: $confirmDelete,
                            titleVisibility: .visible) {
            Button(L10n.t("servers.delete"), role: .destructive) { manager.removeServer(id: s.id) }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        } message: { Text(L10n.t("servers.delete.message")) }
    }

    @ViewBuilder
    private func actions(_ p: Palette, state: ConnectionState) -> some View {
        HStack(spacing: 6) {
            if state == .connected {
                Button(L10n.t("servers.disconnect")) { connection.disconnect() }
            } else if state.isBusy {
                Button(L10n.t("servers.cancel")) { connection.disconnect() }
            } else {
                Button(L10n.t("servers.connect")) {
                    app.selectedServerID = connection.id
                    connection.connect()
                }
                .buttonStyle(.borderedProminent)
            }
            // Редкие действия — в меню: на карточке остаётся только подключение, а удаление не под рукой.
            Menu {
                Button(L10n.t("servers.favorite")) { var u = connection.profile; u.isFavorite.toggle(); servers.update(u) }
                Button(L10n.t("servers.edit"), action: onEdit)
                Button(L10n.t("servers.duplicate")) { duplicate() }
                Divider()
                Button(L10n.t("servers.delete"), role: .destructive) { confirmDelete = true }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
    }

    private func duplicate() {
        var copy = connection.profile
        copy.id = UUID()
        copy.name += " (\(L10n.t("settings.theme.copySuffix")))"
        copy.lastConnectedAt = nil
        servers.add(copy)
    }
}
