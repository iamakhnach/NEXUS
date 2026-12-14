import Foundation

@MainActor
final class LocalTerminalHost: TerminalHost {
    var isReadyForTerminal: Bool { true }

    func terminalLaunch(remoteCommand: String?) async throws -> TerminalLaunchSpec {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let executable = shell.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: shell) ? shell : "/bin/zsh"
        return TerminalLaunchSpec(executable: executable, arguments: ["-il"],
                                  environment: TerminalEnvironment.make(),
                                  currentDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
    }
}
