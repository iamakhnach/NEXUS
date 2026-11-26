import Foundation
import Combine

/// То, что пользователь вводит в редакторе задачи.
public struct TaskDraft: Equatable {
    public var id: String?
    public var name = ""
    public var mechanism: TaskMechanism = .cron
    public var schedule = ScheduleSpec()
    public var command = ""
    public var enabled = true

    public init() {}

    public init(task: ScheduledTask) {
        id = task.meta.id; name = task.meta.name; mechanism = task.meta.mechanism
        schedule = task.meta.schedule; command = task.meta.command; enabled = task.enabled
    }

    public var validationError: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return L10n.t("sched.error.name") }
        if command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return L10n.t("sched.error.command") }
        return schedule.validationError
    }
}

@MainActor
public final class SchedulerStore: ObservableObject {
    @Published public private(set) var listing: SchedulerListing?
    @Published public private(set) var loading = false
    @Published public private(set) var error: String?
    @Published public var notice: String?
    @Published public var selection: String?
    @Published public private(set) var output: String?
    @Published public private(set) var busy = false

    private let runner: AdminRunner
    private let privileged: PrivilegedExecutor
    private let connection: ServerConnection

    init(runner: AdminRunner, privileged: PrivilegedExecutor, connection: ServerConnection) {
        self.runner = runner; self.privileged = privileged; self.connection = connection
    }

    public var selectedTask: ScheduledTask? { listing?.tasks.first { $0.id == selection } }

    /// Рекомендуемый механизм: systemd-таймер, если есть systemd (надёжнее при перезагрузках), иначе cron.
    /// Cron не требует прав администратора, поэтому по умолчанию выбран он, а таймер — по желанию.
    public var recommended: TaskMechanism { listing?.cronAvailable == false && listing?.systemd == true ? .timer : .cron }

    public func refresh() {
        guard connection.state == .connected else { return }
        loading = true
        Task {
            defer { loading = false }
            do { listing = try await fetch(); error = nil } catch { self.error = describe(error) }
        }
    }

    private func describe(_ e: Error) -> String { (e as? LocalizedError)?.errorDescription ?? e.localizedDescription }

    private func fetch() async throws -> SchedulerListing {
        let r = try await runner.run(SchedulerScript.list(), timeout: 30)
        guard let l = SchedulerParser.parse(r.stdout) else { throw AdminError.failed(r.message) }
        return l
    }

    public func select(_ id: String?) {
        selection = id
        output = nil
        if let id { loadOutput(id) }
    }

    public func loadOutput(_ id: String) {
        guard let home = listing?.home, let script = SchedulerScript.lastOutput(id: id, home: home) else { return }
        Task {
            if let r = try? await runner.run(script), selection == id {
                output = r.stdout.isEmpty ? L10n.t("sched.output.none") : r.stdout
            }
        }
    }

    // MARK: Создание и изменение

    /// Сохраняет задачу. Для cron строка crontab меняется только при совпадении контрольной суммы,
    /// остальные строки crontab не затрагиваются. Результат передаётся в `completion`.
    public func save(_ draft: TaskDraft, completion: @escaping (Bool) -> Void) {
        if let e = draft.validationError { notice = e; completion(false); return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let cur = try await fetch()
                let id = draft.id ?? TaskID.make()
                let old = cur.tasks.first { $0.id == id }
                let created = old?.meta.created ?? Date()
                let meta = ManagedTaskMeta(id: id, name: draft.name.trimmingCharacters(in: .whitespaces), mechanism: draft.mechanism,
                                           schedule: draft.schedule, command: draft.command, created: created)
                if meta.mechanism == .cron, !cur.cronAvailable { throw AdminError.unsupported(L10n.t("sched.error.noCron")) }
                if meta.mechanism == .timer, !cur.systemd { throw AdminError.unsupported(L10n.t("sched.error.noSystemd")) }

                let w = try await runner.run(try SchedulerScript.writeFiles(meta: meta, home: cur.home))
                guard w.ok else { throw AdminError.failed(w.message) }

                // Если механизм сменился — сначала убираем старую запись.
                if let old, old.meta.mechanism != meta.mechanism { try await removeSchedule(old, listing: cur) }
                switch meta.mechanism {
                case .cron:
                    let latest = old?.meta.mechanism == .timer ? try await fetch() : cur
                    let script = "\(cur.home)/\(SchedulerScript.directory)/\(id).sh"
                    let table = CronTable(text: latest.crontabText).upserting(id: id, expression: meta.schedule.cronExpression ?? "", scriptPath: script, enabled: draft.enabled)
                    let r = try await runner.run(SchedulerScript.writeCrontab(table, expectChecksum: latest.crontabChecksum))
                    guard r.ok else { throw AdminError.failed(r.exitCode == 3 ? L10n.t("sched.error.changed") : r.message) }
                case .timer:
                    guard let script = SchedulerScript.installTimer(meta: meta, home: cur.home, login: cur.login, enabled: draft.enabled) else {
                        throw AdminError.failed(L10n.t("sched.error.badTask"))
                    }
                    try await runPrivilegedAndWait(L10n.t("sched.sudo.install", meta.name), script)
                }
                notice = L10n.t(old == nil ? "sched.created" : "sched.updated", meta.name)
                selection = id
                listing = try await fetch()
                completion(true)
            } catch {
                notice = describe(error)
                completion(false)
            }
        }
    }

    private func removeSchedule(_ task: ScheduledTask, listing cur: SchedulerListing) async throws {
        switch task.meta.mechanism {
        case .cron:
            let latest = try await fetch()
            guard latest.crontabText.contains(CronTable.marker(task.id)) else { return }
            let table = CronTable(text: latest.crontabText).removing(id: task.id)
            let r = try await runner.run(SchedulerScript.writeCrontab(table, expectChecksum: latest.crontabChecksum))
            guard r.ok else { throw AdminError.failed(r.exitCode == 3 ? L10n.t("sched.error.changed") : r.message) }
        case .timer:
            guard let s = SchedulerScript.removeTimer(id: task.id) else { return }
            try await runPrivilegedAndWait(L10n.t("sched.sudo.remove", task.meta.name), s)
        }
    }

    /// Ждёт завершения действия с правами администратора (включая окно ввода пароля).
    private func runPrivilegedAndWait(_ title: String, _ script: String) async throws {
        let out: AdminOutput = try await withCheckedThrowingContinuation { cont in
            privileged.run(title: title, script: script) { cont.resume(with: $0) }
        }
        guard out.ok else { throw AdminError.failed(out.message) }
    }

    public func delete(_ task: ScheduledTask) {
        busy = true
        Task {
            defer { busy = false }
            do {
                let cur = try await fetch()
                try await removeSchedule(task, listing: cur)
                if let s = SchedulerScript.removeFiles(id: task.id, home: cur.home) { _ = try await runner.run(s) }
                notice = L10n.t("sched.deleted", task.meta.name)
                if selection == task.id { selection = nil }
                listing = try await fetch()
            } catch { notice = describe(error) }
        }
    }

    public func setEnabled(_ task: ScheduledTask, _ enabled: Bool) {
        busy = true
        Task {
            defer { busy = false }
            do {
                switch task.meta.mechanism {
                case .cron:
                    let cur = try await fetch()
                    let script = "\(cur.home)/\(SchedulerScript.directory)/\(task.id).sh"
                    let table = CronTable(text: cur.crontabText).upserting(id: task.id, expression: task.meta.schedule.cronExpression ?? "", scriptPath: script, enabled: enabled)
                    let r = try await runner.run(SchedulerScript.writeCrontab(table, expectChecksum: cur.crontabChecksum))
                    guard r.ok else { throw AdminError.failed(r.exitCode == 3 ? L10n.t("sched.error.changed") : r.message) }
                case .timer:
                    guard let s = SchedulerScript.setTimerEnabled(id: task.id, enabled: enabled) else { return }
                    try await runPrivilegedAndWait(L10n.t(enabled ? "sched.sudo.resume" : "sched.sudo.pause", task.meta.name), s)
                }
                notice = L10n.t(enabled ? "sched.resumed" : "sched.paused", task.meta.name)
                listing = try await fetch()
            } catch { notice = describe(error) }
        }
    }

    public func runNow(_ task: ScheduledTask) {
        guard let home = listing?.home, let script = SchedulerScript.runNow(id: task.id, home: home) else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let r = try await runner.run(script, timeout: 300)
                let code = Int(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
                notice = code == 0 ? L10n.t("sched.run.ok", task.meta.name) : L10n.t("sched.run.fail", task.meta.name, code)
                listing = try await fetch()
                if selection == task.id { loadOutput(task.id) }
            } catch { notice = describe(error) }
        }
    }
}
