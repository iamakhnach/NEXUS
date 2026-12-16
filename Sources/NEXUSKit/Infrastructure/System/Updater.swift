import Foundation
import CryptoKit

/// Выпуск приложения на GitHub.
public struct AppRelease: Equatable, Sendable {
    public let version: String
    public let pageURL: URL
    public let archiveName: String
    public let archiveURL: URL
    public let checksumsURL: URL
}

/// Разбор выпусков GitHub и замена приложения на новую версию.
public enum Updater {
    public static let repository = "iamakhnach/NEXUS"
    public static let latestReleaseURL = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    public static let releasesPageURL = URL(string: "https://github.com/\(repository)/releases")!
    public static let bundleID = "app.nexus.NEXUS"

    public enum Failure: LocalizedError, Equatable {
        case badResponse(Int), noAssets, checksum, wrongApp, unpack, notWritable

        public var errorDescription: String? {
            switch self {
            case .badResponse(let code): return L10n.t("update.error.response", code)
            case .noAssets: return L10n.t("update.error.noAssets")
            case .checksum: return L10n.t("update.error.checksum")
            case .wrongApp: return L10n.t("update.error.wrongApp")
            case .unpack: return L10n.t("update.error.unpack")
            case .notWritable: return L10n.t("update.error.notWritable")
            }
        }
    }

    /// Ответ `releases/latest`. Выпуск без файла для Mac или без контрольных сумм не годится.
    public static func parse(_ data: Data) throws -> AppRelease {
        struct Asset: Decodable { let name: String; let browser_download_url: URL }
        struct Release: Decodable { let tag_name: String; let html_url: URL; let assets: [Asset] }
        let r = try JSONDecoder().decode(Release.self, from: data)
        let version = r.tag_name.hasPrefix("v") ? String(r.tag_name.dropFirst()) : r.tag_name
        let name = "NEXUS-\(version)-mac.zip"
        guard let archive = r.assets.first(where: { $0.name == name }),
              let sums = r.assets.first(where: { $0.name == "SHA256SUMS" }) else { throw Failure.noAssets }
        return AppRelease(version: version, pageURL: r.html_url, archiveName: name,
                          archiveURL: archive.browser_download_url, checksumsURL: sums.browser_download_url)
    }

    /// Сравнение номеров по частям: 1.10.0 новее 1.9.3.
    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        candidate.compare(current, options: .numeric) == .orderedDescending
    }

    /// Проверяет файл по строке из `SHA256SUMS` («хеш  имя»).
    public static func matches(_ data: Data, named name: String, checksums: String) -> Bool {
        let expected = checksums.split(separator: "\n")
            .map { $0.split(separator: " ", omittingEmptySubsequences: true) }
            .first { $0.count == 2 && $0[1].drop { $0 == "*" } == name }?[0]
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return expected?.lowercased() == actual
    }

    /// Заменить можно только обычный бандл в доступной на запись папке (не из образа и не из карантинной копии).
    public static func canReplace(_ app: URL) -> Bool {
        app.pathExtension == "app"
            && !app.path.hasPrefix("/Volumes/") && !app.path.contains("/AppTranslocation/")
            && FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path)
    }

    /// Распаковывает архив и убеждается, что внутри целое приложение NEXUS нужной версии.
    public static func unpack(_ archive: URL, into directory: URL, version: String) throws -> URL {
        guard run("/usr/bin/ditto", ["-x", "-k", archive.path, directory.path]) == 0 else { throw Failure.unpack }
        let app = directory.appendingPathComponent("NEXUS.app")
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard info?["CFBundleIdentifier"] as? String == bundleID,
              info?["CFBundleShortVersionString"] as? String == version,
              run("/usr/bin/codesign", ["--verify", "--strict", app.path]) == 0 else { throw Failure.wrongApp }
        return app
    }

    /// Сценарий замены: дожидается выхода приложения, меняет бандл и при неудаче возвращает прежний.
    public static let swapScript = """
    while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
    old="$2.old"
    rm -rf "$old"
    mv "$2" "$old" || exit 1
    if mv "$3" "$2"; then rm -rf "$old"; else mv "$old" "$2"; fi
    [ -n "$4" ] && /usr/bin/open "$2"
    exit 0
    """

    /// Запускает замену; сценарий переживает завершение приложения.
    public static func startSwap(current: URL, replacement: URL, pid: Int32, relaunch: Bool) throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", swapScript, "nexus-update", String(pid), current.path, replacement.path, relaunch ? "1" : ""]
        try p.run()
        return p
    }

    private static func run(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}
