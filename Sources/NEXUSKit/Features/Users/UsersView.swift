import SwiftUI

struct UsersRoute: View {
    var body: some View {
        AdminRoute(section: .users) { conn, bundle in UsersScreen(store: bundle.users, connection: conn) }
    }
}

struct UsersScreen: View {
    @ObservedObject var store: UsersStore
    @ObservedObject var connection: ServerConnection
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var workspace: AdminWorkspace

    @State private var showCreate = false
    @State private var groupsFor: UserAccount?
    @State private var shellFor: UserAccount?
    @State private var deleteFor: UserAccount?
    @State private var lockFor: UserAccount?
    @State private var removeHome = false

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Rectangle().fill(p.border).frame(height: 1)
            if let l = store.listing {
                if store.tab == .users {
                    HSplitView {
                        usersList(l).frame(minWidth: 520)
                        if let u = store.selectedUser { detail(u).frame(minWidth: 300, idealWidth: 350, maxWidth: 480) }
                    }
                } else { groupsList }
            } else {
                VStack { if let e = store.error { Text(e).foregroundColor(p.error) } else { ProgressView(L10n.t("users.loading")) } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(p.background)
        .overlay(alignment: .bottom) { NoticeBanner(text: $store.notice, palette: p) }
        .onAppear { store.refresh() }
        .privilegePrompt(workspace.bundle(for: connection).executor)
        .sheet(isPresented: $showCreate) { CreateUserSheet(store: store) }
        .sheet(item: $groupsFor) { u in GroupsSheet(store: store, user: u) }
        .sheet(item: $shellFor) { u in ShellSheet(store: store, user: u) }
        .confirmationDialog(deleteFor.map { L10n.t("users.delete.title", $0.name) } ?? "", isPresented: Binding(get: { deleteFor != nil }, set: { if !$0 { deleteFor = nil } }), titleVisibility: .visible) {
            if let u = deleteFor {
                Button(L10n.t("users.delete.confirm"), role: .destructive) { store.delete(u, removeHome: removeHome); deleteFor = nil }
                Button(L10n.t("common.cancel"), role: .cancel) { deleteFor = nil }
            }
        } message: { Text(deleteMessage) }
        .confirmationDialog(lockFor.map { L10n.t("users.lock.title", $0.name) } ?? "", isPresented: Binding(get: { lockFor != nil }, set: { if !$0 { lockFor = nil } }), titleVisibility: .visible) {
            if let u = lockFor {
                Button(L10n.t("users.lock.confirm"), role: .destructive) { store.lock(u); lockFor = nil }
                Button(L10n.t("common.cancel"), role: .cancel) { lockFor = nil }
            }
        } message: { Text(L10n.t("users.lock.message")) }
    }

    private var deleteMessage: String {
        guard let u = deleteFor else { return "" }
        var m = L10n.t("users.delete.message")
        if store.protection(for: u) == .system { m += "\n\n" + L10n.t("users.delete.system") }
        return m
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Picker("", selection: $store.tab) { ForEach(UsersStore.Tab.allCases) { Text($0.title).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().frame(width: 220)
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundColor(p.textSecondary)
                TextField(L10n.t("users.search"), text: $store.search).textFieldStyle(.plain).frame(width: 170)
            }
            .padding(.horizontal, 8).padding(.vertical, 4).background(p.card).clipShape(RoundedRectangle(cornerRadius: 6))
            if store.tab == .users { Toggle(L10n.t("users.showSystem"), isOn: $store.showSystem).toggleStyle(.checkbox) }
            Spacer()
            if store.loading || store.busy { ProgressView().controlSize(.small) }
            if let l = store.listing, !l.statusKnown {
                Button { store.loadStatus() } label: { Label(L10n.t("users.status.load"), systemImage: "lock.open") }
                    .buttonStyle(.clickingBorderless).textSelection(.disabled).help(L10n.t("users.status.help"))
            }
            Button { showCreate = true } label: { Label(L10n.t("users.create"), systemImage: "person.badge.plus") }
            Button { store.refresh() } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.clickingBorderless).textSelection(.disabled)
        }
        .padding(.horizontal, 12).padding(.vertical, 8).background(p.backgroundSecondary)
    }

    // MARK: Пользователи

    private func usersList(_ l: UsersListing) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text(L10n.t("users.col.name")).frame(width: 130, alignment: .leading)
                Text(L10n.t("users.col.uid")).frame(width: 56, alignment: .trailing)
                Text(L10n.t("users.col.group")).frame(width: 100, alignment: .leading).padding(.leading, 10)
                Text(L10n.t("users.col.groups")).frame(maxWidth: .infinity, alignment: .leading)
                Text(L10n.t("users.col.shell")).frame(width: 130, alignment: .leading)
                Text(L10n.t("users.col.status")).frame(width: 110, alignment: .leading)
            }
            .font(.caption.weight(.semibold)).foregroundColor(p.textSecondary).padding(.horizontal, 12).padding(.vertical, 5).background(p.backgroundSecondary)
            Rectangle().fill(p.border).frame(height: 1)
            List(selection: $store.selection) {
                ForEach(store.visibleUsers) { u in
                    HStack(spacing: 0) {
                        HStack(spacing: 5) {
                            Image(systemName: u.canLogin ? "person.fill" : "person").font(.system(size: 10)).foregroundColor(u.canLogin ? p.accent : p.textSecondary)
                            Text(verbatim: u.name).lineLimit(1)
                        }.frame(width: 130, alignment: .leading)
                        Text(verbatim: String(u.uid)).frame(width: 56, alignment: .trailing).foregroundColor(p.textSecondary)
                        Text(verbatim: u.primaryGroup).lineLimit(1).frame(width: 100, alignment: .leading).padding(.leading, 10)
                        Text(verbatim: u.groups.joined(separator: ", ")).lineLimit(1).foregroundColor(p.textSecondary).frame(maxWidth: .infinity, alignment: .leading)
                        Text(verbatim: u.shell).lineLimit(1).foregroundColor(p.textSecondary).frame(width: 130, alignment: .leading)
                        statusBadge(u.status).frame(width: 110, alignment: .leading)
                    }
                    .font(.system(size: 12))
                    .tag(u.name)
                    .contentShape(Rectangle())
                    .contextMenu {
                        CopyMenuItem(title: L10n.t("copy.name"), value: u.name)
                        CopyMenuItem(title: L10n.t("copy.uid"), value: String(u.uid))
                        CopyMenuItem(title: L10n.t("copy.home"), value: u.home)
                        CopyMenuItem(title: L10n.t("copy.shell"), value: u.shell)
                    }
                }
            }
            .textSelection(.disabled).listStyle(.plain)
        }
    }

    private func statusBadge(_ s: UserAccount.Status) -> some View {
        let (key, color): (String, Color) = {
            switch s {
            case .active: return ("users.status.active", p.success)
            case .locked: return ("users.status.locked", p.error)
            case .noPassword: return ("users.status.noPassword", p.warning)
            case .unknown: return ("users.status.unknown", p.textSecondary)
            }
        }()
        return Text(L10n.t(key)).font(.caption).foregroundColor(color)
    }

    private func detail(_ u: UserAccount) -> some View {
        let prot = store.protection(for: u)
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(verbatim: u.name).font(.title3.weight(.semibold))
                    Spacer()
                    Button { store.selection = nil } label: { Image(systemName: "xmark") }.buttonStyle(.clickingBorderless).textSelection(.disabled)
                }
                if !u.comment.isEmpty { Text(verbatim: u.comment).foregroundColor(p.textSecondary) }
                field(L10n.t("users.field.uid"), "\(u.uid) / \(u.gid)")
                field(L10n.t("users.field.group"), u.primaryGroup)
                field(L10n.t("users.field.groups"), u.groups.isEmpty ? "—" : u.groups.joined(separator: ", "))
                field(L10n.t("users.field.home"), u.home)
                field(L10n.t("users.field.shell"), u.shell + (u.canLogin ? "" : " · " + L10n.t("users.noLogin")))
                field(L10n.t("users.field.status"), L10n.t("users.status.\(u.status == .noPassword ? "noPassword" : u.status.rawValue)"))
                if prot == .ownLogin { Label(L10n.t("users.protect.own"), systemImage: "info.circle").font(.caption).foregroundColor(p.textSecondary) }
                if prot == .root { Label(L10n.t("users.protect.root"), systemImage: "info.circle").font(.caption).foregroundColor(p.textSecondary) }
                Divider()
                Button { groupsFor = u } label: { Label(L10n.t("users.action.groups"), systemImage: "person.2") }
                Button { shellFor = u } label: { Label(L10n.t("users.action.shell"), systemImage: "terminal") }
                if u.status == .locked {
                    Button { store.unlock(u) } label: { Label(L10n.t("users.action.unlock"), systemImage: "lock.open") }
                } else {
                    Button { lockFor = u } label: { Label(L10n.t("users.action.lock"), systemImage: "lock") }.disabled(prot == .root || prot == .ownLogin)
                }
                Button(role: .destructive) { removeHome = false; deleteFor = u } label: { Label(L10n.t("users.action.delete"), systemImage: "trash") }
                    .disabled(prot == .root || prot == .ownLogin)
            }.padding(14)
        }
        .background(p.card)
    }

    private func field(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(.caption).foregroundColor(p.textSecondary)
            Text(verbatim: v).font(.callout).textSelection(.enabled)
        }
    }

    // MARK: Группы

    private var groupsList: some View {
        List {
            ForEach(store.visibleGroups) { g in
                HStack {
                    Text(verbatim: g.name).frame(width: 180, alignment: .leading)
                    Text(verbatim: String(g.gid)).foregroundColor(p.textSecondary).frame(width: 70, alignment: .trailing)
                    Text(verbatim: g.members.joined(separator: ", ")).foregroundColor(p.textSecondary).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                }.font(.system(size: 12))
            }
        }.listStyle(.plain)
    }
}

// MARK: - Листы

struct CreateUserSheet: View {
    @ObservedObject var store: UsersStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var comment = ""
    @State private var shell = "/bin/bash"
    @State private var home = true
    @State private var groups: Set<String> = []

    private var shells: [String] { store.listing?.shells.filter { $0.hasPrefix("/") } ?? ["/bin/bash"] }
    private var valid: Bool { ShellQuote.isAccountName(name) && !(store.listing?.users.contains { $0.name == name } ?? false) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("users.create.title")).font(.headline)
            TextField(L10n.t("users.create.name"), text: $name).textFieldStyle(.roundedBorder)
            if !name.isEmpty && !valid { Text(L10n.t(store.listing?.users.contains { $0.name == name } == true ? "users.create.exists" : "users.create.badName")).font(.caption).foregroundColor(.red) }
            TextField(L10n.t("users.create.comment"), text: $comment).textFieldStyle(.roundedBorder)
            Picker(L10n.t("users.create.shell"), selection: $shell) { ForEach(shells, id: \.self) { Text(verbatim: $0).tag($0) } }
            Toggle(L10n.t("users.create.home"), isOn: $home)
            Text(L10n.t("users.create.groups")).font(.caption)
            GroupPicker(all: store.listing?.groups.map(\.name) ?? [], selection: $groups).frame(height: 140)
            Text(L10n.t("users.create.noPassword")).font(.caption).foregroundColor(.secondary)
            HStack {
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("users.create.apply")) {
                    store.create(name: name, shell: shell, groups: groups.sorted(), home: home, comment: comment)
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }
        .padding(20).frame(width: 440)
        .onAppear { if !shells.contains(shell), let f = shells.first { shell = f } }
    }
}

struct GroupPicker: View {
    let all: [String]
    @Binding var selection: Set<String>
    @State private var filter = ""

    var body: some View {
        VStack(spacing: 4) {
            TextField(L10n.t("users.groups.filter"), text: $filter).textFieldStyle(.roundedBorder)
            List {
                ForEach(all.filter { filter.isEmpty || $0.localizedCaseInsensitiveContains(filter) }, id: \.self) { g in
                    Toggle(isOn: Binding(get: { selection.contains(g) }, set: { on in if on { selection.insert(g) } else { selection.remove(g) } })) {
                        Text(verbatim: g)
                    }.toggleStyle(.checkbox)
                }
            }.listStyle(.bordered)
        }
    }
}

struct GroupsSheet: View {
    @ObservedObject var store: UsersStore
    let user: UserAccount
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<String> = []

    private let privileged = ["sudo", "wheel", "admin", "root", "docker"]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("users.groups.title", user.name)).font(.headline)
            Text(L10n.t("users.groups.hint", user.primaryGroup)).font(.caption).foregroundColor(.secondary)
            GroupPicker(all: (store.listing?.groups.map(\.name) ?? []).filter { $0 != user.primaryGroup }, selection: $selection).frame(height: 260)
            let removed = Set(user.groups).subtracting(selection).intersection(privileged)
            let added = selection.subtracting(user.groups).intersection(privileged)
            if !removed.isEmpty { Label(L10n.t("users.groups.removePriv", removed.sorted().joined(separator: ", ")), systemImage: "exclamationmark.triangle").font(.caption).foregroundColor(.orange) }
            if !added.isEmpty { Label(L10n.t("users.groups.addPriv", added.sorted().joined(separator: ", ")), systemImage: "exclamationmark.triangle").font(.caption).foregroundColor(.orange) }
            HStack {
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("users.groups.apply")) { store.setGroups(user, groups: selection.sorted()); dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(selection == Set(user.groups))
            }
        }
        .padding(20).frame(width: 400)
        .onAppear { selection = Set(user.groups) }
    }
}

struct ShellSheet: View {
    @ObservedObject var store: UsersStore
    let user: UserAccount
    @Environment(\.dismiss) private var dismiss
    @State private var shell = ""

    var body: some View {
        let shells = store.listing?.shells ?? []
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("users.shell.title", user.name)).font(.headline)
            Picker(L10n.t("users.create.shell"), selection: $shell) {
                ForEach(shells, id: \.self) { Text(verbatim: $0).tag($0) }
            }
            Text(L10n.t("users.shell.hint")).font(.caption).foregroundColor(.secondary)
            HStack {
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("users.shell.apply")) { store.setShell(user, shell: shell); dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(shell == user.shell || shell.isEmpty)
            }
        }
        .padding(20).frame(width: 380)
        .onAppear { shell = user.shell }
    }
}
