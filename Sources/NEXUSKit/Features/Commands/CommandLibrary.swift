import Foundation
import Combine

/// Библиотека команд: хранение, запуск и история запусков.
@MainActor
public final class CommandLibrary: ObservableObject {
    @Published public private(set) var commands: [SavedCommand]
    @Published public private(set) var runs: [CommandRun]
    @Published public private(set) var running: Set<UUID> = []
    @Published public var notice: String?
    /// Команда, запущенная горячей клавишей и требующая окна подтверждения или параметров.
    @Published public var pendingRun: SavedCommand?

    private let commandsStore: JSONFileStore<[SavedCommand]>
    private let runsStore: JSONFileStore<[CommandRun]>
    private weak var connections: ConnectionManager?
    private weak var admin: AdminWorkspace?
    private weak var terminal: TerminalWorkspace?
    private var tasks: [UUID: Task<Void, Never>] = [:]
    public var onRunFinished: ((CommandRun) -> Void)?
    public static let maxRuns = 300
    static let outputLimit = 100_000

    public init(connections: ConnectionManager? = nil, admin: AdminWorkspace? = nil, terminal: TerminalWorkspace? = nil,
                commandsStore: JSONFileStore<[SavedCommand]> = JSONFileStore(fileName: "commands.json"),
                runsStore: JSONFileStore<[CommandRun]> = JSONFileStore(fileName: "command-runs.json")) {
        self.connections = connections; self.admin = admin; self.terminal = terminal
        self.commandsStore = commandsStore; self.runsStore = runsStore
        let saved = commandsStore.loadOrNil()
        var initial = saved ?? DefaultCommands.make()
        // Новые стандартные команды из обновлений добавляются один раз; удалённые пользователем не возвращаются.
        let defaults = DefaultCommands.make()
        let seenStore = JSONFileStore<[String]>(url: commandsStore.url.deletingLastPathComponent().appendingPathComponent("commands-offered.json"))
        let seen = Set(seenStore.loadOrNil() ?? DefaultCommands.legacyNames)
        if saved != nil {
            let have = Set(initial.map(\.name))
            initial += defaults.filter { !seen.contains($0.name) && !have.contains($0.name) }
        }
        if saved == nil || initial.count != (saved?.count ?? 0) { try? commandsStore.save(initial) }
        try? seenStore.save(defaults.map(\.name))
        commands = initial
        runs = runsStore.loadOrNil() ?? []
    }

    private func persist() {
        do { try commandsStore.save(commands) } catch { Log.storage.error("\(error.localizedDescription, privacy: .public)") }
    }

    private func persistRuns() {
        if runs.count > Self.maxRuns { runs.removeFirst(runs.count - Self.maxRuns) }
        do { try runsStore.save(runs) } catch { Log.storage.error("\(error.localizedDescription, privacy: .public)") }
    }

    // MARK: Изменение библиотеки

    public func command(_ id: UUID) -> SavedCommand? { commands.first { $0.id == id } }

    public func hotkeyConflict(_ key: String?, excluding id: UUID?) -> SavedCommand? {
        guard let key, !key.isEmpty else { return nil }
        return commands.first { $0.hotkey?.lowercased() == key.lowercased() && $0.id != id }
    }

    /// Сохраняет новую или изменённую команду. Возвращает текст ошибки.
    @discardableResult
    public func save(_ c: SavedCommand) -> String? {
        var cmd = c
        cmd.name = cmd.name.trimmingCharacters(in: .whitespaces)
        if let e = cmd.validationError { return e }
        if let other = hotkeyConflict(cmd.hotkey, excluding: cmd.id) { return L10n.t("cmd.error.hotkeyUsed", other.name) }
        if let i = commands.firstIndex(where: { $0.id == cmd.id }) { commands[i] = cmd } else { commands.append(cmd) }
        persist()
        return nil
    }

    public func delete(_ id: UUID) {
        commands.removeAll { $0.id == id }
        runs.removeAll { $0.commandID == id }
        persist(); persistRuns()
    }

    public func duplicate(_ id: UUID) -> SavedCommand? {
        guard var c = command(id) else { return nil }
        c.id = UUID()
        c.name = L10n.t("cmd.copyName", c.name)
        c.hotkey = nil
        c.favorite = false
        c.created = Date()
        commands.append(c)
        persist()
        return c
    }

    public func toggleFavorite(_ id: UUID) {
        guard let i = commands.firstIndex(where: { $0.id == id }) else { return }
        commands[i].favorite.toggle()
        persist()
    }

    public func restoreDefaults() {
        let existing = Set(commands.map(\.name))
        let add = DefaultCommands.make().filter { !existing.contains($0.name) }
        commands += add
        persist()
        notice = L10n.t("cmd.restored", add.count)
    }

    public func exportData(ids: Set<UUID>? = nil) throws -> Data {
        try CommandsTransfer.export(ids.map { s in commands.filter { s.contains($0.id) } } ?? commands)
    }

    /// Импорт: команды добавляются в библиотеку, но не запускаются.
    @discardableResult
    public func importData(_ data: Data) throws -> Int {
        let list = try CommandsTransfer.importCommands(data, existingNames: Set(commands.map(\.name)))
        commands += list
        persist()
        return list.count
    }

    public func runs(for id: UUID) -> [CommandRun] { runs.filter { $0.commandID == id }.sorted { $0.start > $1.start } }

    public func clearRuns(for id: UUID) { runs.removeAll { $0.commandID == id }; persistRuns() }

    // MARK: Запуск

    public enum Outcome { case terminal, background(UUID) }

    /// Подготовленный к запуску текст: параметры подставлены и экранированы.
    public func prepared(_ c: SavedCommand, values: [String: String]) throws -> String {
        try CommandRender.render(c.text, values: CommandRender.values(for: c, overrides: values))
    }

    /// Текст для терминала: с правами администратора команда оборачивается в `sudo sh -c`.
    public static func terminalText(_ rendered: String, sudo: Bool) -> String {
        sudo ? "sudo sh -c \(ShellQuote.quote(rendered))" : rendered
    }

    /// Запускает команду на сервере. Подтверждение пользователя запрашивается интерфейсом до вызова.
    @discardableResult
    public func run(_ c: SavedCommand, serverID: UUID, values: [String: String], target: RunTarget? = nil) throws -> Outcome {
        guard let conn = connections?.connection(for: serverID), conn.state == .connected else { throw AdminError.failed(L10n.t("cmd.error.notConnected")) }
        let rendered = try prepared(c, values: values)
        let how = target ?? c.target
        switch how {
        case .currentTab:
            let text = Self.terminalText(rendered, sudo: c.sudo)
            if let tab = terminal?.selectedTab(for: serverID), let pane = terminal?.pane(tab.focusedPane, tab: tab.id), pane.state == .running {
                pane.send(text: text + "\n")
                return .terminal
            }
            _ = terminal?.openTab(server: serverID, title: c.name, command: text)
            return .terminal
        case .newTab:
            _ = terminal?.openTab(server: serverID, title: c.name, command: Self.terminalText(rendered, sudo: c.sudo))
            return .terminal
        case .background:
            let run = CommandRun(commandID: c.id, commandName: c.name, serverID: serverID, serverName: conn.profile.name, target: .background, command: rendered)
            runs.append(run)
            running.insert(run.id)
            persistRuns()
            let sudo = c.runsAsAdmin(.background)
            tasks[run.id] = Task { [weak self] in
                guard let self else { return }
                await self.executeBackground(run.id, script: rendered, sudo: sudo, serverID: serverID, connection: conn)
            }
            return .background(run.id)
        }
    }

    private func executeBackground(_ id: UUID, script: String, sudo: Bool, serverID: UUID, connection: ServerConnection) async {
        guard let bundle = admin?.bundle(for: connection) else { finishRun(id, code: nil, out: "", error: L10n.t("cmd.error.notConnected")); return }
        do {
            let out: AdminOutput
            if sudo { out = try await bundle.executor.runAndWait(title: L10n.t("cmd.sudo.title", runs.first { $0.id == id }?.commandName ?? ""), script: script, timeout: 600, inBackground: true) }
            else { out = try await bundle.runner.run(script, timeout: 600) }
            finishRun(id, code: Int(out.exitCode), out: out.stdout + (out.stderr.isEmpty ? "" : (out.stdout.isEmpty ? "" : "\n") + out.stderr), error: nil)
        } catch is CancellationError {
            finishRun(id, code: nil, out: "", error: L10n.t("cmd.run.cancelled"))
        } catch {
            finishRun(id, code: nil, out: "", error: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    private func finishRun(_ id: UUID, code: Int?, out: String, error: String?) {
        if let i = runs.firstIndex(where: { $0.id == id }) {
            runs[i].end = Date()
            runs[i].exitCode = code
            runs[i].output = String(out.prefix(Self.outputLimit))
            runs[i].error = error
            onRunFinished?(runs[i])
        }
        running.remove(id)
        tasks[id] = nil
        persistRuns()
    }

    public func cancel(_ runID: UUID) { tasks[runID]?.cancel() }
}
