import Foundation
import CryptoKit
import NEXUSKit

@MainActor
func runUpdateChecks() async {
    await test("Обновление: разбор выпуска, номера версий и контрольные суммы") {
        let json = """
        {"tag_name":"v1.2.0","html_url":"https://example.com/r","assets":[
          {"name":"NEXUS-1.2.0-mac.zip","browser_download_url":"https://example.com/mac.zip"},
          {"name":"SHA256SUMS","browser_download_url":"https://example.com/sums"}]}
        """
        let release = try Updater.parse(Data(json.utf8))
        check(release.version == "1.2.0" && release.archiveName == "NEXUS-1.2.0-mac.zip")
        check(throwsError { _ = try Updater.parse(Data(json.replacingOccurrences(of: "SHA256SUMS", with: "x").utf8)) },
              "выпуск без контрольных сумм не принимается")

        check(Updater.isNewer("1.10.0", than: "1.9.3"))
        check(!Updater.isNewer("1.0.0", than: "1.0.0") && !Updater.isNewer("1.0.0", than: "1.0.1"))

        let data = Data("nexus".utf8)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        check(Updater.matches(data, named: "a.zip", checksums: "000  b.zip\n\(hash)  a.zip\n"))
        check(!Updater.matches(data, named: "a.zip", checksums: "\(hash)  b.zip\n"), "чужое имя")
        check(!Updater.matches(Data("x".utf8), named: "a.zip", checksums: "\(hash)  a.zip\n"), "изменённый файл")
    }

    await test("Обновление: замена бандла и откат") {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("nexus upd \(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let current = root.appendingPathComponent("NEXUS.app"), next = root.appendingPathComponent("new.app")
        for (dir, text) in [(current, "old"), (next, "new")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: dir.appendingPathComponent("v"))
        }
        check(Updater.canReplace(current))
        check(!Updater.canReplace(URL(fileURLWithPath: "/Volumes/NEXUS/NEXUS.app")), "из образа не заменяем")

        // Несуществующий PID: сценарий не должен ждать и не должен ничего открывать.
        try Updater.startSwap(current: current, replacement: next, pid: 999_999_999, relaunch: false).waitUntilExit()
        check((try? String(contentsOf: current.appendingPathComponent("v"), encoding: .utf8)) == "new")
        try Updater.startSwap(current: current, replacement: next, pid: 999_999_999, relaunch: false).waitUntilExit()
        check((try? String(contentsOf: current.appendingPathComponent("v"), encoding: .utf8)) == "new",
              "новой версии нет: прежняя остаётся на месте")
    }
}
