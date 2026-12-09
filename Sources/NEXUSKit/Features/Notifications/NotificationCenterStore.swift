import Foundation
import UserNotifications
import Combine

/// Доставка всплывающих уведомлений macOS.
public protocol SystemNotifier: AnyObject {
    func requestAuthorization()
    func deliver(id: UUID, title: String, body: String, sound: Bool)
}

public final class MacSystemNotifier: SystemNotifier {
    public init() {}

    /// Уведомления доступны только приложению в .app: у голого исполняемого файла нет идентификатора пакета.
    private var available: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundlePath.hasSuffix(".app") }

    public func requestAuthorization() {
        guard available else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    public func deliver(id: UUID, title: String, body: String, sound: Bool) {
        guard available else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        if sound { c.sound = .default }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id.uuidString, content: c, trigger: nil)) { _ in }
    }
}

/// Центр уведомлений: настройки, журнал, дедупликация, режим тишины и фоновая проверка серверов.
@MainActor
public final class NotificationCenterStore: ObservableObject {
    @Published public var settings: NotificationSettings { didSet { if settings != oldValue { saveSettings() } } }
    @Published public private(set) var log: [AppNotification]

    private let settingsStore: JSONFileStore<NotificationSettings>
    private let logStore: JSONFileStore<[AppNotification]>
    private let notifier: SystemNotifier
    private var deduper = EventDeduper()
    private var evaluators: [UUID: WatchEvaluator] = [:]
    private var lostServers: Set<UUID> = []
    /// Серверы, чью потерю связи мы ожидаем (перезагрузка/выключение по команде пользователя), и до какого времени.
    private var expectedLoss: [UUID: Date] = [:]
    private var lastSample: [UUID: Date] = [:]
    private var inFlight: Set<UUID> = []
    private var loop: Task<Void, Never>?
    private weak var connections: ConnectionManager?
    private weak var admin: AdminWorkspace?
    public static let maxLog = 200
    public var sampleInterval: TimeInterval = 30
    public var now: () -> Date = Date.init
    /// Проигрывание звука; приложение подставляет настоящее, проверки — своё.
    public var playSound: (AppSound) -> Void = { _ in }

    public init(notifier: SystemNotifier = MacSystemNotifier(),
                settingsStore: JSONFileStore<NotificationSettings> = JSONFileStore(fileName: "notifications.json"),
                logStore: JSONFileStore<[AppNotification]> = JSONFileStore(fileName: "notification-log.json")) {
        self.notifier = notifier; self.settingsStore = settingsStore; self.logStore = logStore
        settings = settingsStore.loadOrNil() ?? NotificationSettings()
        log = logStore.loadOrNil() ?? []
    }

    public var unreadCount: Int { log.filter { !$0.read }.count }

    private func saveSettings() { try? settingsStore.save(settings) }
    private func saveLog() {
        if log.count > Self.maxLog { log.removeFirst(log.count - Self.maxLog) }
        try? logStore.save(log)
    }

    public func requestAuthorization() { notifier.requestAuthorization() }
    public func markAllRead() { for i in log.indices { log[i].read = true }; saveLog() }
    public func clear() { log = []; saveLog() }

    // MARK: Звуки

    /// Звук события без уведомления: учитывает общий выключатель, режим тишины и выбор серверов.
    public func chime(_ sound: AppSound, serverID: UUID? = nil) {
        guard settings.sound, !settings.quiet.isActive(at: now()), settings.allows(server: serverID) else { return }
        playSound(sound)
    }

    public var clicksAllowed: Bool { settings.sound && settings.clicks != false && !settings.quiet.isActive(at: now()) }

    public static func sound(for kind: NotificationKind) -> AppSound {
        switch kind {
        case .serverDisconnected: return .disconnected
        case .serverReconnected: return .connected
        case .cpuHigh, .ramHigh, .diskLow, .cpuTemp, .gpuTemp: return .alert
        case .serviceFailed, .scenarioError: return .error
        case .taskFinished, .transferFinished: return .success
        }
    }

    // MARK: Публикация

    /// Единая точка: проверяет включён ли тип и сервер, подавляет повторы, учитывает режим тишины.
    @discardableResult
    public func post(_ kind: NotificationKind, serverID: UUID?, serverName: String, title: String, body: String,
                     dedupeKey: String? = nil, minInterval: TimeInterval = 0, sound: AppSound? = nil) -> Bool {
        guard settings.rule(kind).enabled, settings.allows(server: serverID) else { return false }
        // Тексты могут содержать данные с сервера (имена служб, задач, файлов): управляющие символы убираем.
        let title = Sanitize.text(title, maxLength: 200), body = Sanitize.text(body, maxLength: 500), serverName = Sanitize.text(serverName, maxLength: 100)
        let t = now()
        if let key = dedupeKey, !deduper.shouldDeliver(key: key, now: t, minInterval: minInterval) { return false }
        let silent = settings.quiet.isActive(at: t) || !settings.systemNotifications
        let n = AppNotification(id: UUID(), date: t, kind: kind, serverID: serverID, serverName: serverName, title: title, body: body, silent: silent, read: false)
        log.append(n)
        saveLog()
        // Звук играет само приложение, поэтому всплывающее окно macOS показывается без своего.
        if !silent { notifier.deliver(id: n.id, title: title, body: body, sound: false) }
        if !silent && settings.sound { playSound(sound ?? Self.sound(for: kind)) }
        return true
    }

    // MARK: Источники событий

    public func expectLoss(serverID: UUID, seconds: TimeInterval) {
        if seconds <= 0 { expectedLoss[serverID] = nil } else { expectedLoss[serverID] = now().addingTimeInterval(seconds) }
    }

    public func connectionTransition(_ c: ServerConnection, from old: ConnectionState, to new: ConnectionState) {
        let id = c.id, name = c.profile.name
        if old == .connected, new != .connected, !c.disconnectedByUser, (expectedLoss[id].map { $0 < now() } ?? true) {
            lostServers.insert(id)
            evaluators[id] = nil
            post(.serverDisconnected, serverID: id, serverName: name, title: L10n.t("notif.title.serverDisconnected", name),
                 body: L10n.t("notif.body.serverDisconnected"), dedupeKey: "disc|\(id)", minInterval: 60)
        } else if new == .connected, lostServers.contains(id) {
            lostServers.remove(id)
            post(.serverReconnected, serverID: id, serverName: name, title: L10n.t("notif.title.serverReconnected", name),
                 body: L10n.t("notif.body.serverReconnected"), dedupeKey: "reconn|\(id)", minInterval: 30)
        } else if new == .connected || c.disconnectedByUser {
            if new == .connected, old != .connected { chime(.connected, serverID: id) }
            else if old == .connected, new != .connected { chime(.disconnected, serverID: id) }
            lostServers.remove(id)
            if new == .connected { expectedLoss[id] = nil }
        }
    }

    public func transferFinished(_ item: TransferItem, serverName: String, serverID: UUID) {
        switch item.state {
        case .done:
            post(.transferFinished, serverID: serverID, serverName: serverName, title: L10n.t("notif.title.transferOk", serverName),
                 body: item.name, dedupeKey: "xfer|\(item.id)", minInterval: 1)
        case .failed(let m):
            post(.transferFinished, serverID: serverID, serverName: serverName, title: L10n.t("notif.title.transferFail", serverName),
                 body: "\(item.name): \(m)", dedupeKey: "xfer|\(item.id)", minInterval: 1, sound: .error)
        default: break
        }
    }

    /// Завершение фоновой команды: уведомления нет, только звук. Отменённый запуск молчит.
    public func commandFinished(_ run: CommandRun) {
        guard run.error != L10n.t("cmd.run.cancelled") else { return }
        chime(run.exitCode == 0 ? .success : .error, serverID: run.serverID)
    }

    public func scenarioFinished(_ run: ScenarioRun) {
        guard run.status == .failed else { return }
        post(.scenarioError, serverID: run.serverID, serverName: run.serverName, title: L10n.t("notif.title.scenarioError", run.serverName),
             body: L10n.t("notif.body.scenarioError", run.scenarioName, run.failureReason ?? ""), dedupeKey: "scn|\(run.id)", minInterval: 1)
    }

    // MARK: Фоновая проверка серверов

    private var watchedKinds: [NotificationKind] { [.cpuHigh, .ramHigh, .diskLow, .cpuTemp, .gpuTemp, .serviceFailed, .taskFinished] }
    private var watchEnabled: Bool { watchedKinds.contains { settings.rule($0).enabled } }

    public func attach(connections: ConnectionManager, admin: AdminWorkspace) {
        self.connections = connections
        self.admin = admin
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                self?.tick()
            }
        }
    }

    public func stop() { loop?.cancel(); loop = nil }

    private func tick() {
        guard watchEnabled, let connections, let admin else { return }
        let t = now()
        for c in connections.allConnections where c.state == .connected && settings.allows(server: c.id) {
            if inFlight.contains(c.id) { continue }
            if let last = lastSample[c.id], t.timeIntervalSince(last) < sampleInterval { continue }
            lastSample[c.id] = t
            inFlight.insert(c.id)
            let bundle = admin.bundle(for: c)
            let id = c.id, name = c.profile.name
            Task { [weak self] in
                let out = try? await bundle.runner.run(WatchScript.sample(gapSeconds: 1), timeout: 20)
                await MainActor.run { self?.inFlight.remove(id) }
                guard let out, let sample = WatchScript.parse(out.stdout) else { return }
                await MainActor.run { self?.ingest(sample, serverID: id, serverName: name) }
            }
        }
    }

    /// Обработка очередного замера сервера (вызывается фоновой проверкой; доступна для проверок).
    public func ingest(_ sample: WatchSample, serverID: UUID, serverName: String) {
        var ev = evaluators[serverID] ?? WatchEvaluator()
        let events = ev.evaluate(sample, settings: settings, serverName: serverName, now: now())
        evaluators[serverID] = ev
        for e in events { post(e.kind, serverID: serverID, serverName: serverName, title: e.title, body: e.body) }
    }
}
