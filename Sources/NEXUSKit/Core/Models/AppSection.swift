import Foundation

/// Группа разделов в левой панели навигации.
public enum NavGroup: String, CaseIterable, Identifiable {
    case overview, management, automation

    public var id: String { rawValue }

    public var title: String { L10n.t("group.\(rawValue)") }

    public var sections: [AppSection] {
        AppSection.allCases.filter { $0.group == self }
    }
}

/// Все разделы приложения.
public enum AppSection: String, CaseIterable, Codable, Identifiable {
    case dashboard, metrics, processes, network
    case files, terminal, services, users, scheduler
    case scripts, commands
    case servers, settings
    case ai

    public var id: String { rawValue }

    public var title: String { L10n.t("section.\(rawValue)") }

    /// Группа в основной части навигации. Для нижних пунктов — nil.
    public var group: NavGroup? {
        switch self {
        case .dashboard, .metrics, .processes, .network: return .overview
        case .files, .terminal, .services, .users, .scheduler, .ai: return .management
        case .scripts, .commands: return .automation
        case .servers, .settings: return nil
        }
    }

    public var systemImage: String {
        switch self {
        case .dashboard: return "square.grid.2x2"
        case .metrics: return "chart.xyaxis.line"
        case .processes: return "cpu"
        case .network: return "network"
        case .files: return "folder"
        case .terminal: return "terminal"
        case .services: return "gearshape.2"
        case .users: return "person.2"
        case .scheduler: return "clock.arrow.circlepath"
        case .scripts: return "list.bullet.rectangle"
        case .commands: return "text.book.closed"
        case .servers: return "server.rack"
        case .settings: return "gearshape"
        case .ai: return "brain.head.profile"
        }
    }

    /// Этап плана разработки, на котором раздел получает реальную функциональность.
    /// nil — раздел уже реализован.
    public var plannedStage: Int? {
        switch self {
        case .settings, .dashboard, .servers, .metrics, .terminal, .files, .processes, .network, .services, .users, .scheduler, .scripts, .commands, .ai: return nil
        }
    }

    /// Разделы, которым нужен выбранный сервер.
    public var requiresServer: Bool {
        switch self {
        case .servers, .settings: return false
        default: return true
        }
    }
}
