import SwiftUI

public struct MainWindowView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var manager: ConnectionManager

    public init() {}

    public var body: some View {
        let p = themes.palette
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                TopBarView()
                Rectangle().fill(p.border).frame(height: 1)
                HStack(spacing: 0) {
                    SidebarView()
                    SidebarResizeHandle()
                    ContentRouter()
                }
                Rectangle().fill(p.border).frame(height: 1)
                StatusBarView()
            }
            // Заголовок окна прозрачный: шапка занимает его место, а не стоит под ним.
            .ignoresSafeArea(.container, edges: .top)

            if app.isPaletteVisible {
                p.background.opacity(0.55)
                    .ignoresSafeArea()
                    .onTapGesture { app.isPaletteVisible = false }
                CommandPaletteView()
                    .frame(width: 560)
                    .padding(.top, 80)
            }
        }
        .overlay {
            if themes.showsMatrixRain { MatrixRainOverlay(color: p.accent).ignoresSafeArea() }
        }
        .foregroundColor(p.text)
        .background(p.background)
        .preferredColorScheme(themes.current.isDark ? .dark : .light)
        .background(WindowConfigurator())
        .frame(minWidth: 880, minHeight: 560)
        .sheet(item: Binding(get: { manager.challengeConnection }, set: { _ in })) { conn in
            HostKeySheet(connection: conn).environmentObject(themes).textSelection(.enabled)
        }
    }
}

/// Выбирает содержимое рабочей области по выбранному разделу.
struct ContentRouter: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        Group {
            switch app.selectedSection {
            case .settings: SettingsView()
            case .servers: ServersView()
            case .dashboard: DashboardRoute()
            case .metrics: MetricsRoute()
            case .terminal: TerminalRoute()
            case .files: FilesRoute()
            case .processes: ProcessesRoute()
            case .network: NetworkRoute()
            case .services: ServicesRoute()
            case .users: UsersRoute()
            case .scheduler: SchedulerRoute()
            case .ai: AIStudioRoute()
            case .scripts: AutomationRoute()
            case .commands: CommandsRoute()
            default: SectionPlaceholderView(section: app.selectedSection)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(themes.palette.background)
        // Любой текст разделов можно выделить и скопировать; кнопки и выбираемые строки это отключают.
        .textSelection(.enabled)
    }
}

/// Честная заглушка для разделов, которые появятся на следующих этапах.
/// Не показывает выдуманных данных. Пока сервер не подключён — предлагает подключиться.
struct SectionPlaceholderView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var manager: ConnectionManager
    let section: AppSection

    var body: some View {
        if section.requiresServer {
            if let conn = manager.connection(for: app.selectedServerID) {
                Connected(connection: conn, section: section)
            } else {
                EmptyStateView(
                    systemImage: section.systemImage,
                    title: L10n.t("placeholder.noServer"),
                    message: L10n.t("placeholder.noServer.hint"))
            }
        } else {
            planned
        }
    }

    private var planned: some View {
        EmptyStateView(
            systemImage: section.systemImage,
            title: section.title,
            message: [
                section.plannedStage.map { L10n.t("placeholder.planned", $0) },
                L10n.t("placeholder.notReady")
            ].compactMap { $0 }.joined(separator: "\n"))
    }

    private struct Connected: View {
        @ObservedObject var connection: ServerConnection
        let section: AppSection

        var body: some View {
            if connection.state == .connected {
                EmptyStateView(
                    systemImage: section.systemImage,
                    title: section.title,
                    message: [
                        section.plannedStage.map { L10n.t("placeholder.planned", $0) },
                        L10n.t("placeholder.notReady")
                    ].compactMap { $0 }.joined(separator: "\n"))
            } else {
                DisconnectedStateView(connection: connection, section: section)
            }
        }
    }
}
