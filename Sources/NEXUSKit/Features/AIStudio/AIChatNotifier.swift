import Foundation
import AppKit

/// Уведомления чата о завершении генерации и об ошибках. Успех и ошибка различаются звуком и текстом; остановка пользователем уведомлений не вызывает.
@MainActor
public final class AIChatNotifier {
    public enum Outcome: Equatable { case success, failure, none }

    private let settings: () -> AINotificationSettings
    private let system: SystemNotifier
    private let playSound: (Bool) -> Void
    private let appIsActive: () -> Bool
    private var authorizationRequested = false

    public init(settings: @escaping () -> AINotificationSettings, system: SystemNotifier = MacSystemNotifier(),
                playSound: @escaping (Bool) -> Void = { isError in Task { @MainActor in SoundPlayer.play(isError ? .error : .success) } },
                appIsActive: @escaping () -> Bool = { NSApp.isActive }) {
        self.settings = settings; self.system = system; self.playSound = playSound; self.appIsActive = appIsActive
    }

    public static func outcome(of m: AIChatMessage) -> Outcome {
        switch m.status {
        case .complete: return .success
        case .failed: return .failure
        case .partial: return m.error != nil ? .failure : .success
        case .cancelled, .streaming: return .none
        }
    }

    public func handle(conversation c: AIConversation, message m: AIChatMessage) {
        let s = settings()
        let out = Self.outcome(of: m)
        guard out != .none else { return }
        if s.onlyWhenInactive && appIsActive() { return }
        let isError = out == .failure
        if isError ? s.soundOnError : s.soundOnFinish { playSound(isError) }
        guard isError ? s.systemOnError : s.systemOnFinish else { return }
        if !authorizationRequested { authorizationRequested = true; system.requestAuthorization() }
        let title = c.title.isEmpty ? L10n.t("ai.chat.untitled") : c.title
        let body = isError ? L10n.t("ai.chat.notify.error", m.error ?? "") : L10n.t("ai.chat.notify.done", m.model ?? c.model)
        system.deliver(id: UUID(), title: isError ? L10n.t("ai.chat.notify.errorTitle", title) : title, body: String(body.prefix(200)), sound: false)
    }
}
