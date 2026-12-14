import AppKit
import SwiftTerm

/// Источник процесса для терминальной панели.
@MainActor
public protocol TerminalHost: AnyObject {
    var isReadyForTerminal: Bool { get }
    func terminalLaunch(remoteCommand: String?) async throws -> TerminalLaunchSpec
}

extension ServerConnection: TerminalHost {
    public var isReadyForTerminal: Bool { state == .connected }
}

/// Одна терминальная панель с локальным PTY для оболочки или процесса SSH.
@MainActor
public final class TerminalPane: NSObject, ObservableObject, LocalProcessTerminalViewDelegate {
    public enum State: Equatable {
        case idle
        case starting
        case running
        /// Ждём, пока SSH-соединение с сервером станет активным.
        case waiting
        case reconnecting(Int)
        case ended(String)

        public var isActive: Bool {
            switch self { case .starting, .running: return true; default: return false }
        }
    }

    public let id: UUID
    public let view: LocalProcessTerminalView
    @Published public private(set) var state: State = .idle
    @Published public private(set) var title = ""
    @Published public var findVisible = false
    @Published public var findText = ""
    @Published public private(set) var matches: (index: Int, total: Int)?

    public var onTitle: ((String) -> Void)?
    public var onFocus: (() -> Void)?
    public var onStateChange: (() -> Void)?

    private weak var host: TerminalHost?
    private let remoteCommand: () -> String?
    private var autoReconnect: Bool
    private var attempt = 0
    private var closing = false
    private var startedAt: Date?
    private var retryTask: Task<Void, Never>?
    private var generation = 0

    public init(id: UUID, host: TerminalHost, autoReconnect: Bool, remoteCommand: @escaping () -> String?) {
        self.id = id
        self.host = host
        self.autoReconnect = autoReconnect
        self.remoteCommand = remoteCommand
        self.view = NexusTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 400),
                                      options: NexusTerminalView.graphicsOptions)
        super.init()
        view.processDelegate = self
    }

    package func enableHardwareAcceleration() {
        (view as? NexusTerminalView)?.enableHardwareAcceleration()
    }

    private func set(_ s: State) {
        state = s
        onStateChange?()
    }

    // MARK: Запуск

    /// Запускает сеанс, если он ещё не идёт. Не отправляет никаких команд пользователя повторно.
    public func start() {
        guard state == .idle || state == .waiting || { if case .ended = state { return true } else { return false } }() else { return }
        closing = false
        attempt = 0
        launch(banner: nil)
    }

    /// Ручное переподключение (кнопка в панели).
    public func reconnect() {
        retryTask?.cancel()
        closing = false
        attempt = 0
        if view.process.running { view.process.terminate() }
        launch(banner: L10n.t("terminal.banner.reconnecting"))
    }

    private func launch(banner: String?) {
        generation += 1
        let gen = generation
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            guard let self else { return }
            guard await self.waitForHost(seconds: 90) else {
                if gen == self.generation, !Task.isCancelled { self.set(.ended(L10n.t("terminal.reason.noConnection"))) }
                return
            }
            guard gen == self.generation, !Task.isCancelled, !self.closing, let host = self.host else { return }
            self.set(.starting)
            do {
                let spec = try await host.terminalLaunch(remoteCommand: self.remoteCommand())
                guard gen == self.generation, !self.closing else { return }
                if let banner { self.note(banner) }
                self.view.startProcess(executable: spec.executable, args: spec.arguments,
                                       environment: spec.environment, currentDirectory: spec.currentDirectory)
                self.startedAt = Date()
                self.set(.running)
            } catch {
                guard gen == self.generation else { return }
                self.set(.ended((error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
            }
        }
    }

    private func waitForHost(seconds: Double) async -> Bool {
        if host?.isReadyForTerminal == true { return true }
        set(attempt > 0 ? .reconnecting(attempt) : .waiting)
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 400_000_000)
            if host?.isReadyForTerminal == true { return true }
        }
        return false
    }

    /// Служебная строка прямо в терминале (содержимое прежнего сеанса остаётся над ней).
    private func note(_ text: String) {
        view.feed(text: "\r\n\u{1B}[33m[NEXUS] \(text)\u{1B}[0m\r\n")
    }

    // MARK: Завершение процесса

    nonisolated public func processTerminated(source: TerminalView, exitCode: Int32?) {
        Task { @MainActor in self.handleTermination(exitCode: exitCode) }
    }

    private func handleTermination(exitCode: Int32?) {
        guard !closing, case .running = state else { return }
        if let t = startedAt, Date().timeIntervalSince(t) > 10 { attempt = 0 }   // долгая сессия: счётчик заново
        let decision = ReconnectPolicy.decide(exitCode: exitCode, hostWasReady: host?.isReadyForTerminal ?? false,
                                              attempt: attempt, autoReconnect: autoReconnect)
        switch decision {
        case .finished:
            let reason = exitCode.map { L10n.t("terminal.reason.exited", $0) } ?? L10n.t("terminal.reason.finished")
            note(reason)
            set(.ended(reason))
        case .retry(let delay):
            attempt += 1
            note(L10n.t("terminal.banner.lost", Int(delay), attempt, ReconnectPolicy.maxAttempts))
            set(.reconnecting(attempt))
            generation += 1
            let gen = generation
            retryTask?.cancel()
            retryTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard let self, gen == self.generation, !Task.isCancelled, !self.closing else { return }
                self.launch(banner: L10n.t("terminal.banner.reconnecting"))
            }
        case .giveUp:
            let reason = L10n.t("terminal.reason.lost", exitCode.map(String.init) ?? "—")
            note(reason)
            set(.ended(reason))
        }
    }

    nonisolated public func processFailedToStart(source: TerminalView, error: LocalProcessError) {
        Task { @MainActor in self.set(.ended(L10n.t("terminal.reason.failedStart"))) }
    }

    // MARK: Остальное из делегата

    nonisolated public func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    nonisolated public func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        let clean = Sanitize.text(title, maxLength: 60)
        Task { @MainActor in
            self.title = clean
            self.onTitle?(clean)
        }
    }

    nonisolated public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    // MARK: Управление

    /// Закрывает панель: процесс завершается, повторных запусков не будет.
    public func close() {
        closing = true
        generation += 1
        retryTask?.cancel()
        if view.process.running { view.process.terminate() }
        set(.ended(L10n.t("terminal.reason.closed")))
    }

    public func send(text: String) { view.send(txt: text) }

    public func setAutoReconnect(_ on: Bool) { autoReconnect = on }

    // MARK: Поиск по истории

    public func find(next: Bool) {
        guard !findText.isEmpty else { clearFind(); return }
        _ = next ? view.findNext(findText) : view.findPrevious(findText)
        let s = view.searchMatchSummary(findText)
        matches = s.total == 0 ? nil : s
    }

    public func clearFind() {
        view.clearSearch()
        matches = nil
    }

    // MARK: Текст (для проверок и копирования всего)

    public func allText() -> String {
        view.selectAll()
        let t = view.getSelection() ?? ""
        view.selectNone()
        return t
    }

    // MARK: Оформление

    public func apply(palette: TerminalPalette, prefs: TerminalPrefs) {
        func ns(_ hex: String) -> NSColor {
            let v = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                           blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        }
        func st(_ hex: String) -> SwiftTerm.Color {
            let v = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0
            return SwiftTerm.Color(red8: UInt16((v >> 16) & 0xFF), green8: UInt16((v >> 8) & 0xFF), blue8: UInt16(v & 0xFF))
        }
        view.installColors(palette.ansi.map(st))
        view.nativeBackgroundColor = ns(palette.background)
        view.nativeForegroundColor = ns(palette.foreground)
        view.caretColor = ns(palette.cursor)
        view.font = TerminalFonts.font(name: prefs.fontName, size: prefs.fontSize)
        view.optionAsMetaKey = prefs.optionAsMeta
        view.changeScrollback(prefs.scrollback)
        autoReconnect = prefs.autoReconnect
    }
}

public enum TerminalFonts {
    public static func font(name: String, size: Double) -> NSFont {
        if name != TerminalPrefs.systemFont, let f = NSFont(name: name, size: CGFloat(size)) { return f }
        return NSFont.monospacedSystemFont(ofSize: CGFloat(size), weight: .regular)
    }

    /// Моноширинные шрифты, реально установленные в системе.
    public static var available: [String] {
        let candidates = ["Menlo", "Monaco", "SF Mono", "Courier New", "Andale Mono", "JetBrains Mono", "Fira Code", "Hack"]
        return candidates.filter { NSFont(name: $0, size: 12) != nil }
    }
}
