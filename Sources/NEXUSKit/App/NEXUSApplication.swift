import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // SIGTERM/SIGINT завершают приложение штатно, чтобы закрыть фоновые ssh-соединения.
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
        // Нужно при запуске из `swift run`, где нет .app-обёртки.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        Task { @MainActor in await UpdateStore.shared.checkOnLaunch() }
    }
}

public struct NEXUSApplication: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var appState = AppState()
    @StateObject private var themes: ThemeStore
    @StateObject private var servers: ServerStore
    @StateObject private var connections: ConnectionManager
    @StateObject private var terminal: TerminalWorkspace
    @StateObject private var operations: OperationsStore
    @StateObject private var files: FilesWorkspace
    @StateObject private var admin: AdminWorkspace
    @StateObject private var hub: AIStudioHub
    @StateObject private var commandLibrary: CommandLibrary
    @StateObject private var scenarios: ScenarioLibrary
    @StateObject private var notifications: NotificationCenterStore
    @StateObject private var dashboard = DashboardStore()
    @StateObject private var metricsPrefs = MetricsStore()

    public init() {
        let store = ServerStore()
        let theme = ThemeStore()
        let conns = ConnectionManager(servers: store)
        let workspace = TerminalWorkspace(connections: conns, themes: theme)
        let ops = OperationsStore()
        let filesWorkspace = FilesWorkspace(operations: ops)
        let adminWorkspace = AdminWorkspace(connections: conns)
        conns.onServerRemoved = { [weak workspace, weak filesWorkspace, weak adminWorkspace] id in
            workspace?.removeServer(id)
            filesWorkspace?.removeServer(id)
            adminWorkspace?.removeServer(id)
        }
        let commands = CommandLibrary(connections: conns, admin: adminWorkspace, terminal: workspace)
        let scenarioLibrary = ScenarioLibrary(connections: conns, admin: adminWorkspace)
        let center = NotificationCenterStore()
        center.playSound = { SoundPlayer.play($0) }
        SoundPlayer.clicksAllowed = { [weak center] in MainActor.assumeIsolated { center?.clicksAllowed ?? false } }
        SoundPlayer.watchSwitches()
        commands.onRunFinished = { [weak center] run in center?.commandFinished(run) }
        // Источники уведомлений.
        conns.onStateTransition = { [weak center] c, old, new in center?.connectionTransition(c, from: old, to: new) }
        filesWorkspace.onTransferFinished = { [weak center] item, conn in center?.transferFinished(item, serverName: conn.profile.name, serverID: conn.id) }
        scenarioLibrary.onRunFinished = { [weak center] run in center?.scenarioFinished(run) }
        adminWorkspace.onExpectedLoss = { [weak center] id, secs in center?.expectLoss(serverID: id, seconds: secs) }
        center.attach(connections: conns, admin: adminWorkspace)
        if center.settings.systemNotifications { center.requestAuthorization() }
        _commandLibrary = StateObject(wrappedValue: commands)
        _scenarios = StateObject(wrappedValue: scenarioLibrary)
        _notifications = StateObject(wrappedValue: center)
        _admin = StateObject(wrappedValue: adminWorkspace)
        _hub = StateObject(wrappedValue: AIStudioHub(connections: conns, servers: store, admin: adminWorkspace))
        _operations = StateObject(wrappedValue: ops)
        _files = StateObject(wrappedValue: filesWorkspace)
        _servers = StateObject(wrappedValue: store)
        _themes = StateObject(wrappedValue: theme)
        _connections = StateObject(wrappedValue: conns)
        _terminal = StateObject(wrappedValue: workspace)
    }

    public var body: some Scene {
        WindowGroup(L10n.t("app.name")) {
            MainWindowView()
                .buttonStyle(.clicking)
                .environmentObject(appState)
                .environmentObject(themes)
                .environmentObject(servers)
                .environmentObject(connections)
                .environmentObject(operations)
                .environmentObject(dashboard)
                .environmentObject(metricsPrefs)
                .environmentObject(terminal)
                .environmentObject(files)
                .environmentObject(admin)
                .environmentObject(hub)
                .environmentObject(commandLibrary)
                .environmentObject(scenarios)
                .environmentObject(notifications)
                .onChange(of: themes.current) { _ in terminal.applyTheme() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    appState.saveNow()
                    terminal.shutdown()
                    files.shutdown()
                    hub.chat.stopAll()
                    admin.shutdown()
                    scenarios.cancelAll()
                    notifications.stop()
                    connections.terminateAll()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 860)
        .commands {
            AIStudioCommands()
            CommandGroup(after: .sidebar) {
                Button(L10n.t("menu.toggleSidebar")) { appState.sidebarCollapsed.toggle() }
                    .keyboardShortcut("b", modifiers: .command)
            }
            CommandGroup(after: .textEditing) {
                Button(L10n.t("menu.palette")) { appState.togglePalette() }
                    .keyboardShortcut("k", modifiers: .command)
            }
            TerminalCommands(workspace: terminal, sshServerID: appState.selectedSection == .terminal ? appState.selectedServerID : nil)
            CommandMenu(L10n.t("menu.commands")) {
                ForEach(commandLibrary.commands.filter { $0.hotkey?.count == 1 }) { c in
                    Button(c.name) {
                        // Команды с подтверждением открываются в окне запуска; остальные выполняются сразу.
                        guard let id = appState.selectedServerID else { return }
                        if c.needsConfirmation || !c.params.isEmpty {
                            commandLibrary.pendingRun = c
                            appState.selectedSection = .commands
                        } else if case .terminal? = try? commandLibrary.run(c, serverID: id, values: [:]) {
                            appState.selectedSection = .terminal
                        }
                    }
                    .keyboardShortcut(KeyEquivalent(Character(c.hotkey!.lowercased())), modifiers: [.control, .option])
                }
                if commandLibrary.commands.allSatisfy({ $0.hotkey == nil }) { Text(L10n.t("menu.commands.none")) }
            }
            CommandMenu(L10n.t("menu.navigate")) {
                ForEach(Array(AppSection.allCases.enumerated()), id: \.element) { index, section in
                    if index < 9 {
                        Button(section.title) { appState.selectedSection = section }
                            .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                    } else {
                        Button(section.title) { appState.selectedSection = section }
                    }
                }
            }
        }
        Window(L10n.t("ai.studio.chatWindow.title"), id: "ai-chat") {
            AIChatWindowView()
                .environmentObject(themes)
                .environmentObject(hub)
        }
        .defaultSize(width: 1000, height: 720)
        Window(L10n.t("terminal.local"), id: "local-terminal") {
            TerminalScreen(serverID: TerminalWorkspace.localID)
                .environmentObject(terminal)
                .environmentObject(themes)
                .buttonStyle(.clicking)
                .preferredColorScheme(themes.current.isDark ? .dark : .light)
                .focusedSceneValue(\.terminalServerID, TerminalWorkspace.localID)
        }
        .defaultSize(width: 840, height: 520)
    }
}

private struct TerminalServerFocus: FocusedValueKey {
    typealias Value = UUID
}

private extension FocusedValues {
    var terminalServerID: UUID? {
        get { self[TerminalServerFocus.self] }
        set { self[TerminalServerFocus.self] = newValue }
    }
}

private struct TerminalCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.terminalServerID) private var focusedServerID
    let workspace: TerminalWorkspace
    let sshServerID: UUID?

    private var serverID: UUID? { focusedServerID ?? sshServerID }

    private func terminalTab(_ action: (TerminalTabState) -> Void) {
        if let serverID, let tab = workspace.selectedTab(for: serverID) { action(tab) }
    }

    var body: some Commands {
        CommandMenu(L10n.t("menu.terminal")) {
            Button(L10n.t("terminal.local")) { openWindow(id: "local-terminal") }
            Button(L10n.t("terminal.new")) { if let serverID { workspace.openTab(server: serverID) } }
                .keyboardShortcut("t", modifiers: .command)
            Button(L10n.t("terminal.tab.close")) { terminalTab { workspace.closeTab($0.id) } }
                .keyboardShortcut("w", modifiers: [.command, .shift])
            Divider()
            Button(L10n.t("terminal.split.h")) { terminalTab { workspace.split(tab: $0.id, axis: .horizontal) } }
                .keyboardShortcut("d", modifiers: .command)
            Button(L10n.t("terminal.split.v")) { terminalTab { workspace.split(tab: $0.id, axis: .vertical) } }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            Button(L10n.t("terminal.pane.close")) { terminalTab { workspace.closePane(tab: $0.id, pane: $0.focusedPane) } }
                .keyboardShortcut("w", modifiers: [.command, .option])
            Button(L10n.t("terminal.pane.next")) { terminalTab { workspace.cycleFocus(tab: $0.id, forward: true) } }
                .keyboardShortcut("]", modifiers: .command)
            Button(L10n.t("terminal.pane.prev")) { terminalTab { workspace.cycleFocus(tab: $0.id, forward: false) } }
                .keyboardShortcut("[", modifiers: .command)
            Divider()
            Button(L10n.t("terminal.find")) {
                terminalTab { t in
                    if let pane = workspace.pane(t.focusedPane, tab: t.id) { pane.findVisible.toggle(); if !pane.findVisible { pane.clearFind() } }
                }
            }
            .keyboardShortcut("f", modifiers: .command)
            Button(L10n.t("terminal.font.larger")) { workspace.adjustFont(by: 1) }.keyboardShortcut("=", modifiers: .command)
            Button(L10n.t("terminal.font.smaller")) { workspace.adjustFont(by: -1) }.keyboardShortcut("-", modifiers: .command)
            Button(L10n.t("terminal.fullscreen")) { NSApp.keyWindow?.toggleFullScreen(nil) }
                .keyboardShortcut("f", modifiers: [.command, .control])
        }
    }
}

/// Меню «AI»: отдельное окно чата.
struct AIStudioCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandMenu(L10n.t("menu.ai")) {
            Button(L10n.t("ai.studio.chatWindow")) { openWindow(id: "ai-chat") }
                .keyboardShortcut("l", modifiers: [.command, .shift])
        }
    }
}

/// Содержимое отдельного окна чата: тот же чат и те же диалоги, что и во вкладке AI Studio.
struct AIChatWindowView: View {
    @EnvironmentObject private var hub: AIStudioHub
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        AIChatView(hub: hub)
            .frame(minWidth: 800, minHeight: 500)
            .background(themes.palette.background)
            .foregroundColor(themes.palette.text)
            .preferredColorScheme(themes.current.isDark ? .dark : .light)
            .textSelection(.enabled)
    }
}
