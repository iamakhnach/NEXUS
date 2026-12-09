import SwiftUI

/// Единый источник оформления для всего приложения.
@MainActor
public final class ThemeStore: ObservableObject {
    public struct Persisted: Codable {
        public var selectedID: String
        public var custom: [Theme]
        /// Эффект «падающий код» для темы «Матрица» (по умолчанию включён).
        public var matrixRain: Bool?
    }

    @Published public private(set) var custom: [Theme] { didSet { cache = nil } }
    @Published public private(set) var selectedID: String { didSet { cache = nil } }
    /// Тема и палитра считаются один раз на выбор: к `palette` обращаются сотни раз за перерисовку, а разбор цветов из строк дорог.
    private var cache: (theme: Theme, palette: Palette)?
    @Published public private(set) var matrixRain: Bool

    private let store: JSONFileStore<Persisted>

    public init(store: JSONFileStore<Persisted>? = nil) {
        let s = store ?? JSONFileStore<Persisted>(fileName: "themes.json")
        self.store = s
        let loaded = s.loadOrNil()
        // Битые пользовательские темы отбрасываем, чтобы они не ломали интерфейс.
        self.custom = (loaded?.custom ?? []).filter { (try? $0.validate()) != nil }
        self.selectedID = loaded?.selectedID ?? BuiltInThemes.standard.id
        self.matrixRain = loaded?.matrixRain ?? true
    }

    public var all: [Theme] { BuiltInThemes.all + custom }

    private var resolved: (theme: Theme, palette: Palette) {
        if let c = cache { return c }
        let t = all.first { $0.id == selectedID } ?? BuiltInThemes.standard
        let c = (t, t.palette)
        cache = c
        return c
    }

    public var current: Theme { resolved.theme }

    public var palette: Palette { resolved.palette }

    /// Эффект показывается только в теме «Матрица» и только если он включён.
    public var showsMatrixRain: Bool { matrixRain && selectedID == BuiltInThemes.matrix.id }

    public func setMatrixRain(_ on: Bool) {
        matrixRain = on
        persist()
    }

    public func select(_ id: String) {
        guard all.contains(where: { $0.id == id }) else { return }
        selectedID = id
        persist()
    }

    /// Создаёт пользовательскую копию темы и выбирает её.
    @discardableResult
    public func duplicate(_ theme: Theme) -> Theme {
        var copy = theme
        copy.id = "custom.\(UUID().uuidString)"
        copy.name = "\(theme.name) (\(L10n.t("settings.theme.copySuffix")))"
        copy.isBuiltIn = false
        custom.append(copy)
        selectedID = copy.id
        persist()
        return copy
    }

    /// Обновляет пользовательскую тему. Встроенные темы не изменяются.
    public func update(_ theme: Theme) {
        guard !theme.isBuiltIn, let i = custom.firstIndex(where: { $0.id == theme.id }) else { return }
        custom[i] = theme
        persist()
    }

    public func delete(id: String) {
        guard custom.contains(where: { $0.id == id }) else { return }
        custom.removeAll { $0.id == id }
        if selectedID == id { selectedID = BuiltInThemes.standard.id }
        persist()
    }

    public func export(id: String, to url: URL) throws {
        guard let theme = all.first(where: { $0.id == id }) else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(theme).write(to: url, options: .atomic)
    }

    /// Импортирует тему из JSON. Всегда получает новый идентификатор и становится пользовательской.
    @discardableResult
    public func importTheme(from url: URL) throws -> Theme {
        let data = try Data(contentsOf: url)
        var theme: Theme
        do {
            theme = try JSONDecoder().decode(Theme.self, from: data)
        } catch {
            throw NexusError.themeInvalid(error.localizedDescription)
        }
        try theme.validate()
        theme.id = "custom.\(UUID().uuidString)"
        theme.isBuiltIn = false
        custom.append(theme)
        selectedID = theme.id
        persist()
        return theme
    }

    private func persist() {
        do {
            try store.save(Persisted(selectedID: selectedID, custom: custom, matrixRain: matrixRain))
        } catch {
            Log.theme.error("\(error.localizedDescription, privacy: .public)")
        }
    }
}
