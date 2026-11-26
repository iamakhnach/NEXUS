import Foundation
import AppKit
import Combine

public enum FileSortKey: String, CaseIterable { case name, size, modified, permissions }

/// Что нужно сделать, пока пользователь отвечает на вопрос о конфликте имён.
public struct PendingConflict: Identifiable {
    public let id = UUID()
    public let names: [String]
    public let apply: (ConflictPolicy) -> Void
}

public struct EditorTarget: Identifiable, Equatable {
    public let path: String
    public var id: String { path }
}

public struct FileClipboard: Equatable {
    public var paths: [String]
    public var cut: Bool
}

/// Состояние файлового менеджера одного сервера: путь, список, выделение, буфер, операции и очередь передач.
@MainActor
public final class FilesStore: ObservableObject {
    public let connection: ServerConnection
    public let queue: TransferQueue

    @Published public private(set) var path = ""
    @Published public private(set) var entries: [SFTPEntry] = []
    @Published public private(set) var loading = false
    @Published public private(set) var error: String?
    @Published public var notice: String?
    @Published public var showHidden = false
    @Published public var filter = ""
    @Published public var selection: Set<String> = []
    @Published public var clipboard: FileClipboard?
    @Published public var sortKey: FileSortKey = .name
    @Published public var sortAscending = true
    @Published public private(set) var searchResults: [SFTPEntry]?
    @Published public private(set) var searching = false
    @Published public private(set) var back: [String] = []
    @Published public private(set) var forward: [String] = []
    @Published public var conflict: PendingConflict?
    @Published public var properties: SFTPEntry?
    @Published public var deleteRequest: [SFTPEntry]?
    @Published public private(set) var busy: String?
    /// Файл, открытый во встроенном редакторе конфигураций.
    @Published public var editorPath: EditorTarget?
    public var onTransferFinished: ((TransferItem) -> Void)?

    /// Пути, которые сейчас тащат внутри окна (перемещение в другую папку).
    var draggingPaths: [String] = []

    private var browseClient: SFTPClient?
    private var transferClient: SFTPClient?
    private var searchTask: Task<Void, Never>?
    private var loadGeneration = 0
    private var editWatchers: [UUID: Task<Void, Never>] = [:]
    private let tempRoot: URL
    private var cancellables = Set<AnyCancellable>()
    var onOperationChange: ((TransferItem) -> Void)?

    public init(connection: ServerConnection) {
        self.connection = connection
        self.tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-files-\(connection.id.uuidString)", isDirectory: true)
        weak var weakSelf: FilesStore?
        let conn = connection
        self.queue = TransferQueue(clientProvider: {
            if let s = await MainActor.run(body: { weakSelf }) { return try await s.transferChannel() }
            return try await conn.openSFTP()
        })
        weakSelf = self
        queue.onFinished = { [weak self] item in
            guard let self else { return }
            if case .failed(let m) = item.state { self.notice = "\(item.name): \(m)" }
            self.onTransferFinished?(item)
            if item.direction != .download { Task { await self.reloadQuietly() } }
        }
        queue.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
    }

    // MARK: Каналы

    private func browseChannel() async throws -> SFTPClient {
        if let c = browseClient, c.isConnected { return c }
        let c = try await connection.openSFTP()
        browseClient = c
        return c
    }

    fileprivate func transferChannel() async throws -> SFTPClient {
        if let c = transferClient, c.isConnected { return c }
        let c = try await connection.openSFTP()
        transferClient = c
        return c
    }

    /// Закрывает каналы и временные файлы (при отключении, удалении сервера, выходе).
    public func shutdown() {
        searchTask?.cancel()
        queue.cancelAll()
        editWatchers.values.forEach { $0.cancel() }
        editWatchers = [:]
        browseClient?.close(); browseClient = nil
        transferClient?.close(); transferClient = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: Навигация

    public var canGoBack: Bool { !back.isEmpty }
    public var canGoForward: Bool { !forward.isEmpty }
    public var canGoUp: Bool { path != "/" && !path.isEmpty }

    /// Первый показ: домашняя папка пользователя на сервере.
    public func start() async {
        guard path.isEmpty else { return }
        do {
            let c = try await browseChannel()
            let home = try await c.realpath(".")
            await load(home)
        } catch {
            self.error = describe(error)
        }
    }

    public func navigate(to newPath: String) {
        let target = SFTPPath.normalize(newPath.hasPrefix("/") ? newPath : SFTPPath.join(path.isEmpty ? "/" : path, newPath))
        Task { await load(target, history: .push) }
    }

    public func goBack() {
        guard let p = back.last else { return }
        Task { await load(p, history: .back) }
    }

    public func goForward() {
        guard let p = forward.last else { return }
        Task { await load(p, history: .forward) }
    }

    public func goUp() { if canGoUp { navigate(to: SFTPPath.parent(path)) } }

    public func refresh() { Task { await load(path, history: .none) } }

    private func reloadQuietly() async {
        guard !path.isEmpty, searchResults == nil else { return }
        await load(path, history: .none, quiet: true)
    }

    private enum History { case push, back, forward, none }

    private func load(_ target: String, history: History = .none, quiet: Bool = false) async {
        loadGeneration += 1
        let gen = loadGeneration
        if !quiet { loading = true }
        defer { if gen == loadGeneration { loading = false } }
        do {
            let c = try await browseChannel()
            var list = try await c.listDirectory(target)
            list = list.filter { SFTPPath.validName($0.name) }
            guard gen == loadGeneration else { return }
            if !path.isEmpty {
                switch history {
                case .push where target != path: back.append(path); forward = []
                case .back: forward.append(path); back.removeLast()
                case .forward: back.append(path); forward.removeLast()
                default: break
                }
            }
            path = target
            entries = list
            error = nil
            if history != .none { selection = []; filter = ""; clearSearch() }
            else { selection = selection.intersection(Set(list.map(\.path))) }
        } catch is CancellationError {
        } catch {
            guard gen == loadGeneration else { return }
            self.error = describe(error)
            if path.isEmpty { path = target }
        }
    }

    // MARK: Отображение

    /// Список для экрана: фильтр, скрытые, сортировка (папки всегда выше файлов).
    public var visibleEntries: [SFTPEntry] {
        let base = searchResults ?? entries
        var list = showHidden ? base : base.filter { !$0.isHidden }
        if searchResults == nil, !filter.isEmpty { list = list.filter { $0.name.localizedCaseInsensitiveContains(filter) } }
        return FilesStore.sorted(list, key: sortKey, ascending: sortAscending)
    }

    public nonisolated static func sorted(_ list: [SFTPEntry], key: FileSortKey, ascending: Bool) -> [SFTPEntry] {
        func lt(_ a: SFTPEntry, _ b: SFTPEntry) -> Bool {
            switch key {
            case .name: return a.name.localizedStandardCompare(b.name) == .orderedAscending
            case .size: return (a.attributes.size ?? 0) < (b.attributes.size ?? 0)
            case .modified: return (a.attributes.modifyTime ?? .distantPast) < (b.attributes.modifyTime ?? .distantPast)
            case .permissions: return a.attributes.mode < b.attributes.mode
            }
        }
        return list.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            if lt(a, b) { return ascending }
            if lt(b, a) { return !ascending }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    public func toggleSort(_ key: FileSortKey) {
        if sortKey == key { sortAscending.toggle() } else { sortKey = key; sortAscending = true }
    }

    var selectedEntries: [SFTPEntry] {
        let all = searchResults ?? entries
        return all.filter { selection.contains($0.path) }
    }

    func describe(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }

    private func fail(_ error: Error) { notice = describe(error) }

    // MARK: Поиск по имени

    public func clearSearch() {
        searchTask?.cancel()
        searchResults = nil
        searching = false
    }

    /// Рекурсивный поиск от текущей папки; ссылки не обходим, чтобы не зациклиться.
    public func search(_ query: String) {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { clearSearch(); return }
        searchTask?.cancel()
        searchResults = []
        searching = true
        let root = path
        searchTask = Task {
            do {
                let c = try await browseChannel()
                var found: [SFTPEntry] = []
                var queue = [root]
                var scanned = 0
                while !queue.isEmpty, found.count < 2000, scanned < 20000 {
                    try Task.checkCancellation()
                    let dir = queue.removeFirst()
                    guard let list = try? await c.listDirectory(dir) else { continue }
                    scanned += list.count
                    for e in list {
                        if e.name.localizedCaseInsensitiveContains(q) { found.append(e) }
                        if e.attributes.kind == .directory { queue.append(e.path) }
                    }
                    searchResults = found
                }
                if scanned >= 20000 || found.count >= 2000 { notice = L10n.t("files.search.truncated") }
            } catch is CancellationError {
            } catch { fail(error) }
            searching = false
        }
    }

    // MARK: Операции

    private func run(_ title: String, _ body: @escaping (SFTPClient) async throws -> Void) {
        Task {
            busy = title
            defer { busy = nil }
            do { try await body(try await browseChannel()) } catch is CancellationError {} catch { fail(error) }
            await reloadQuietly()
        }
    }

    public func createFolder(named name: String) {
        guard SFTPPath.validName(name) else { notice = L10n.t("files.error.badName"); return }
        let p = SFTPPath.join(path, name)
        run(L10n.t("files.busy.mkdir")) { c in
            try await c.makeDirectory(p)
            await MainActor.run { self.selection = [p] }
        }
    }

    public func rename(_ entry: SFTPEntry, to name: String) {
        guard SFTPPath.validName(name) else { notice = L10n.t("files.error.badName"); return }
        guard name != entry.name else { return }
        let to = SFTPPath.join(SFTPPath.parent(entry.path), name)
        run(L10n.t("files.busy.rename")) { c in
            try await c.rename(entry.path, to: to)
            await MainActor.run { self.selection = [to] }
        }
    }

    public func requestDelete(_ list: [SFTPEntry]) {
        guard !list.isEmpty else { return }
        deleteRequest = list
    }

    public func confirmDelete(_ list: [SFTPEntry]) {
        deleteRequest = nil
        let total = list.count
        run(L10n.t("files.busy.delete", total)) { c in
            for e in list { try await c.removeRecursively(e.path) }
        }
    }

    public func copyPath(_ list: [SFTPEntry]) {
        let text = list.map(\.path).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        notice = L10n.t("files.pathCopied")
    }

    public func copySelection(cut: Bool) {
        let paths = selectedEntries.map(\.path)
        guard !paths.isEmpty else { return }
        clipboard = FileClipboard(paths: paths, cut: cut)
    }

    public var canPaste: Bool { clipboard != nil && searchResults == nil }

    /// Вставить в текущую папку (или в указанную).
    public func paste(into dir: String? = nil) {
        guard let clip = clipboard else { return }
        let target = dir ?? path
        let sources = clip.paths
        Task {
            do {
                let c = try await browseChannel()
                var items: [(path: String, isDir: Bool)] = []
                for p in sources {
                    guard let a = try? await c.stat(p) else { notice = L10n.t("files.error.sourceGone", SFTPPath.lastComponent(p)); continue }
                    items.append((p, a.kind == .directory))
                }
                let names = items.map { SFTPPath.lastComponent($0.path) }
                let existing = Set(try await c.listDirectory(target).map(\.name))
                let clash = names.filter { existing.contains($0) }
                let go: (ConflictPolicy) -> Void = { policy in
                    if clip.cut { self.move(items.map(\.path), to: target, policy: policy) }
                    else { for it in items { self.queue.enqueue(.copy(remote: it.path, isDirectory: it.isDir, remoteDir: target, policy: policy)) } }
                    if clip.cut { self.clipboard = nil }
                }
                if clash.isEmpty { go(.overwrite) } else { conflict = PendingConflict(names: clash, apply: go) }
            } catch { fail(error) }
        }
    }

    /// Перемещение внутри сервера — переименование, данные не передаются.
    public func move(_ paths: [String], to dir: String, policy: ConflictPolicy = .keepBoth) {
        run(L10n.t("files.busy.move")) { c in
            let existing = Set(try await c.listDirectory(dir).map(\.name))
            var used = existing
            for p in paths {
                let name = SFTPPath.lastComponent(p)
                if SFTPPath.normalize(SFTPPath.parent(p)) == SFTPPath.normalize(dir) { continue }
                if SFTPPath.normalize(dir) == SFTPPath.normalize(p) || SFTPPath.normalize(dir).hasPrefix(SFTPPath.normalize(p) + "/") {
                    throw SFTPError.status(code: SFTPStatusCode.failure.rawValue, message: "нельзя переместить папку в саму себя", path: p)
                }
                var finalName = name
                if used.contains(name) {
                    switch policy {
                    case .skip: continue
                    case .keepBoth: finalName = SFTPPath.uniqueName(name, existing: used)
                    case .overwrite:
                        let a = try await c.lstat(SFTPPath.join(dir, name))
                        if a.kind == .directory { throw SFTPError.status(code: SFTPStatusCode.failure.rawValue, message: "папка с таким именем уже есть", path: SFTPPath.join(dir, name)) }
                        try await c.removeFile(SFTPPath.join(dir, name))
                    }
                }
                try await c.rename(p, to: SFTPPath.join(dir, finalName))
                used.insert(finalName)
            }
        }
    }

    // MARK: Передача

    public func upload(_ urls: [URL], into dir: String? = nil) {
        let target = dir ?? path
        guard !urls.isEmpty else { return }
        Task {
            do {
                let c = try await browseChannel()
                let existing = Set(try await c.listDirectory(target).map(\.name))
                let clash = urls.map(\.lastPathComponent).filter { existing.contains($0) }
                let go: (ConflictPolicy) -> Void = { policy in
                    for u in urls { self.queue.enqueue(.upload(local: u, remoteDir: target, policy: policy)) }
                }
                if clash.isEmpty { go(.overwrite) } else { conflict = PendingConflict(names: clash, apply: go) }
            } catch { fail(error) }
        }
    }

    public func download(_ list: [SFTPEntry], to dir: URL) {
        guard !list.isEmpty else { return }
        let clash = list.map(\.name).filter { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
        let go: (ConflictPolicy) -> Void = { policy in
            for e in list { self.queue.enqueue(.download(remote: e.path, isDirectory: e.isDirectory, localDir: dir, policy: policy)) }
        }
        if clash.isEmpty { go(.overwrite) } else { conflict = PendingConflict(names: clash, apply: go) }
    }

    /// Диалог выбора папки на Mac для скачивания.
    public func downloadWithPanel(_ list: [SFTPEntry]) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = L10n.t("files.download.choose")
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        if panel.runModal() == .OK, let url = panel.url { download(list, to: url) }
    }

    public func uploadWithPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = L10n.t("files.upload.choose")
        if panel.runModal() == .OK { upload(panel.urls) }
    }

    // MARK: Открытие

    /// Двойной щелчок: папка — войти, файл — открыть на Mac.
    public func open(_ entry: SFTPEntry) {
        if entry.isDirectory { navigate(to: entry.path); return }
        openOnMac(entry, sync: false)
    }

    /// Скачивает файл во временную папку и открывает программой по умолчанию.
    /// С `sync` изменения сохраняются обратно на сервер, пока приложение открыто.
    public func openOnMac(_ entry: SFTPEntry, sync: Bool) {
        guard entry.attributes.kind != .directory else { return }
        let size = entry.attributes.size ?? 0
        if size > 200 * 1_048_576 { notice = L10n.t("files.open.tooBig"); return }
        Task {
            busy = L10n.t("files.busy.open", entry.name)
            defer { busy = nil }
            do {
                let c = try await transferChannel()
                let dir = tempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let local = dir.appendingPathComponent(entry.name)
                try await c.download(remote: entry.path, to: local) { _, _ in }
                NSWorkspace.shared.open(local)
                if sync { watchEdits(local: local, remote: entry.path) }
            } catch { fail(error) }
        }
    }

    private func watchEdits(local: URL, remote: String) {
        let key = UUID()
        editWatchers[key] = Task { [weak self] in
            var last = (try? FileManager.default.attributesOfItem(atPath: local.path))?[.modificationDate] as? Date
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, !Task.isCancelled else { return }
                let now = (try? FileManager.default.attributesOfItem(atPath: local.path))?[.modificationDate] as? Date
                if let now, now != last {
                    // Дожидаемся, пока редактор закончит запись.
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    let settled = (try? FileManager.default.attributesOfItem(atPath: local.path))?[.modificationDate] as? Date
                    guard settled == now else { continue }
                    last = now
                    self.queue.enqueue(.upload(local: local, remoteDir: SFTPPath.parent(remote), policy: .overwrite))
                    // Имя временного файла совпадает с удалённым, поэтому путь назначения тот же.
                    self.notice = L10n.t("files.edit.saved", local.lastPathComponent)
                }
            }
        }
    }

    // MARK: Свойства

    public func showProperties(_ entry: SFTPEntry) { properties = entry }

    public func applyPermissions(_ entry: SFTPEntry, mode: UInt32) {
        run(L10n.t("files.busy.chmod")) { c in try await c.chmod(entry.path, mode: mode) }
        properties = nil
    }

    func stat(_ entry: SFTPEntry) async -> SFTPAttributes? {
        guard let c = try? await browseChannel() else { return nil }
        return try? await c.stat(entry.path)
    }

    /// Размер папки: сумма файлов внутри (ссылки не обходим).
    func folderSize(_ entry: SFTPEntry) async -> (bytes: UInt64, files: Int)? {
        guard let c = try? await browseChannel() else { return nil }
        var total: UInt64 = 0, count = 0
        var queue = [entry.path]
        while !queue.isEmpty {
            if Task.isCancelled { return nil }
            guard let list = try? await c.listDirectory(queue.removeFirst()) else { continue }
            for e in list {
                if e.attributes.kind == .directory { queue.append(e.path) }
                else { total += e.attributes.size ?? 0; count += 1 }
            }
        }
        return (total, count)
    }

    // MARK: Перетаскивание наружу

    /// Провайдер для перетаскивания в Finder: файл скачивается по запросу получателя.
    func itemProvider(for entries: [SFTPEntry]) -> NSItemProvider {
        draggingPaths = entries.map(\.path)
        let first = entries[0]
        let provider = NSItemProvider()
        provider.suggestedName = first.name
        let type = first.isDirectory ? "public.folder" : "public.data"
        provider.registerFileRepresentation(forTypeIdentifier: type, fileOptions: [], visibility: .all) { [weak self] completion in
            let progress = Progress(totalUnitCount: 100)
            guard let self else { completion(nil, false, SFTPError.cancelled); return progress }
            Task {
                do {
                    let dir = await MainActor.run { self.tempRoot.appendingPathComponent("drag-\(UUID().uuidString)", isDirectory: true) }
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    let c = try await self.transferChannel()
                    let local = dir.appendingPathComponent(first.name)
                    if first.isDirectory {
                        try await TransferRunner.download(remote: first.path, isDirectory: true, localDir: dir, policy: .overwrite,
                                                          client: c, resume: false) { _, _, _ in }
                    } else {
                        try await c.download(remote: first.path, to: local) { done, total in
                            progress.completedUnitCount = total == 0 ? 0 : Int64(Double(done) / Double(total) * 100)
                        }
                    }
                    completion(local, false, nil)
                } catch { completion(nil, false, error) }
            }
            return progress
        }
        return provider
    }
}
