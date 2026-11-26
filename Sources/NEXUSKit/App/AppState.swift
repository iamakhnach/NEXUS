import SwiftUI

/// Состояние приложения, которое восстанавливается между запусками.
/// Чувствительных данных здесь нет.
@MainActor
public final class AppState: ObservableObject {
    public struct Persisted: Codable, Equatable {
        public var selectedSection: AppSection = .dashboard
        public var sidebarWidth: Double = AppState.defaultSidebarWidth
        public var sidebarCollapsed: Bool = false
        public var selectedServerID: UUID?

        public init() {}

        enum CodingKeys: String, CodingKey {
            case selectedSection, sidebarWidth, sidebarCollapsed, selectedServerID
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Persisted()
            selectedSection = try c.decodeIfPresent(AppSection.self, forKey: .selectedSection) ?? d.selectedSection
            sidebarWidth = try c.decodeIfPresent(Double.self, forKey: .sidebarWidth) ?? d.sidebarWidth
            sidebarCollapsed = try c.decodeIfPresent(Bool.self, forKey: .sidebarCollapsed) ?? d.sidebarCollapsed
            selectedServerID = try c.decodeIfPresent(UUID.self, forKey: .selectedServerID)
        }
    }

    nonisolated public static let defaultSidebarWidth: Double = 224
    nonisolated public static let sidebarWidthRange: ClosedRange<Double> = 180...320
    nonisolated public static let collapsedSidebarWidth: Double = 56

    @Published public var selectedSection: AppSection { didSet { scheduleSave() } }
    @Published public var sidebarCollapsed: Bool { didSet { scheduleSave() } }
    @Published public var selectedServerID: UUID? { didSet { scheduleSave() } }
    @Published public var sidebarWidth: Double {
        didSet {
            let clamped = Self.clampSidebarWidth(sidebarWidth)
            if clamped != sidebarWidth { sidebarWidth = clamped; return }
            scheduleSave()
        }
    }

    /// Не сохраняется: окно быстрого перехода (⌘K).
    @Published public var isPaletteVisible = false

    private let store: JSONFileStore<Persisted>
    private var saveTask: Task<Void, Never>?

    public init(store: JSONFileStore<Persisted>? = nil) {
        let s = store ?? JSONFileStore<Persisted>(fileName: "state.json")
        self.store = s
        let p = s.loadOrNil() ?? Persisted()
        self.selectedSection = p.selectedSection
        self.sidebarCollapsed = p.sidebarCollapsed
        self.selectedServerID = p.selectedServerID
        self.sidebarWidth = Self.clampSidebarWidth(p.sidebarWidth)
    }

    public static func clampSidebarWidth(_ w: Double) -> Double {
        min(max(w, sidebarWidthRange.lowerBound), sidebarWidthRange.upperBound)
    }

    public var effectiveSidebarWidth: Double {
        sidebarCollapsed ? Self.collapsedSidebarWidth : sidebarWidth
    }

    public func resetLayout() {
        sidebarWidth = Self.defaultSidebarWidth
        sidebarCollapsed = false
    }

    public func togglePalette() { isPaletteVisible.toggle() }

    /// Сохранение с задержкой, чтобы не писать файл на каждый пиксель перетаскивания.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    public func saveNow() {
        saveTask?.cancel()
        let p = Persisted(
            selectedSection: selectedSection, sidebarWidth: sidebarWidth,
            sidebarCollapsed: sidebarCollapsed, selectedServerID: selectedServerID)
        do { try store.save(p) } catch { Log.storage.error("\(error.localizedDescription, privacy: .public)") }
    }
}

extension AppState.Persisted {
    init(selectedSection: AppSection, sidebarWidth: Double, sidebarCollapsed: Bool, selectedServerID: UUID?) {
        self.init()
        self.selectedSection = selectedSection
        self.sidebarWidth = sidebarWidth
        self.sidebarCollapsed = sidebarCollapsed
        self.selectedServerID = selectedServerID
    }
}
