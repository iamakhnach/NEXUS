import Foundation
import Combine

@MainActor
public final class UsersStore: ObservableObject {
    public enum Tab: String, CaseIterable, Identifiable {
        case users, groups
        public var id: String { rawValue }
        public var title: String { L10n.t("users.tab.\(rawValue)") }
    }

    @Published public private(set) var listing: UsersListing?
    @Published public private(set) var loading = false
    @Published public private(set) var error: String?
    @Published public var search = ""
    @Published public var tab: Tab = .users
    @Published public var showSystem = false
    @Published public var selection: String?
    @Published public var notice: String?
    @Published public private(set) var busy = false

    private let runner: AdminRunner
    private let privileged: PrivilegedExecutor
    private let connection: ServerConnection
    private var statusOutput: String?

    init(runner: AdminRunner, privileged: PrivilegedExecutor, connection: ServerConnection) {
        self.runner = runner; self.privileged = privileged; self.connection = connection
    }

    /// Пользователь, под которым приложение подключено: его нельзя блокировать и удалять.
    public var loginName: String { connection.profile.username }

    public var visibleUsers: [UserAccount] {
        (listing?.users ?? []).filter { u in
            (showSystem || !u.isSystem || u.name == "root")
                && (search.isEmpty || u.name.localizedCaseInsensitiveContains(search) || u.comment.localizedCaseInsensitiveContains(search) || String(u.uid) == search)
        }
    }

    public var visibleGroups: [GroupInfo] {
        (listing?.groups ?? []).filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
    }

    public var selectedUser: UserAccount? { listing?.users.first { $0.name == selection } }

    public func refresh() {
        guard connection.state == .connected else { return }
        loading = true
        Task {
            defer { loading = false }
            do {
                let r = try await runner.run(UsersScript.list())
                // Статус учётных записей — только если права есть без пароля (иначе спросим по кнопке).
                if let st = try? await runner.runPrivileged(UsersScript.status()), st.ok { statusOutput = st.stdout }
                guard let l = UsersParser.parse(r.stdout, statusOutput: statusOutput) else { throw AdminError.failed(r.message) }
                listing = l
                error = nil
            } catch { self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
        }
    }

    /// Показать блокировку/пароль учётных записей (нужны права; пароль sudo спрашивается один раз для этого действия).
    public func loadStatus() {
        privileged.run(title: L10n.t("users.sudo.status"), script: UsersScript.status()) { [weak self] r in
            guard let self else { return }
            if case .success(let o) = r, o.ok { self.statusOutput = o.stdout; self.refresh() }
            else if case .failure(let e) = r { self.notice = e.localizedDescription }
        }
    }

    // MARK: Защита от опасных действий

    public enum Protection: Equatable { case none, root, ownLogin, system }

    public func protection(for u: UserAccount) -> Protection {
        if u.uid == 0 || u.name == "root" { return .root }
        if u.name == loginName { return .ownLogin }
        if u.isSystem { return .system }
        return .none
    }

    // MARK: Действия

    private func apply(_ title: String, _ script: String?, success: String) {
        guard let script else { notice = L10n.t("users.error.badInput"); return }
        busy = true
        privileged.run(title: title, script: script) { [weak self] result in
            guard let self else { return }
            self.busy = false
            switch result {
            case .success(let o): self.notice = o.ok ? success : o.message
            case .failure(let e): self.notice = (e as? LocalizedError)?.errorDescription ?? e.localizedDescription
            }
            self.refresh()
        }
    }

    public func create(name: String, shell: String, groups: [String], home: Bool, comment: String) {
        apply(L10n.t("users.sudo.create", name), UsersScript.create(name: name, shell: shell, groups: groups, home: home, comment: comment),
              success: L10n.t("users.created", name))
    }

    public func setGroups(_ u: UserAccount, groups: [String]) {
        apply(L10n.t("users.sudo.groups", u.name), UsersScript.setGroups(name: u.name, groups: groups), success: L10n.t("users.groupsChanged", u.name))
    }

    public func setShell(_ u: UserAccount, shell: String) {
        apply(L10n.t("users.sudo.shell", u.name), UsersScript.setShell(name: u.name, shell: shell), success: L10n.t("users.shellChanged", u.name))
    }

    public func lock(_ u: UserAccount) {
        guard protection(for: u) != .root, protection(for: u) != .ownLogin else { notice = L10n.t("users.error.protected"); return }
        apply(L10n.t("users.sudo.lock", u.name), UsersScript.lock(name: u.name), success: L10n.t("users.locked", u.name))
    }

    public func unlock(_ u: UserAccount) {
        apply(L10n.t("users.sudo.unlock", u.name), UsersScript.unlock(name: u.name), success: L10n.t("users.unlocked", u.name))
    }

    public func delete(_ u: UserAccount, removeHome: Bool) {
        guard protection(for: u) != .root, protection(for: u) != .ownLogin else { notice = L10n.t("users.error.protected"); return }
        apply(L10n.t("users.sudo.delete", u.name), UsersScript.delete(name: u.name, removeHome: removeHome), success: L10n.t("users.deleted", u.name))
        if selection == u.name { selection = nil }
    }
}
