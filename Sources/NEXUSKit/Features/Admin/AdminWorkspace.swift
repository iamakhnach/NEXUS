import SwiftUI
import Combine

/// Выполнение действий с повышением прав и запрос пароля sudo.
/// Пароль вводится в окно на одно действие, передаётся серверу в stdin и нигде не сохраняется.
@MainActor
public final class PrivilegedExecutor: ObservableObject {
    public struct Pending: Identifiable {
        public let id = UUID()
        public let title: String
        let script: String
        let completion: (Result<AdminOutput, Error>) -> Void
    }

    @Published public var pending: Pending?
    @Published public private(set) var passwordError: String?
    @Published public private(set) var busy = false
    public let runner: AdminRunner

    public init(runner: AdminRunner) { self.runner = runner }

    /// Запускает скрипт с правами администратора. Если нужен пароль, открывается окно ввода.
    public func run(title: String, script: String, completion: @escaping (Result<AdminOutput, Error>) -> Void) {
        Task {
            busy = true
            defer { busy = false }
            do {
                completion(.success(try await runner.runPrivileged(script)))
            } catch AdminError.needsPassword {
                passwordError = nil
                pending = Pending(title: title, script: script, completion: completion)
            } catch {
                completion(.failure(error))
            }
        }
    }

    public func submit(password: String) {
        guard let p = pending, !busy else { return }
        Task {
            busy = true
            defer { busy = false }
            do {
                let out = try await runner.runPrivileged(p.script, password: password)
                pending = nil
                passwordError = nil
                p.completion(.success(out))
            } catch AdminError.wrongPassword {
                passwordError = AdminError.wrongPassword.errorDescription
            } catch {
                pending = nil
                p.completion(.failure(error))
            }
        }
    }

    /// То же, что `run`, но с ожиданием результата (включая окно пароля).
    public func runAndWait(title: String, script: String) async throws -> AdminOutput {
        try await withCheckedThrowingContinuation { cont in
            run(title: title, script: script) { cont.resume(with: $0) }
        }
    }

    public func cancelPending() {
        pending = nil
        passwordError = nil
    }
}

struct PasswordSheet: View {
    @ObservedObject var executor: PrivilegedExecutor
    let pending: PrivilegedExecutor.Pending
    @State private var password = ""
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        VStack(alignment: .leading, spacing: 12) {
            Label(L10n.t("admin.sudo.title"), systemImage: "lock.shield").font(.headline)
            Text(pending.title).font(.callout)
            Text(L10n.t("admin.sudo.hint")).font(.caption).foregroundColor(p.textSecondary)
            SecureField(L10n.t("admin.sudo.password"), text: $password, onCommit: submit)
                .textFieldStyle(.roundedBorder).frame(width: 340)
            if let e = executor.passwordError { Text(e).font(.caption).foregroundColor(p.error) }
            HStack {
                if executor.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(L10n.t("common.cancel")) { password = ""; executor.cancelPending() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("admin.sudo.run"), action: submit).keyboardShortcut(.defaultAction).disabled(password.isEmpty || executor.busy)
            }
        }
        .padding(20)
        .onDisappear { password = "" }
    }

    private func submit() {
        guard !password.isEmpty else { return }
        let pw = password
        password = ""
        executor.submit(password: pw)
    }
}

extension View {
    /// Окно запроса пароля sudo для действий этого экрана.
    func privilegePrompt(_ executor: PrivilegedExecutor) -> some View {
        sheet(item: Binding(get: { executor.pending }, set: { if $0 == nil { executor.cancelPending() } })) { p in
            PasswordSheet(executor: executor, pending: p)
        }
    }
}

/// Состояние разделов управления для каждого сервера: переживает смену раздела.
@MainActor
public final class AdminWorkspace: ObservableObject {
    private let connections: ConnectionManager
    private var bundles: [UUID: AdminBundle] = [:]
    /// Ожидаемая потеря связи (перезагрузка/выключение): сервер, на сколько секунд.
    public var onExpectedLoss: ((UUID, TimeInterval) -> Void)?

    public init(connections: ConnectionManager) { self.connections = connections }

    public func bundle(for connection: ServerConnection) -> AdminBundle {
        if let b = bundles[connection.id] { return b }
        let b = AdminBundle(connection: connection)
        b.power.onExpectedLoss = { [weak self] id, secs in self?.onExpectedLoss?(id, secs) }
        bundles[connection.id] = b
        return b
    }

    public func removeServer(_ id: UUID) {
        bundles[id]?.shutdown()
        bundles[id] = nil
    }

    public func shutdown() { bundles.values.forEach { $0.shutdown() } }
}

@MainActor
public final class AdminBundle {
    public let runner: AdminRunner
    public let executor: PrivilegedExecutor
    public let processes: ProcessesStore
    public let network: NetworkStore
    public let services: ServicesStore
    public let users: UsersStore
    public let scheduler: SchedulerStore
    public let power: PowerStore
    public let ai: AIStore
    public let studio: AIStudioStore
    public let instances: AIInstanceController
    public let monitor: AIServerMonitorStore
    public let launches: AILaunchStore
    public let telemetry: AIInstanceTelemetryStore
    public let alerts = AIAlertCenter()

    init(connection: ServerConnection) {
        let r = AdminRunner(executor: connection)
        let e = PrivilegedExecutor(runner: r)
        runner = r
        executor = e
        let services = ServicesStore(runner: r, privileged: e, connection: connection)
        self.services = services
        processes = ProcessesStore(runner: r, privileged: e, connection: connection)
        network = NetworkStore(runner: r, connection: connection)
        users = UsersStore(runner: r, privileged: e, connection: connection)
        scheduler = SchedulerStore(runner: r, privileged: e, connection: connection)
        power = PowerStore(privileged: e, connection: connection)
        ai = AIStore(runner: r, privileged: e, connection: connection)
        let sid = connection.id.uuidString.lowercased()
        let studio = AIStudioStore(serverID: connection.id, serverHost: connection.profile.host,
                                   storeURL: AppPaths.supportDirectory().appendingPathComponent("ai-studio-\(sid).json"),
                                   legacyURL: AppPaths.supportDirectory().appendingPathComponent("ai-\(sid).json"))
        self.studio = studio
        instances = AIInstanceController(studio: studio, runner: r, connection: connection)
        monitor = AIServerMonitorStore(runner: r, connection: connection)
        launches = AILaunchStore(url: AppPaths.supportDirectory().appendingPathComponent("ai-launches-\(sid).json"))
        instances.launches = launches
        telemetry = AIInstanceTelemetryStore(studio: studio, runner: r, connection: connection)
    }

    func shutdown() {
        processes.stop(); network.stop(); ai.stop(); instances.stopPolling(); monitor.stop(); telemetry.stop()
    }
}
