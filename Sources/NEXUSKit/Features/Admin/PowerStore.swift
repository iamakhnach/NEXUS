import Foundation
import Combine

/// Перезагрузка и выключение сервера: подтверждение в интерфейсе, sudo через общее окно пароля,
/// отмена запланированного действия и ожидание возвращения сервера после перезагрузки.
@MainActor
public final class PowerStore: ObservableObject {
    @Published public private(set) var pending: PowerPending?
    @Published public private(set) var busy = false
    @Published public private(set) var waitingForReturn = false
    @Published public var notice: String?

    private let privileged: PrivilegedExecutor
    private let connection: ServerConnection
    private var timer: Task<Void, Never>?
    private var returnTask: Task<Void, Never>?
    /// Ожидаемая потеря связи: уведомление «сервер отключился» не нужно.
    public var onExpectedLoss: ((UUID, TimeInterval) -> Void)?

    init(privileged: PrivilegedExecutor, connection: ServerConnection) {
        self.privileged = privileged; self.connection = connection
    }

    public func request(_ action: PowerAction, immediate: Bool) {
        guard !busy, connection.state == .connected else { return }
        busy = true
        let name = connection.profile.name
        onExpectedLoss?(connection.id, immediate ? 600 : 900)
        Task {
            defer { busy = false }
            do {
                let out = try await privileged.runAndWait(title: L10n.t("power.sudo", action.title, name), script: PowerScript.run(action, immediate: immediate))
                guard out.ok else { throw AdminError.failed(out.message) }
                schedule(action, immediate: immediate)
            } catch SSHError.connectionLost {
                // Немедленное действие оборвало сеанс раньше, чем пришёл ответ: это и есть успех.
                schedule(action, immediate: true)
            } catch {
                onExpectedLoss?(connection.id, 0)
                notice = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func schedule(_ action: PowerAction, immediate: Bool) {
        let name = connection.profile.name
        if immediate {
            notice = L10n.t(action == .reboot ? "power.rebooting" : "power.shuttingDown", name)
            pending = nil
        } else {
            let fires = Date().addingTimeInterval(Double(PowerScript.delayMinutes) * 60)
            pending = PowerPending(action: action, fires: fires)
            notice = L10n.t("power.scheduled", action.title, name, PowerScript.delayMinutes)
            timer?.cancel()
            timer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64((Double(PowerScript.delayMinutes) * 60 + 5) * 1_000_000_000))
                await MainActor.run { self?.pending = nil }
            }
        }
        if action == .reboot { waitForReturn() }
    }

    public func cancel() {
        guard pending != nil, !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let out = try await privileged.runAndWait(title: L10n.t("power.sudo.cancel"), script: PowerScript.cancel)
                guard out.ok else { throw AdminError.failed(out.message) }
                pending = nil
                timer?.cancel(); returnTask?.cancel(); waitingForReturn = false
                onExpectedLoss?(connection.id, 0)
                notice = L10n.t("power.cancelled")
            } catch { notice = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
        }
    }

    /// После перезагрузки сервер возвращается через 30–120 с, а автопереподключение коротко: ждём до 6 минут.
    private func waitForReturn() {
        returnTask?.cancel()
        waitingForReturn = true
        returnTask = Task { [weak self] in
            guard let self else { return }
            let deadline = Date().addingTimeInterval(6 * 60)
            var wasDown = false
            while Date() < deadline, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if self.connection.state != .connected { wasDown = true }
                if wasDown {
                    if self.connection.state == .connected { break }
                    if self.connection.state == .disconnected || { if case .failed = self.connection.state { return true } else { return false } }() {
                        self.connection.connect()
                    }
                }
            }
            self.waitingForReturn = false
            self.pending = nil
            if self.connection.state == .connected, wasDown { self.notice = L10n.t("power.back", self.connection.profile.name) }
        }
    }
}
