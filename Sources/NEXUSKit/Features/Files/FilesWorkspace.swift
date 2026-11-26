import Foundation
import Combine

/// Файловые менеджеры всех серверов: у каждого сервера свой, и он переживает смену раздела.
@MainActor
public final class FilesWorkspace: ObservableObject {
    private var stores: [UUID: FilesStore] = [:]
    private var watchers: [UUID: [AnyCancellable]] = [:]
    private let operations: OperationsStore
    /// Завершение передачи (для уведомлений): сервер и запись очереди.
    public var onTransferFinished: ((TransferItem, ServerConnection) -> Void)?

    public init(operations: OperationsStore) { self.operations = operations }

    public func store(for connection: ServerConnection) -> FilesStore {
        if let s = stores[connection.id] { return s }
        let s = FilesStore(connection: connection)
        stores[connection.id] = s
        s.onTransferFinished = { [weak self, weak connection] item in
            if let connection { self?.onTransferFinished?(item, connection) }
        }
        let ops = operations
        // Передачи показываются и в общем индикаторе «Операции».
        s.queue.$items.sink { [weak self] items in
            for item in items where !item.state.isFinished {
                guard self?.tracked.contains(item.id) == false else { continue }
                self?.tracked.insert(item.id)
                let title = (item.direction == .upload ? "↑ " : item.direction == .download ? "↓ " : "⧉ ") + item.name
                ops.add(BackgroundOperation(id: item.id, title: title, progress: 0))
                var bag: [AnyCancellable] = []
                item.$done.throttle(for: .milliseconds(400), scheduler: DispatchQueue.main, latest: true).sink { _ in
                    ops.update(id: item.id, progress: item.total == 0 ? nil : item.fraction)
                }.store(in: &bag)
                item.$state.sink { st in
                    if st.isFinished { ops.remove(id: item.id) }
                }.store(in: &bag)
                self?.watchers[item.id] = bag
            }
        }.store(in: &subscriptions)
        return s
    }

    private var tracked = Set<UUID>()
    private var subscriptions = Set<AnyCancellable>()

    public func removeServer(_ id: UUID) {
        stores[id]?.shutdown()
        stores[id] = nil
    }

    public func shutdown() { stores.values.forEach { $0.shutdown() } }

    public func activeTransfers() -> Int { stores.values.reduce(0) { $0 + $1.queue.activeCount } }
}
