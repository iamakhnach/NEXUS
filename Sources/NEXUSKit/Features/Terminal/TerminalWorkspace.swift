import Foundation

/// Вкладки и панели локального терминала и всех серверов. Живые сеансы хранятся здесь,
/// поэтому переключение разделов не обрывает работу в терминале.
@MainActor
public final class TerminalWorkspace: ObservableObject {
    public struct Persisted: Codable {
        public var tabs: [TerminalTabState] = []
        public var selected: [String: UUID] = [:]
        public var prefs = TerminalPrefs()
        public init() {}
        init(tabs: [TerminalTabState], selected: [String: UUID], prefs: TerminalPrefs) {
            self.tabs = tabs; self.selected = selected; self.prefs = prefs
        }
    }

    @Published public private(set) var tabs: [TerminalTabState]
    @Published public private(set) var selected: [UUID: UUID]
    @Published public var prefs: TerminalPrefs {
        didSet { save(); applyTheme() }
    }
    /// Меняется при смене состояния любой панели (для счётчиков в интерфейсе).
    @Published public private(set) var revision = 0

    // Отдельное пространство вкладок, доступное без профиля сервера.
    static let localID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    private let localHost = LocalTerminalHost()

    private var panes: [UUID: TerminalPane] = [:]
    private var initialCommands: [UUID: String] = [:]
    private let hostProvider: (UUID) -> TerminalHost?
    private let palette: () -> TerminalPalette
    private let store: JSONFileStore<Persisted>

    public init(store: JSONFileStore<Persisted>? = nil,
         hostProvider: @escaping (UUID) -> TerminalHost?,
         palette: @escaping () -> TerminalPalette) {
        let s = store ?? JSONFileStore<Persisted>(fileName: "terminal.json")
        self.store = s
        self.hostProvider = hostProvider
        self.palette = palette
        let p = s.loadOrNil() ?? Persisted()
        // Вкладки с повреждённым деревом панелей отбрасываются, остальные восстанавливаются.
        self.tabs = p.tabs.filter { $0.layout.contains($0.focusedPane) }
        self.selected = Dictionary(uniqueKeysWithValues: p.selected.compactMap { k, v in UUID(uuidString: k).map { ($0, v) } })
        self.prefs = p.prefs
    }

    public convenience init(connections: ConnectionManager, themes: ThemeStore, store: JSONFileStore<Persisted>? = nil) {
        self.init(store: store,
                  hostProvider: { [weak connections] id in connections?.connection(for: id) },
                  palette: { [weak themes] in (themes?.current ?? BuiltInThemes.standard).terminalPalette })
    }

    private func save() {
        let p = Persisted(tabs: tabs, selected: Dictionary(uniqueKeysWithValues: selected.map { ($0.key.uuidString, $0.value) }), prefs: prefs)
        do { try store.save(p) } catch { Log.storage.error("\(error.localizedDescription, privacy: .public)") }
    }

    // MARK: Запросы

    public func tabs(for server: UUID) -> [TerminalTabState] { tabs.filter { $0.serverID == server } }
    public func tab(_ id: UUID) -> TerminalTabState? { tabs.first { $0.id == id } }

    public func selectedTab(for server: UUID) -> TerminalTabState? {
        if let id = selected[server], let t = tab(id), t.serverID == server { return t }
        return tabs(for: server).first
    }

    /// Число живых сеансов (для строки состояния).
    public func runningCount(server: UUID? = nil) -> Int {
        tabs.filter { server == nil || $0.serverID == server }
            .flatMap { $0.layout.panes }
            .filter { panes[$0]?.state.isActive == true }.count
    }

    // MARK: Вкладки

    @discardableResult
    package func openLocalTab() -> UUID { openTab(server: Self.localID) }

    @discardableResult
    public func openTab(server: UUID, title: String? = nil, command: String? = nil, persistent: Bool = false) -> UUID {
        let n = tabs(for: server).count + 1
        let t = TerminalTabState(serverID: server, title: title ?? L10n.t("terminal.tab.default", n),
                                 customTitle: title != nil, persistent: persistent)
        if let command { initialCommands[t.focusedPane] = command }
        tabs.append(t)
        selected[server] = t.id
        save()
        ensureStarted(tab: t.id)
        return t.id
    }

    public func selectTab(_ id: UUID) {
        guard let t = tab(id) else { return }
        selected[t.serverID] = id
        save()
        ensureStarted(tab: id)
    }

    public func closeTab(_ id: UUID) {
        guard let t = tab(id) else { return }
        for p in t.layout.panes { dispose(p) }
        let siblings = tabs(for: t.serverID)
        tabs.removeAll { $0.id == id }
        if selected[t.serverID] == id {
            selected[t.serverID] = siblings.first { $0.id != id }?.id
        }
        save()
    }

    /// Копия вкладки: те же настройки и раскладка, но новые независимые сеансы.
    @discardableResult
    public func duplicateTab(_ id: UUID) -> UUID? {
        guard let t = tab(id) else { return nil }
        var map: [UUID: UUID] = [:]
        func clone(_ n: SplitNode) -> SplitNode {
            switch n {
            case .pane(let p): let np = UUID(); map[p] = np; return .pane(np)
            case .split(let ax, let r, let a, let b): return .split(axis: ax, ratio: r, first: clone(a), second: clone(b))
            }
        }
        var copy = t
        copy.id = UUID()
        copy.layout = clone(t.layout)
        copy.focusedPane = map[t.focusedPane] ?? copy.layout.panes[0]
        copy.title = t.customTitle ? t.title + " (" + L10n.t("settings.theme.copySuffix") + ")" : t.title
        let at = (tabs.firstIndex { $0.id == id } ?? tabs.count - 1) + 1
        tabs.insert(copy, at: at)
        selected[copy.serverID] = copy.id
        save()
        ensureStarted(tab: copy.id)
        return copy.id
    }

    public func rename(_ id: UUID, to title: String) {
        let t = title.trimmingCharacters(in: .whitespaces)
        update(id) { $0.title = t.isEmpty ? $0.title : String(t.prefix(60)); $0.customTitle = !t.isEmpty }
    }

    public func setColor(_ id: UUID, _ tag: ColorTag) { update(id) { $0.colorTag = tag } }

    /// Переключает tmux; вступает в силу при следующем запуске панелей вкладки.
    public func setPersistent(_ id: UUID, _ on: Bool) { update(id) { $0.persistent = on } }

    /// Перемещает вкладку перед другой (перетаскивание).
    public func moveTab(_ id: UUID, before target: UUID) {
        guard id != target, let from = tabs.firstIndex(where: { $0.id == id }),
              tabs.contains(where: { $0.id == target }), tab(id)?.serverID == tab(target)?.serverID else { return }
        let item = tabs.remove(at: from)
        let to = tabs.firstIndex { $0.id == target } ?? tabs.endIndex
        tabs.insert(item, at: to)
        save()
    }

    private func update(_ id: UUID, _ change: (inout TerminalTabState) -> Void) {
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        change(&tabs[i])
        save()
    }

    // MARK: Панели

    @discardableResult
    public func split(tab id: UUID, axis: SplitAxis) -> UUID? {
        guard let t = tab(id), let new = Optional(UUID()),
              let layout = t.layout.splitting(t.focusedPane, axis: axis, newPane: new) else { return nil }
        update(id) { $0.layout = layout; $0.focusedPane = new }
        ensureStarted(tab: id)
        return new
    }

    /// Размер шрифта: шаг вверх или вниз в допустимых пределах.
    public func adjustFont(by delta: Double) {
        let v = Swift.min(Swift.max(prefs.fontSize + delta, TerminalPrefs.fontSizes.lowerBound), TerminalPrefs.fontSizes.upperBound)
        if v != prefs.fontSize { prefs.fontSize = v }
    }

    /// Закрывает панель. Последняя панель закрывает вкладку.
    public func closePane(tab id: UUID, pane: UUID) {
        guard let t = tab(id), t.layout.contains(pane) else { return }
        guard let layout = t.layout.closing(pane) else { closeTab(id); return }
        dispose(pane)
        update(id) {
            $0.layout = layout
            if $0.focusedPane == pane { $0.focusedPane = layout.panes[0] }
        }
    }

    /// Пропорция разделителя. При перетаскивании persist=false (на диск пишется один раз в конце).
    public func setRatio(tab id: UUID, path: [Bool], ratio: Double, persist: Bool = true) {
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[i].layout = tabs[i].layout.settingRatio(path: path, to: ratio)
        if persist { save() }
    }

    public func focus(tab id: UUID, pane: UUID) {
        guard let t = tab(id), t.layout.contains(pane), t.focusedPane != pane else { return }
        update(id) { $0.focusedPane = pane }
    }

    public func cycleFocus(tab id: UUID, forward: Bool) {
        guard let t = tab(id), let next = t.layout.neighbor(of: t.focusedPane, forward: forward) else { return }
        focus(tab: id, pane: next)
    }

    // MARK: Сеансы

    /// Панель (создаётся при первом обращении). nil — сервера уже нет.
    public func pane(_ id: UUID, tab tabID: UUID) -> TerminalPane? {
        if let p = panes[id] { return p }
        guard let t = tab(tabID) else { return nil }
        let isLocal = t.serverID == Self.localID
        guard let host = isLocal ? localHost : hostProvider(t.serverID) else { return nil }
        let pane = TerminalPane(id: id, host: host, autoReconnect: !isLocal && prefs.autoReconnect) { [weak self] in
            self?.remoteCommand(pane: id, tab: tabID)
        }
        pane.onTitle = { [weak self] title in self?.paneTitleChanged(pane: id, tab: tabID, title: title) }
        pane.onFocus = { [weak self] in self?.focus(tab: tabID, pane: id) }
        pane.onStateChange = { [weak self] in self?.revision += 1 }
        pane.apply(palette: palette(), prefs: prefs)
        panes[id] = pane
        return pane
    }

    /// Запускает сеансы вкладки, которые ещё не запущены.
    public func ensureStarted(tab id: UUID) {
        guard let t = tab(id) else { return }
        for p in t.layout.panes {
            pane(p, tab: id)?.start()
        }
    }

    private func remoteCommand(pane: UUID, tab id: UUID) -> String? {
        if let c = initialCommands[pane] { return c }
        if let t = tab(id), t.persistent { return TmuxSession.command(for: pane) }
        return nil
    }

    private func paneTitleChanged(pane: UUID, tab id: UUID, title: String) {
        guard let t = tab(id), !t.customTitle, t.focusedPane == pane, !title.isEmpty else { return }
        update(id) { $0.title = String(title.prefix(40)) }
    }

    private func dispose(_ paneID: UUID) {
        panes[paneID]?.close()
        panes[paneID] = nil
        initialCommands[paneID] = nil
    }

    /// Применяет оформление темы ко всем панелям.
    public func applyTheme() {
        for tab in tabs {
            var panePrefs = prefs
            if tab.serverID == Self.localID { panePrefs.autoReconnect = false }
            for id in tab.layout.panes { panes[id]?.apply(palette: palette(), prefs: panePrefs) }
        }
    }

    /// Выход из приложения завершает процессы всех терминальных панелей.
    public func shutdown() {
        panes.values.forEach { $0.close() }
    }

    /// Удаление сервера: его вкладки и сеансы закрываются.
    public func removeServer(_ id: UUID) {
        for t in tabs(for: id) { closeTab(t.id) }
    }
}
