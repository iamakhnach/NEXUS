import SwiftUI
import Combine

/// Выполнение действий с повышением прав и запрос пароля sudo.
/// Пароль вводится в окно и передаётся серверу в stdin. С отметкой «Запомнить» он сохраняется в Keychain,
/// и следующие действия на этом сервере выполняются без окна; без отметки — спрашивается каждый раз.
@MainActor
public final class PrivilegedExecutor: ObservableObject {
    public struct Pending: Identifiable {
        public let id: UUID
        public let title: String
        let script: String
        let timeout: TimeInterval
        /// Долгая команда: после проверки пароля окно закрывается, а команда продолжает выполняться в фоне.
        let inBackground: Bool
        /// Сообщает ожидающему, что запрос отменён и результата не будет.
        let cancelled: (() -> Void)?
        let completion: (Result<AdminOutput, Error>) -> Void
    }

    @Published public var pending: Pending?
    @Published public private(set) var passwordError: String?
    @Published public private(set) var busy = false
    /// Идёт проверка введённого пароля (окно пароля открыто).
    @Published public private(set) var submitting = false
    public let runner: AdminRunner
    private var abandoned: Set<UUID> = []

    public init(runner: AdminRunner) { self.runner = runner }

    /// Для экранов без выбранного сервера: запросов пароля у него не бывает.
    static let idle = PrivilegedExecutor(runner: AdminRunner(executor: NullExecutor()))

    /// Запускает скрипт с правами администратора. Если нужен пароль, открывается окно ввода.
    public func run(title: String, script: String, completion: @escaping (Result<AdminOutput, Error>) -> Void) {
        start(Pending(id: UUID(), title: title, script: script, timeout: 60, inBackground: false, cancelled: nil, completion: completion))
    }

    private func start(_ request: Pending) {
        Task {
            busy = true
            defer { busy = false }
            do {
                request.completion(.success(try await runner.runPrivileged(request.script, timeout: request.timeout)))
            } catch AdminError.needsPassword {
                if abandoned.remove(request.id) != nil { request.cancelled?(); return }
                // Окно одно: прежний запрос, так и не получивший пароля, отменяется, а не теряется.
                cancelPending()
                passwordError = nil
                pending = request
            } catch {
                request.completion(.failure(error))
            }
        }
    }

    public func submit(password: String, remember: Bool = false) {
        guard let p = pending, !submitting else { return }
        Task {
            submitting = true
            busy = true
            defer { submitting = false; busy = false }
            if p.inBackground {
                // Сначала только проверяем пароль, чтобы окно не висело всё время работы команды.
                do {
                    _ = try await runner.runPrivileged("true", password: password, timeout: 30)
                    if remember { save(password) }
                }
                catch AdminError.wrongPassword { passwordError = AdminError.wrongPassword.errorDescription; return }
                catch { /* sudo может разрешать только отдельные команды: ответ даст сам запуск. */ }
                guard pending?.id == p.id else { return }
                pending = nil
                passwordError = nil
                submitting = false
                do {
                    let out = try await runner.runPrivileged(p.script, password: password, timeout: p.timeout)
                    if remember { save(password) }
                    p.completion(.success(out))
                }
                catch { p.completion(.failure(error)) }
                return
            }
            do {
                let out = try await runner.runPrivileged(p.script, password: password, timeout: p.timeout)
                if remember { save(password) }
                if pending?.id == p.id { pending = nil; passwordError = nil } else if p.cancelled != nil { return }
                p.completion(.success(out))
            } catch AdminError.wrongPassword {
                passwordError = AdminError.wrongPassword.errorDescription
            } catch {
                if pending?.id == p.id { pending = nil } else if p.cancelled != nil { return }
                p.completion(.failure(error))
            }
        }
    }

    /// Сбой Keychain не отменяет уже выполненное действие: в следующий раз окно просто появится снова.
    private func save(_ password: String) {
        do { try runner.rememberPassword(password) }
        catch { Log.app.error("Keychain: \(error.localizedDescription, privacy: .public)") }
    }

    /// То же, что `run`, но с ожиданием результата (включая окно пароля).
    /// Отмена окна или самой задачи завершает ожидание ошибкой `CancellationError`.
    public func runAndWait(title: String, script: String, timeout: TimeInterval = 60, inBackground: Bool = false) async throws -> AdminOutput {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                start(Pending(id: id, title: title, script: script, timeout: timeout, inBackground: inBackground,
                              cancelled: { cont.resume(throwing: CancellationError()) }, completion: { cont.resume(with: $0) }))
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.abandon(id) }
        }
    }

    private func abandon(_ id: UUID) {
        if pending?.id == id { cancelPending() } else if busy { abandoned.insert(id) }
    }

    public func cancelPending() {
        let p = pending
        pending = nil
        passwordError = nil
        p?.cancelled?()
    }
}

struct PasswordSheet: View {
    @ObservedObject var executor: PrivilegedExecutor
    let pending: PrivilegedExecutor.Pending
    @State private var password = ""
    @AppStorage("sudo.remember") private var remember = true
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        VStack(alignment: .leading, spacing: 12) {
            Label(L10n.t("admin.sudo.title"), systemImage: "lock.shield").font(.headline)
            Text(pending.title).font(.callout)
            Text(L10n.t("admin.sudo.hint")).font(.caption).foregroundColor(p.textSecondary)
            SecureField(L10n.t("admin.sudo.password"), text: $password, onCommit: submit)
                .textFieldStyle(.roundedBorder).frame(width: 340)
            if executor.runner.canRememberPassword {
                Toggle(L10n.t("admin.sudo.remember"), isOn: $remember).toggleStyle(.checkbox)
            }
            if let e = executor.passwordError { Text(e).font(.caption).foregroundColor(p.error) }
            HStack {
                if executor.submitting { ProgressView().controlSize(.small) }
                Spacer()
                Button(L10n.t("common.cancel")) { password = ""; executor.cancelPending() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("admin.sudo.run"), action: submit).keyboardShortcut(.defaultAction).disabled(password.isEmpty || executor.submitting)
            }
        }
        .padding(20)
        .onDisappear { password = "" }
    }

    private func submit() {
        guard !password.isEmpty else { return }
        let pw = password
        password = ""
        executor.submit(password: pw, remember: remember)
    }
}

/// Следит за самим исполнителем: без этого окно появлялось бы, только когда экран перерисуется по другой причине.
private struct PrivilegePrompt: ViewModifier {
    @ObservedObject var executor: PrivilegedExecutor

    func body(content: Content) -> some View {
        content.sheet(item: Binding(get: { executor.pending }, set: { if $0 == nil { executor.cancelPending() } })) { p in
            PasswordSheet(executor: executor, pending: p)
        }
    }
}

extension View {
    /// Окно запроса пароля sudo для действий этого экрана.
    func privilegePrompt(_ executor: PrivilegedExecutor) -> some View { modifier(PrivilegePrompt(executor: executor)) }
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
        let b = AdminBundle(connection: connection, secrets: connections.secretStore)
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

    init(connection: ServerConnection, secrets: SecretStore) {
        let r = AdminRunner(executor: connection, secrets: secrets, serverID: connection.id)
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
