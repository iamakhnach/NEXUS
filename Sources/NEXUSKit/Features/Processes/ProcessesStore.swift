import Foundation
import Combine

public enum ProcessSort: String, CaseIterable { case cpu, memory, pid, name, user, elapsed }

@MainActor
public final class ProcessesStore: ObservableObject {
    @Published public private(set) var snapshot: ProcessSnapshot?
    @Published public private(set) var error: String?
    @Published public private(set) var updatedAt: Date?
    @Published public var filter = ""
    @Published public var userFilter: String?
    @Published public var sort: ProcessSort = .cpu
    @Published public var ascending = false
    @Published public var selection: Int?
    @Published public private(set) var details: ProcessDetails?
    @Published public private(set) var detailsError: String?
    @Published public var notice: String?
    @Published public var interval: Double = 3 { didSet { restartIfRunning() } }
    @Published public var paused = false
    @Published public private(set) var unsupported = false
    @Published public private(set) var myUID: Int?

    private let runner: AdminRunner
    private let privileged: PrivilegedExecutor
    private let connection: ServerConnection
    private var loop: Task<Void, Never>?
    private var running = false
    /// Данные устарели, если очередной замер не удался.
    @Published public private(set) var stale = false

    public static let intervals: [Double] = [2, 3, 5, 10]

    init(runner: AdminRunner, privileged: PrivilegedExecutor, connection: ServerConnection) {
        self.runner = runner; self.privileged = privileged; self.connection = connection
    }

    // MARK: Опрос (идёт только пока экран открыт)

    public func start() {
        running = true
        guard loop == nil else { return }
        loop = Task { [weak self] in
            guard let self else { return }
            self.myUID = await self.runner.currentUID()
            while !Task.isCancelled {
                if !self.paused { await self.refreshOnce() }
                try? await Task.sleep(nanoseconds: UInt64(self.interval * 1_000_000_000))
            }
        }
    }

    public func stop() {
        running = false
        loop?.cancel()
        loop = nil
    }

    private func restartIfRunning() {
        guard running else { return }
        loop?.cancel(); loop = nil
        start()
    }

    public func refreshOnce() async {
        guard connection.state == .connected else { return }
        do {
            let r = try await runner.run(ProcessScript.snapshot(gapSeconds: 1), timeout: 25)
            guard r.ok || !r.stdout.isEmpty else { throw AdminError.failed(r.message) }
            guard let s = ProcessParser.parse(r.stdout) else {
                unsupported = true
                error = L10n.t("proc.error.unsupported")
                return
            }
            unsupported = false
            snapshot = s
            updatedAt = Date()
            error = nil
            stale = false
            if let sel = selection, !s.rows.contains(where: { $0.pid == sel }) { selection = nil; details = nil }
        } catch is CancellationError {
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            stale = true
        }
    }

    // MARK: Отображение

    public var users: [String] { Array(Set(snapshot?.rows.map(\.user) ?? [])).sorted() }

    public var visibleRows: [ProcessRow] {
        guard let s = snapshot else { return [] }
        var rows = s.rows
        if let u = userFilter { rows = rows.filter { $0.user == u } }
        if !filter.isEmpty {
            rows = rows.filter { $0.name.localizedCaseInsensitiveContains(filter) || String($0.pid) == filter || $0.user.localizedCaseInsensitiveContains(filter) }
        }
        let asc = ascending
        func ord<T: Comparable>(_ a: T, _ b: T) -> Bool { asc ? a < b : a > b }
        switch sort {
        case .cpu: rows.sort { $0.cpu != $1.cpu ? ord($0.cpu, $1.cpu) : $0.pid < $1.pid }
        case .memory: rows.sort { $0.rssBytes != $1.rssBytes ? ord($0.rssBytes, $1.rssBytes) : $0.pid < $1.pid }
        case .pid: rows.sort { ord($0.pid, $1.pid) }
        case .name: rows.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == (asc ? .orderedAscending : .orderedDescending) }
        case .user: rows.sort { $0.user != $1.user ? (asc ? $0.user < $1.user : $0.user > $1.user) : $0.pid < $1.pid }
        case .elapsed: rows.sort { ord($0.elapsed ?? 0, $1.elapsed ?? 0) }
        }
        return rows
    }

    public func toggleSort(_ key: ProcessSort) {
        if sort == key { ascending.toggle() } else { sort = key; ascending = (key == .name || key == .user || key == .pid) }
    }

    public var selectedRow: ProcessRow? { snapshot?.rows.first { $0.pid == selection } }

    // MARK: Подробности

    public func loadDetails(pid: Int) {
        details = nil
        detailsError = nil
        Task {
            do {
                let r = try await runner.run(ProcessScript.details(pid: pid))
                guard selection == pid else { return }
                if let d = ProcessParser.parseDetails(r.stdout, pid: pid) { details = d } else { detailsError = L10n.t("proc.details.gone") }
            } catch { detailsError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
        }
    }

    // MARK: Завершение

    public enum KillRisk: Equatable {
        case none
        /// Процесс другого пользователя: нужны права администратора.
        case needsAdmin
        /// Процесс текущего SSH-сеанса: завершение разорвёт подключение к серверу.
        case ownSession
        /// PID 1 и ядро: завершать нельзя.
        case forbidden
    }

    public func risk(for row: ProcessRow) -> KillRisk {
        if row.pid <= 1 || row.ppid == 0 && row.pid <= 2 { return .forbidden }
        if snapshot?.sessionPIDs.contains(row.pid) == true { return .ownSession }
        if let me = myUID, me != 0, row.uid != me { return .needsAdmin }
        return .none
    }

    /// Завершает процесс. Вызывается только после подтверждения в интерфейсе.
    public func terminate(_ row: ProcessRow, force: Bool) {
        let risk = risk(for: row)
        guard risk != .forbidden else { notice = L10n.t("proc.error.forbidden"); return }
        let script = ProcessScript.kill(pid: row.pid, force: force)
        let name = row.name
        let done: (Result<AdminOutput, Error>) -> Void = { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let out):
                self.notice = out.ok ? L10n.t(force ? "proc.killed" : "proc.terminated", name, row.pid) : out.message
            case .failure(let e):
                self.notice = (e as? LocalizedError)?.errorDescription ?? e.localizedDescription
            }
            Task { await self.refreshOnce() }
        }
        if risk == .needsAdmin {
            privileged.run(title: L10n.t(force ? "proc.sudo.kill" : "proc.sudo.term", name, row.pid), script: script, completion: done)
        } else {
            Task {
                do {
                    let out = try await runner.run(script)
                    if !out.ok, out.stderr.lowercased().contains("not permitted") {
                        privileged.run(title: L10n.t(force ? "proc.sudo.kill" : "proc.sudo.term", name, row.pid), script: script, completion: done)
                    } else { done(.success(out)) }
                } catch { done(.failure(error)) }
            }
        }
    }
}
