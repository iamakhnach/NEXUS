import SwiftUI

struct ServicesRoute: View {
    var body: some View {
        AdminRoute(section: .services) { conn, bundle in
            ServicesScreen(store: bundle.services, connection: conn)
        }
    }
}

struct ServicesScreen: View {
    @ObservedObject var store: ServicesStore
    @ObservedObject var connection: ServerConnection
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var workspace: AdminWorkspace
    @State private var confirm: (action: ServiceAction, unit: ServiceUnit)?
    @State private var detailTab = 0
    @State private var editorPath: EditorTarget?

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Rectangle().fill(p.border).frame(height: 1)
            if store.systemd == false {
                EmptyStateView(systemImage: "gearshape.2", title: L10n.t("services.unsupported.title"), message: L10n.t("services.unsupported.message"))
            } else if store.units.isEmpty {
                VStack { if let e = store.error { Text(e).foregroundColor(p.error) } else { ProgressView(L10n.t("services.loading")) } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    list.frame(minWidth: 460)
                    if let u = store.units.first(where: { $0.name == store.selection }) { detail(u).frame(minWidth: 340, idealWidth: 420, maxWidth: 640) }
                }
            }
        }
        .background(p.background)
        .overlay(alignment: .bottom) { NoticeBanner(text: $store.notice, palette: p) }
        .onAppear { store.refresh() }
        .privilegePrompt(workspace.bundle(for: connection).executor)
        .sheet(item: $editorPath) { t in ConfigEditorSheet(connection: connection, bundle: workspace.bundle(for: connection), path: t.path) }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), titleVisibility: .visible) {
            if let c = confirm {
                Button(c.action.title, role: .destructive) { store.perform(c.action, on: c.unit); confirm = nil }
                Button(L10n.t("common.cancel"), role: .cancel) { confirm = nil }
            }
        } message: { Text(confirmMessage) }
    }

    private var confirmTitle: String { confirm.map { L10n.t("services.confirm.title", $0.action.title, $0.unit.name) } ?? "" }

    private var confirmMessage: String {
        guard let c = confirm else { return "" }
        var m = L10n.t("services.confirm.\(c.action.rawValue)")
        if c.unit.name.hasPrefix("ssh") || c.unit.name.hasPrefix("sshd") || c.unit.name.hasPrefix("NetworkManager") || c.unit.name.hasPrefix("systemd-networkd") {
            m += "\n\n" + L10n.t("services.confirm.risky")
        }
        return m
    }

    // MARK: Панель

    private var toolbar: some View {
        let c = store.counts()
        return HStack(spacing: 10) {
            Picker("", selection: $store.filter) {
                ForEach(ServiceFilter.allCases) { f in
                    let n = f == .all ? c.all : (f == .active ? c.active : (f == .inactive ? c.inactive : c.failed))
                    Text(verbatim: "\(f.title) \(n)").tag(f)
                }
            }.pickerStyle(.segmented).labelsHidden().frame(width: 430)
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundColor(p.textSecondary)
                TextField(L10n.t("services.search"), text: $store.search).textFieldStyle(.plain).frame(width: 170)
            }
            .padding(.horizontal, 8).padding(.vertical, 4).background(p.card).clipShape(RoundedRectangle(cornerRadius: 6))
            Spacer()
            if store.loading { ProgressView().controlSize(.small) }
            Button { store.refresh() } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.clickingBorderless).textSelection(.disabled).help(L10n.t("services.refresh"))
        }
        .padding(.horizontal, 12).padding(.vertical, 8).background(p.backgroundSecondary)
    }

    // MARK: Список

    private var list: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text(L10n.t("services.col.name")).frame(width: 230, alignment: .leading)
                Text(L10n.t("services.col.description")).frame(maxWidth: .infinity, alignment: .leading)
                Text(L10n.t("services.col.state")).frame(width: 110, alignment: .leading)
                Text(L10n.t("services.col.autostart")).frame(width: 90, alignment: .leading)
            }
            .font(.caption.weight(.semibold)).foregroundColor(p.textSecondary).padding(.horizontal, 12).padding(.vertical, 5).background(p.backgroundSecondary)
            Rectangle().fill(p.border).frame(height: 1)
            ScrollViewReader { proxy in
                List(selection: Binding(get: { store.selection }, set: { store.select($0) })) {
                    ForEach(store.visible) { u in
                        HStack(spacing: 0) {
                            Text(verbatim: u.name).lineLimit(1).frame(width: 230, alignment: .leading)
                            Text(verbatim: u.description).lineLimit(1).foregroundColor(p.textSecondary).frame(maxWidth: .infinity, alignment: .leading)
                            HStack(spacing: 5) {
                                Circle().fill(color(u)).frame(width: 7, height: 7)
                                Text(verbatim: stateText(u)).lineLimit(1)
                            }.frame(width: 110, alignment: .leading)
                            Text(L10n.t(autostartKey(u))).foregroundColor(p.textSecondary).frame(width: 90, alignment: .leading)
                        }
                        .font(.system(size: 12))
                        .tag(u.name)
                        .id(u.name)
                        .contentShape(Rectangle())
                        .contextMenu {
                            CopyMenuItem(title: L10n.t("copy.name"), value: u.name)
                            CopyMenuItem(title: L10n.t("copy.description"), value: u.description)
                        }
                    }
                }
                .textSelection(.disabled).listStyle(.plain)
                .onChange(of: store.selection) { s in if let s { withAnimation { proxy.scrollTo(s, anchor: .center) } } }
            }
        }
    }

    private func color(_ u: ServiceUnit) -> Color { u.isFailed ? p.error : (u.isActive ? p.success : p.textSecondary) }

    private func stateText(_ u: ServiceUnit) -> String {
        if u.isMasked { return L10n.t("services.state.masked") }
        if u.load == "not-loaded" { return L10n.t("services.state.notLoaded") }
        return u.isFailed ? L10n.t("services.state.failed") : (u.isActive ? L10n.t("services.state.active") : L10n.t("services.state.inactive"))
    }

    private func autostartKey(_ u: ServiceUnit) -> String {
        switch u.autostart { case .some(true): return "services.autostart.on"; case .some(false): return "services.autostart.off"; default: return "services.autostart.none" }
    }

    // MARK: Подробности

    private func detail(_ u: ServiceUnit) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: u.name).font(.title3.weight(.semibold)).lineLimit(2)
                Spacer()
                if store.busyUnit == u.name { ProgressView().controlSize(.small) }
                Button { store.select(nil) } label: { Image(systemName: "xmark") }.buttonStyle(.clickingBorderless).textSelection(.disabled)
            }
            Text(verbatim: u.description).font(.callout).foregroundColor(p.textSecondary)
            actionBar(u)
            Picker("", selection: $detailTab) {
                Text(L10n.t("services.tab.state")).tag(0)
                Text(L10n.t("services.tab.config")).tag(1)
                Text(L10n.t("services.tab.journal")).tag(2)
            }.pickerStyle(.segmented).labelsHidden()
            .onChange(of: detailTab) { t in if t == 2, store.journal == nil { store.loadJournal() } }
            Group {
                switch detailTab {
                case 0: stateTab(u)
                case 1:
                    VStack(alignment: .leading, spacing: 6) {
                        if let f = store.details?.value("FragmentPath") {
                            Button { editorPath = EditorTarget(path: f) } label: { Label(L10n.t("services.openEditor"), systemImage: "square.and.pencil") }.buttonStyle(.clickingBorderless).textSelection(.disabled)
                        }
                        monoBox(store.details?.config ?? L10n.t("services.loading.details"))
                    }
                default: journalTab
                }
            }
        }
        .padding(14).background(p.card)
        .onChange(of: u.name) { _ in detailTab = 0 }
    }

    private func actionBar(_ u: ServiceUnit) -> some View {
        let disabled = store.busyUnit != nil || u.isMasked
        return HStack(spacing: 6) {
            if u.isActive {
                Button(ServiceAction.stop.title) { ask(.stop, u) }.disabled(disabled)
                Button(ServiceAction.restart.title) { ask(.restart, u) }.disabled(disabled)
            } else {
                Button(ServiceAction.start.title) { store.perform(.start, on: u) }.disabled(disabled)
            }
            if let on = u.autostart {
                Button((on ? ServiceAction.disable : ServiceAction.enable).title) { on ? ask(.disable, u) : store.perform(.enable, on: u) }.disabled(disabled)
            }
        }
    }

    private func ask(_ a: ServiceAction, _ u: ServiceUnit) { confirm = (a, u) }

    private func stateTab(_ u: ServiceUnit) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                row(L10n.t("services.prop.state"), "\(stateText(u)) (\(u.sub))")
                row(L10n.t("services.prop.autostart"), u.unitFileState ?? "—")
                if let d = store.details {
                    if let v = d.value("MainPID"), v != "0" { row(L10n.t("services.prop.pid"), v) }
                    if let v = d.value("StateChangeTimestamp") { row(L10n.t("services.prop.changed"), v) }
                    if let v = d.value("ActiveEnterTimestamp") { row(L10n.t("services.prop.started"), v) }
                    if let v = d.value("FragmentPath") { row(L10n.t("services.prop.file"), v) }
                    if let v = d.value("Result"), v != "success" { row(L10n.t("services.prop.result"), v) }
                    if let v = d.value("NRestarts"), v != "0" { row(L10n.t("services.prop.restarts"), v) }
                    if let v = d.value("MemoryCurrent"), let b = UInt64(v) { row(L10n.t("services.prop.memory"), Fmt.bytes(b)) }
                } else { ProgressView().controlSize(.small) }
            }
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(.caption).foregroundColor(p.textSecondary)
            Text(verbatim: v).font(.callout).textSelection(.enabled)
        }
    }

    private var journalTab: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button { store.loadJournal() } label: { Label(L10n.t("services.journal.refresh"), systemImage: "arrow.clockwise") }.buttonStyle(.clickingBorderless).textSelection(.disabled)
                Button(L10n.t("services.journal.asAdmin")) { store.loadJournalPrivileged() }.buttonStyle(.clickingBorderless).textSelection(.disabled)
                if store.journalLoading { ProgressView().controlSize(.small) }
            }
            monoBox(store.journal ?? L10n.t("services.loading.details"))
        }
    }

    private func monoBox(_ text: String) -> some View {
        ScrollView([.vertical, .horizontal]) {
            Text(verbatim: text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .topLeading).padding(8)
        }
        .background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
    }
}
