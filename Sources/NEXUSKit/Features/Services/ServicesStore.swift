import Foundation
import Combine

@MainActor
public final class ServicesStore: ObservableObject {
    @Published public private(set) var units: [ServiceUnit] = []
    @Published public private(set) var systemd: Bool?
    @Published public private(set) var loading = false
    @Published public private(set) var error: String?
    @Published public var filter: ServiceFilter = .all
    @Published public var search = ""
    @Published public var selection: String?
    @Published public private(set) var details: ServiceDetails?
    @Published public private(set) var journal: String?
    @Published public private(set) var journalLoading = false
    @Published public var notice: String?
    @Published public private(set) var busyUnit: String?
    /// Служба, к которой нужно перейти после открытия экрана (из раздела «Процессы»).
    @Published public var pendingFocus: String?

    private let runner: AdminRunner
    private let privileged: PrivilegedExecutor
    private let connection: ServerConnection

    init(runner: AdminRunner, privileged: PrivilegedExecutor, connection: ServerConnection) {
        self.runner = runner; self.privileged = privileged; self.connection = connection
    }

    public var visible: [ServiceUnit] {
        units.filter { filter.matches($0) && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.description.localizedCaseInsensitiveContains(search)) }
    }

    public func counts() -> (all: Int, active: Int, inactive: Int, failed: Int) {
        (units.count, units.filter { ServiceFilter.active.matches($0) }.count, units.filter { ServiceFilter.inactive.matches($0) }.count, units.filter(\.isFailed).count)
    }

    public func refresh() {
        guard connection.state == .connected else { return }
        loading = true
        Task {
            defer { loading = false }
            do {
                let r = try await runner.run(ServicesScript.list(), timeout: 30)
                guard let l = ServicesParser.parseList(r.stdout) else { throw AdminError.failed(r.message) }
                systemd = l.systemd
                units = l.units
                error = nil
                if let f = pendingFocus { focus(f) }
            } catch { self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
        }
    }

    /// Переход к службе (например, из подробностей процесса): показывает её в списке и выбирает.
    public func focus(_ unit: String) {
        pendingFocus = nil
        guard units.contains(where: { $0.name == unit }) else { pendingFocus = unit; return }
        filter = .all
        search = ""
        select(unit)
    }

    public func select(_ name: String?) {
        selection = name
        details = nil
        journal = nil
        guard let name else { return }
        Task {
            if let r = try? await runner.run(ServicesScript.details(unit: name)), selection == name {
                details = ServicesParser.parseDetails(r.stdout)
            }
        }
    }

    public func loadJournal(lines: Int = 200) {
        guard let name = selection else { return }
        journalLoading = true
        Task {
            defer { journalLoading = false }
            do {
                let r = try await runner.run(ServicesScript.journal(unit: name, lines: lines), timeout: 30)
                guard selection == name else { return }
                var text = r.stdout
                if text.contains("not seeing messages from other users") || text.contains("No journal files") || (text.isEmpty && !r.ok) {
                    text = L10n.t("services.journal.noAccess")
                }
                journal = text.isEmpty ? L10n.t("services.journal.empty") : text
            } catch { journal = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
        }
    }

    /// Журнал с правами администратора (если обычному пользователю журнал недоступен).
    public func loadJournalPrivileged() {
        guard let name = selection else { return }
        privileged.run(title: L10n.t("services.journal.sudo", name), script: ServicesScript.journal(unit: name, lines: 200)) { [weak self] r in
            if case .success(let o) = r { self?.journal = o.stdout.isEmpty ? L10n.t("services.journal.empty") : o.stdout }
            else if case .failure(let e) = r { self?.notice = e.localizedDescription }
        }
    }

    public func perform(_ action: ServiceAction, on unit: ServiceUnit) {
        guard ShellQuote.isUnitName(unit.name) else { notice = L10n.t("services.error.badName"); return }
        busyUnit = unit.name
        privileged.run(title: L10n.t("services.sudo.title", action.title, unit.name), script: ServicesScript.action(action, unit: unit.name)) { [weak self] result in
            guard let self else { return }
            self.busyUnit = nil
            switch result {
            case .success(let out): self.notice = out.ok ? L10n.t("services.done", action.title, unit.name) : out.message
            case .failure(let e): self.notice = (e as? LocalizedError)?.errorDescription ?? e.localizedDescription
            }
            self.refresh()
            if self.selection == unit.name { self.select(unit.name) }
        }
    }
}
