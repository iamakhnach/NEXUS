import Foundation

public enum PowerAction: String, Sendable, CaseIterable {
    case reboot, shutdown
    public var title: String { L10n.t("power.\(rawValue)") }
    public var systemImage: String { self == .reboot ? "arrow.triangle.2.circlepath" : "power" }
}

/// Перезагрузка и выключение сервера. По умолчанию — с задержкой в одну минуту: за это время можно отменить
/// (`shutdown -c`), а команда успевает вернуть ответ до разрыва SSH-сеанса.
public enum PowerScript {
    public static let delayMinutes = 1

    public static func run(_ action: PowerAction, immediate: Bool) -> String {
        let flag = action == .reboot ? "-r" : "-P"
        let when = immediate ? "now" : "+\(delayMinutes)"
        let fallback = action == .reboot ? "reboot" : "poweroff"
        return """
        if command -v shutdown >/dev/null 2>&1; then
          shutdown \(flag) \(when) 'NEXUS'
        elif command -v systemctl >/dev/null 2>&1; then
          systemctl \(fallback)
        else
          \(fallback)
        fi
        """
    }

    public static let cancel = "shutdown -c 'NEXUS: отмена'"
}

/// Запланированное действие (для кнопки «Отменить»).
public struct PowerPending: Equatable, Sendable {
    public var action: PowerAction
    public var fires: Date
}
