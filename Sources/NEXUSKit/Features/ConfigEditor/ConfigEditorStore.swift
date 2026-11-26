import Foundation
import Combine

@MainActor
public final class ConfigEditorStore: ObservableObject {
    public enum State: Equatable {
        case loading
        case ready
        case failed(String)
        /// Нужен контролируемый режим с повышением прав.
        case needsElevation
    }

    @Published public private(set) var state: State = .loading
    @Published public var text = "" { didSet { if text != oldValue { revalidate() } } }
    @Published public private(set) var snapshot: ConfigSnapshot?
    @Published public var format: ConfigFormat = .plain { didSet { revalidate() } }
    @Published public private(set) var syntaxError: String?
    @Published public private(set) var saving = false
    @Published public var notice: String?
    @Published public var conflict = false
    @Published public private(set) var lastBackup: String?

    public let path: String
    private let connection: ServerConnection
    private let bundle: AdminBundle
    private var client: SFTPClient?
    private var service: ConfigFileService!

    public init(connection: ServerConnection, bundle: AdminBundle, path: String) {
        self.connection = connection; self.bundle = bundle; self.path = path
        service = ConfigFileService(client: { [weak self] in
            guard let self else { throw SFTPError.cancelled }
            return try await self.channel()
        })
    }

    public var isDirty: Bool { snapshot.map { $0.text != text } ?? false }
    public var isElevated: Bool { snapshot?.elevated ?? false }
    public var fileName: String { (path as NSString).lastPathComponent }

    private func channel() async throws -> SFTPClient {
        if let c = client, c.isConnected { return c }
        let c = try await connection.openSFTP()
        client = c
        return c
    }

    public func close() { client?.close(); client = nil }

    private func revalidate() { syntaxError = SyntaxHighlighter.validate(text, format: format) }

    // MARK: Загрузка

    public func load() {
        state = .loading
        Task {
            do { apply(try await service.load(path: path)) } catch ConfigError.needsElevation { state = .needsElevation }
            catch { state = .failed(describe(error)) }
        }
    }

    private func apply(_ s: ConfigSnapshot) {
        snapshot = s
        text = s.text
        format = ConfigFormat.detect(path: path, firstLine: s.text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? "")
        conflict = false
        state = .ready
    }

    private func describe(_ e: Error) -> String { (e as? LocalizedError)?.errorDescription ?? e.localizedDescription }

    /// Открывает файл через sudo (пароль запрашивается один раз для этого действия).
    public func loadElevated() {
        guard let script = ConfigFileService.elevatedReadScript(path: path) else { state = .failed(L10n.t("config.error.read")); return }
        state = .loading
        Task {
            do {
                let out = try await bundle.executor.runAndWait(title: L10n.t("config.sudo.read", path), script: script)
                guard out.ok else { throw ConfigError.failed(out.message) }
                apply(try ConfigFileService.parseElevatedRead(stdout: out.stdout, path: path))
            } catch { state = .failed(describe(error)) }
        }
    }

    // MARK: Сохранение

    public func save(force: Bool = false) {
        guard let base = snapshot, !saving else { return }
        saving = true
        let newText = text
        Task {
            defer { saving = false }
            do {
                if base.elevated { try await saveElevated(base, newText, force: force) }
                else {
                    let r = try await service.save(base, newText: newText, force: force)
                    snapshot = r.snapshot
                    lastBackup = r.backupPath
                    notice = L10n.t("config.saved", r.backupPath ?? "—")
                }
                conflict = false
            } catch ConfigError.conflict {
                conflict = true
            } catch ConfigError.needsElevation {
                notice = L10n.t("config.error.needsElevationSave")
                state = .needsElevation
            } catch { notice = describe(error) }
        }
    }

    private func saveElevated(_ base: ConfigSnapshot, _ newText: String, force: Bool) async throws {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        guard let script = ConfigFileService.elevatedSaveScript(base: base, newText: newText, force: force, stamp: f.string(from: Date())) else {
            throw ConfigError.tooLarge(UInt64(newText.utf8.count))
        }
        let out = try await bundle.executor.runAndWait(title: L10n.t("config.sudo.write", path), script: script)
        if out.exitCode == 3 { throw ConfigError.conflict }
        guard out.ok else { throw ConfigError.failed(out.message) }
        let backup = out.stdout.split(separator: "\n").first { $0.hasPrefix("BACKUP=") }.map { String($0.dropFirst(7)) }
        snapshot = ConfigSnapshot(path: base.path, text: newText, sha256: ConfigHash.sha256(newText), size: UInt64(newText.utf8.count), modified: nil, mode: nil, elevated: true)
        lastBackup = backup
        notice = L10n.t("config.saved", backup ?? "—")
    }

    /// Перечитывает файл с сервера (несохранённые правки теряются — подтверждение запрашивает интерфейс).
    public func reload() {
        if snapshot?.elevated == true { loadElevated() } else { load() }
    }

    /// Отмена несохранённых правок.
    public func revert() { if let s = snapshot { text = s.text } }
}
