import SwiftUI

/// Общая оболочка разделов управления: выбор сервера, состояние подключения, набор сервисов сервера.
struct AdminRoute<Content: View>: View {
    let section: AppSection
    @ViewBuilder let content: (ServerConnection, AdminBundle) -> Content
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var manager: ConnectionManager

    var body: some View {
        if let id = app.selectedServerID, let conn = manager.connection(for: id) {
            Inner(connection: conn, section: section, content: content)
        } else {
            EmptyStateView(systemImage: section.systemImage, title: L10n.t("placeholder.noServer"), message: L10n.t("placeholder.noServer.hint"))
        }
    }

    private struct Inner: View {
        @ObservedObject var connection: ServerConnection
        let section: AppSection
        let content: (ServerConnection, AdminBundle) -> Content
        @EnvironmentObject private var workspace: AdminWorkspace

        var body: some View {
            if connection.state == .connected {
                content(connection, workspace.bundle(for: connection)).id(connection.id)
            } else {
                DisconnectedStateView(connection: connection, section: section)
            }
        }
    }
}

/// Короткое всплывающее сообщение внизу экрана.
struct NoticeBanner: View {
    @Binding var text: String?
    let palette: Palette

    var body: some View {
        if let n = text {
            HStack(spacing: 8) {
                Text(n).lineLimit(3)
                Button { text = nil } label: { Image(systemName: "xmark") }.buttonStyle(.clickingPlain).textSelection(.disabled)
            }
            .font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
            .background(palette.warning).foregroundColor(palette.background).clipShape(Capsule()).padding(12)
            .task(id: n) { try? await Task.sleep(nanoseconds: 7_000_000_000); if text == n { text = nil } }
        }
    }
}

struct ProcessesRoute: View {
    var body: some View {
        AdminRoute(section: .processes) { conn, bundle in
            ProcessesScreen(store: bundle.processes, connection: conn)
        }
    }
}

struct ProcessesScreen: View {
    @ObservedObject var store: ProcessesStore
    @ObservedObject var connection: ServerConnection
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var terminal: TerminalWorkspace
    @EnvironmentObject private var workspace: AdminWorkspace
    @State private var confirm: (row: ProcessRow, force: Bool)?

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Rectangle().fill(p.border).frame(height: 1)
            if store.unsupported {
                EmptyStateView(systemImage: "cpu", title: L10n.t("proc.unsupported.title"), message: store.error ?? "")
            } else if store.snapshot == nil {
                VStack { if let e = store.error { Text(e).foregroundColor(p.error) } else { ProgressView(L10n.t("proc.loading")) } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    listPane.frame(minWidth: 620)
                    if let row = store.selectedRow { detailPane(row).frame(minWidth: 260, idealWidth: 300, maxWidth: 380) }
                }
            }
        }
        .background(p.background)
        .overlay(alignment: .bottom) { NoticeBanner(text: $store.notice, palette: p) }
        .onAppear { store.start() }
        .onDisappear { store.stop() }
        .privilegePrompt(workspace.bundle(for: connection).executor)
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), titleVisibility: .visible) {
            if let c = confirm {
                Button(L10n.t(c.force ? "proc.kill.confirm" : "proc.term.confirm"), role: .destructive) { store.terminate(c.row, force: c.force); confirm = nil }
                Button(L10n.t("common.cancel"), role: .cancel) { confirm = nil }
            }
        } message: { Text(confirmMessage) }
    }

    private var confirmTitle: String {
        guard let c = confirm else { return "" }
        return L10n.t(c.force ? "proc.kill.title" : "proc.term.title", c.row.name, c.row.pid)
    }

    private var confirmMessage: String {
        guard let c = confirm else { return "" }
        var m = L10n.t(c.force ? "proc.kill.message" : "proc.term.message")
        switch store.risk(for: c.row) {
        case .ownSession: m += "\n\n" + L10n.t("proc.risk.session")
        case .needsAdmin: m += "\n\n" + L10n.t("proc.risk.admin", c.row.user)
        default: break
        }
        return m
    }

    // MARK: Панель

    private var toolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundColor(p.textSecondary)
                TextField(L10n.t("proc.search"), text: $store.filter).textFieldStyle(.plain).frame(width: 180)
                if !store.filter.isEmpty { Button { store.filter = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.clickingPlain).textSelection(.disabled).foregroundColor(p.textSecondary) }
            }
            .padding(.horizontal, 8).padding(.vertical, 4).background(p.card).clipShape(RoundedRectangle(cornerRadius: 6))
            Picker(L10n.t("proc.user"), selection: $store.userFilter) {
                Text(L10n.t("proc.user.all")).tag(String?.none)
                ForEach(store.users, id: \.self) { Text(verbatim: $0).tag(String?.some($0)) }
            }.frame(width: 190)
            Spacer()
            if let s = store.snapshot {
                Text(L10n.t("proc.count", store.visibleRows.count, s.rows.count)).font(.caption).foregroundColor(p.textSecondary)
            }
            if store.stale { Label(L10n.t("proc.stale"), systemImage: "exclamationmark.triangle").font(.caption).foregroundColor(p.warning) }
            Picker(L10n.t("proc.interval"), selection: $store.interval) {
                ForEach(ProcessesStore.intervals, id: \.self) { Text(verbatim: "\(Int($0)) \(L10n.t("unit.sec"))").tag($0) }
            }.frame(width: 150)
            Toggle(isOn: $store.paused) { Image(systemName: store.paused ? "play.fill" : "pause.fill") }
                .toggleStyle(.button).buttonStyle(.clickingBorderless).textSelection(.disabled).help(L10n.t(store.paused ? "proc.resume" : "proc.pause"))
            Button { Task { await store.refreshOnce() } } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.clickingBorderless).textSelection(.disabled).help(L10n.t("proc.refresh"))
        }
        .padding(.horizontal, 12).padding(.vertical, 8).background(p.backgroundSecondary)
    }

    // MARK: Список

    private var listPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                head(L10n.t("proc.col.pid"), .pid).frame(width: 56, alignment: .trailing)
                head(L10n.t("proc.col.name"), .name).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 12)
                head(L10n.t("proc.col.user"), .user).frame(width: 96, alignment: .leading)
                head(L10n.t("proc.col.cpu"), .cpu).frame(width: 56, alignment: .trailing)
                head(L10n.t("proc.col.mem"), .memory).frame(width: 104, alignment: .trailing)
                head(L10n.t("proc.col.time"), .elapsed).frame(width: 84, alignment: .trailing)
                Text(L10n.t("proc.col.state")).frame(width: 84, alignment: .leading).padding(.leading, 10)
            }
            .font(.caption.weight(.semibold)).foregroundColor(p.textSecondary).padding(.horizontal, 12).padding(.vertical, 5).background(p.backgroundSecondary)
            Rectangle().fill(p.border).frame(height: 1)
            List(selection: $store.selection) {
                ForEach(store.visibleRows) { r in
                    ProcessRowView(row: r, memPercent: store.snapshot?.memoryPercent(r) ?? 0, cpuMax: Double((store.snapshot?.cpuCount ?? 1) * 100), p: p)
                        .tag(r.pid)
                }
            }
            .textSelection(.disabled).listStyle(.plain)
            .onChange(of: store.selection) { pid in
                if let pid { store.loadDetails(pid: pid) }
            }
            .contextMenu(forSelectionType: Int.self) { pids in
                if let pid = pids.first, let row = store.snapshot?.rows.first(where: { $0.pid == pid }) { actions(row) }
            }
        }
    }

    private func head(_ title: String, _ key: ProcessSort) -> some View {
        Button { store.toggleSort(key) } label: {
            HStack(spacing: 3) {
                Text(title)
                if store.sort == key { Image(systemName: store.ascending ? "chevron.up" : "chevron.down").font(.system(size: 8)) }
            }
        }.buttonStyle(.clickingPlain).textSelection(.disabled)
    }

    @ViewBuilder private func actions(_ row: ProcessRow) -> some View {
        Button(L10n.t("proc.action.term")) { confirm = (row, false) }
        Button(L10n.t("proc.action.kill"), role: .destructive) { confirm = (row, true) }
        Divider()
        Button(L10n.t("proc.action.terminal")) { openTerminal(row) }
        Button(L10n.t("proc.action.copyPid")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(String(row.pid), forType: .string) }
        CopyMenuItem(title: L10n.t("copy.name"), value: row.name)
    }

    // MARK: Подробности

    private func detailPane(_ row: ProcessRow) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(verbatim: row.name).font(.title3.weight(.semibold)).lineLimit(2)
                    Spacer()
                    Button { store.selection = nil } label: { Image(systemName: "xmark") }.buttonStyle(.clickingBorderless).textSelection(.disabled)
                }
                Text(L10n.t("proc.pidLine", row.pid, row.ppid)).font(.callout).foregroundColor(p.textSecondary)
                if let d = store.details, d.pid == row.pid {
                    field(L10n.t("proc.details.cmd"), d.commandLine.isEmpty ? "[\(row.name)]" : d.commandLine)
                    if let e = d.executable { field(L10n.t("proc.details.exe"), e) }
                    if let c = d.workingDirectory { field(L10n.t("proc.details.cwd"), c) }
                    if let f = d.openFiles { field(L10n.t("proc.details.fds"), String(f)) }
                    if let v = d.status["VmRSS"] { field(L10n.t("proc.details.rss"), v) }
                    if let v = d.status["VmSwap"] { field(L10n.t("proc.details.swap"), v) }
                    if let v = d.status["Threads"] { field(L10n.t("proc.details.threads"), v) }
                    if let v = d.status["voluntary_ctxt_switches"] { field(L10n.t("proc.details.ctx"), v) }
                    if let s = d.service {
                        field(L10n.t("proc.details.service"), s)
                        Button { openService(s) } label: { Label(L10n.t("proc.action.service"), systemImage: "arrow.right.circle") }
                    } else if let u = d.userService {
                        field(L10n.t("proc.details.userService"), u)
                    }
                } else if let e = store.detailsError {
                    Text(e).foregroundColor(p.warning).font(.callout)
                } else { ProgressView().controlSize(.small) }
                Divider()
                switch store.risk(for: row) {
                case .ownSession: Label(L10n.t("proc.risk.sessionShort"), systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundColor(p.warning)
                case .needsAdmin: Label(L10n.t("proc.risk.adminShort", row.user), systemImage: "lock.fill").font(.caption).foregroundColor(p.textSecondary)
                case .forbidden: Label(L10n.t("proc.error.forbidden"), systemImage: "hand.raised.fill").font(.caption).foregroundColor(p.textSecondary)
                case .none: EmptyView()
                }
                HStack {
                    Button(L10n.t("proc.action.term")) { confirm = (row, false) }.disabled(store.risk(for: row) == .forbidden)
                    Button(L10n.t("proc.action.kill"), role: .destructive) { confirm = (row, true) }.disabled(store.risk(for: row) == .forbidden)
                }
                Button { openTerminal(row) } label: { Label(L10n.t("proc.action.terminal"), systemImage: "terminal") }
            }
            .padding(14)
        }
        .background(p.card)
    }

    private func field(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(k).font(.caption).foregroundColor(p.textSecondary)
            Text(verbatim: v).font(.callout).textSelection(.enabled).lineLimit(8)
        }
    }

    // MARK: Переходы

    private func openTerminal(_ row: ProcessRow) {
        _ = terminal.openTab(server: connection.id, title: "PID \(row.pid)", command: "htop -p \(row.pid) 2>/dev/null || top -p \(row.pid)")
        app.selectedSection = .terminal
    }

    private func openService(_ unit: String) {
        workspace.bundle(for: connection).services.pendingFocus = unit
        app.selectedSection = .services
    }
}

struct ProcessRowView: View {
    let row: ProcessRow
    let memPercent: Double
    let cpuMax: Double
    let p: Palette

    var body: some View {
        HStack(spacing: 0) {
            Text(verbatim: String(row.pid)).frame(width: 56, alignment: .trailing).foregroundColor(p.textSecondary)
            Text(verbatim: row.name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 12)
            Text(verbatim: row.user).lineLimit(1).frame(width: 96, alignment: .leading)
            Text(verbatim: Fmt.percent(row.cpu)).frame(width: 56, alignment: .trailing)
                .foregroundColor(row.cpu >= 80 ? p.error : (row.cpu >= 40 ? p.warning : p.text))
            Text(verbatim: "\(Fmt.bytes(row.rssBytes)) · \(Fmt.percent(memPercent))").frame(width: 104, alignment: .trailing)
            Text(verbatim: row.elapsed.map { Fmt.duration($0) } ?? "—").frame(width: 84, alignment: .trailing)
            Text(verbatim: row.stateText).lineLimit(1).frame(width: 84, alignment: .leading).padding(.leading, 10)
                .foregroundColor(row.state == "Z" ? p.error : (row.state == "R" ? p.success : p.textSecondary))
        }
        .font(.system(size: 12).monospacedDigit())
        .padding(.vertical, 1)
    }
}
