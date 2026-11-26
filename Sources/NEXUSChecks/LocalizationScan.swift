import Foundation

private func captures(_ pattern: String, in text: String, options: NSRegularExpression.Options = []) -> [String] {
    guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
    let range = NSRange(text.startIndex..., in: text)
    return re.matches(in: text, range: range).compactMap { m in
        Range(m.range(at: 1), in: text).map { String(text[$0]) }
    }
}

/// Каждый ключ L10n.t("…") в исходниках должен быть переведён в ru.lproj.
@MainActor
func runLocalizationScan() async {
    await test("Локализация: все ключи из исходников есть в Localizable.strings") {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("NEXUSKit")
        let stringsURL = root.appendingPathComponent("Resources/ru.lproj/Localizable.strings")
        let strings = try String(contentsOf: stringsURL, encoding: .utf8)
        let defined = Set(captures("^\"([^\"]+)\"\\s*=", in: strings, options: [.anchorsMatchLines]))
        check(defined.count > 50, "словарь пуст?")

        var used = Set<String>()
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects ?? []
        for case let url as URL in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            used.formUnion(captures("L10n\\.t\\(\"([A-Za-z0-9_.]+)\"", in: text))
        }
        check(used.count > 50)
        for key in used.sorted() where !defined.contains(key) {
            check(false, "нет перевода для ключа \(key)")
        }
    }
}
