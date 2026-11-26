import Foundation
import Combine

public enum ConnectionStateFilter: String, CaseIterable, Identifiable {
    case all, listen, established, timeWait
    public var id: String { rawValue }
    public var title: String { L10n.t("net.state.\(rawValue)") }

    func matches(_ c: NetConnection) -> Bool {
        switch self {
        case .all: return true
        case .listen: return c.isListening
        case .established: return c.state == "ESTABLISHED"
        case .timeWait: return c.state == "TIME_WAIT"
        }
    }
}

public enum ProtoFilter: String, CaseIterable, Identifiable {
    case all, tcp, udp
    public var id: String { rawValue }
    public var title: String { self == .all ? L10n.t("net.proto.all") : rawValue.uppercased() }
}

/// Сетевой мониторинг: только чтение. Приложение не меняет сетевые настройки сервера,
/// поэтому не может прервать SSH-соединение.
@MainActor
public final class NetworkStore: ObservableObject {
    @Published public private(set) var snapshot: NetworkSnapshot?
    @Published public private(set) var error: String?
    @Published public private(set) var updatedAt: Date?
    @Published public var proto: ProtoFilter = .all
    @Published public var state: ConnectionStateFilter = .all
    @Published public var search = ""
    @Published public var interval: Double = 3 { didSet { restart() } }
    @Published public var paused = false
    @Published public private(set) var unsupported = false

    /// Последние скорости по интерфейсам (для графика-спарклайна).
    @Published public private(set) var rateHistory: [String: [Double]] = [:]
    public static let historyLength = 60
    public static let intervals: [Double] = [2, 3, 5, 10]

    private let runner: AdminRunner
    private let connection: ServerConnection
    private var loop: Task<Void, Never>?
    private var running = false

    init(runner: AdminRunner, connection: ServerConnection) { self.runner = runner; self.connection = connection }

    public func start() {
        running = true
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if !self.paused { await self.refreshOnce() }
                try? await Task.sleep(nanoseconds: UInt64(self.interval * 1_000_000_000))
            }
        }
    }

    public func stop() { running = false; loop?.cancel(); loop = nil }

    private func restart() { guard running else { return }; loop?.cancel(); loop = nil; start() }

    public func refreshOnce() async {
        guard connection.state == .connected else { return }
        do {
            let r = try await runner.run(NetworkScript.snapshot(gapSeconds: 1), timeout: 25)
            guard let s = NetworkParser.parse(r.stdout, gapSeconds: 1) else {
                unsupported = true; error = L10n.t("net.error.unsupported"); return
            }
            unsupported = false
            snapshot = s
            updatedAt = Date()
            error = nil
            for i in s.interfaces {
                var h = rateHistory[i.name] ?? []
                h.append((i.rxRate ?? 0) + (i.txRate ?? 0))
                if h.count > Self.historyLength { h.removeFirst(h.count - Self.historyLength) }
                rateHistory[i.name] = h
            }
        } catch is CancellationError {
        } catch { self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
    }

    public var visibleConnections: [NetConnection] {
        guard let s = snapshot else { return [] }
        return s.connections.filter { c in
            (proto == .all || c.proto.rawValue.lowercased() == proto.rawValue) && state.matches(c)
                && (search.isEmpty || c.localAddress.contains(search) || c.remoteAddress.contains(search) || String(c.localPort) == search
                    || String(c.remotePort) == search || (c.process ?? "").localizedCaseInsensitiveContains(search))
        }.sorted { ($0.isListening ? 0 : 1, $0.localPort, $0.remotePort) < ($1.isListening ? 0 : 1, $1.localPort, $1.remotePort) }
    }
}
