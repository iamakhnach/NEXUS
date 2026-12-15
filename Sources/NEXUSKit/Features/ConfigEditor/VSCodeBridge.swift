import AppKit
import Foundation

enum VSCodeBridge {
    @MainActor static var application: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.VSCode")
    }

    static func validExtensionID(_ value: String) -> Bool {
        value.utf8.count <= 200 &&
        value.range(of: #"\A[A-Za-z0-9][A-Za-z0-9-]*\.[A-Za-z0-9][A-Za-z0-9-]*\z"#,
                    options: .regularExpression) != nil
    }

    static func install(_ argument: String, in application: URL) async throws {
        let cli = application.appendingPathComponent("Contents/Resources/app/bin/code")
        guard FileManager.default.isExecutableFile(atPath: cli.path) else {
            throw ConfigError.failed(L10n.t("config.vscode.missing"))
        }
        let result = try await ProcessRunner.run(executable: cli.path,
                                                 arguments: ["--install-extension", argument], timeout: 180)
        guard result.exitCode == 0, !result.timedOut else {
            let details = Sanitize.text(result.stderr, maxLength: 300)
            throw ConfigError.failed(details.isEmpty ? L10n.t("config.vscode.failed") : details)
        }
    }
}
