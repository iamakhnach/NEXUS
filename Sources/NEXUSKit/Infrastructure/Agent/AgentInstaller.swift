import Foundation
import CryptoKit

// MARK: - Релиз агента (бинарники внутри приложения)

public struct AgentRelease: Codable, Equatable, Sendable {
    public var version: String
    public var protocolVersion: Int
    /// "linux-amd64" → SHA-256 бинарника
    public var binaries: [String: String]

    enum CodingKeys: String, CodingKey {
        case version, binaries
        case protocolVersion = "protocol"
    }

    public init(version: String, protocolVersion: Int, binaries: [String: String]) {
        self.version = version; self.protocolVersion = protocolVersion; self.binaries = binaries
    }
}

public protocol AgentBinaryProvider: Sendable {
    var release: AgentRelease { get }
    /// Бинарник для платформы вида "linux-amd64"; сумма проверяется по манифесту.
    func binary(for platform: String) throws -> Data
}

/// Бинарники, собранные scripts/build-agent.sh и вложенные в приложение (папка Agent).
public struct BundledAgentBinaries: AgentBinaryProvider {
    public let release: AgentRelease
    private let directory: URL

    public init?() {
        guard let manifest = NexusResources.bundle.url(forResource: "manifest", withExtension: "json", subdirectory: "Agent"),
              let data = try? Data(contentsOf: manifest),
              let rel = try? JSONDecoder().decode(AgentRelease.self, from: data) else { return nil }
        release = rel
        directory = manifest.deletingLastPathComponent()
    }

    public func binary(for platform: String) throws -> Data {
        guard let expected = release.binaries[platform] else { throw AgentError.unsupportedPlatform(platform) }
        let data = try Data(contentsOf: directory.appendingPathComponent("nexus-agent-\(platform)"))
        guard AgentInstaller.sha256Hex(data) == expected else { throw AgentError.checksumMismatch }
        return data
    }
}

/// Бинарники из каталога (для проверок на этом Mac).
public struct DirectoryAgentBinaries: AgentBinaryProvider {
    public let release: AgentRelease
    private let files: [String: URL]

    public init(version: String, protocolVersion: Int = 1, files: [String: URL]) throws {
        var sums: [String: String] = [:]
        for (platform, url) in files { sums[platform] = AgentInstaller.sha256Hex(try Data(contentsOf: url)) }
        release = AgentRelease(version: version, protocolVersion: protocolVersion, binaries: sums)
        self.files = files
    }

    public func binary(for platform: String) throws -> Data {
        guard let url = files[platform] else { throw AgentError.unsupportedPlatform(platform) }
        return try Data(contentsOf: url)
    }
}

// MARK: - Установщик

public enum AgentInstallStep: String, Sendable, CaseIterable {
    case detect, upload, verify, activate, start
    public var title: String { L10n.t("agent.step.\(rawValue)") }
}

public struct AgentVersionInfo: Codable, Equatable, Sendable {
    public var name: String
    public var version: String
    public var protocolVersion: Int
    public var os: String
    public var arch: String

    enum CodingKeys: String, CodingKey {
        case name, version, os, arch
        case protocolVersion = "protocol"
    }
}

public enum AgentInstallation: Equatable, Sendable {
    case notInstalled
    case installed(AgentVersionInfo)
    case broken(String)
}

public struct ServiceResult: Codable, Equatable, Sendable {
    public var mode: String
    public var running: Bool
    public var note: String?
    public var lingerEnabled: Bool?
}

/// Устанавливает, обновляет и удаляет агента на сервере. Все действия идут командами по SSH
/// без root: файлы только в каталоге агента (по умолчанию ~/.local/share/nexus-agent).
public struct AgentInstaller: Sendable {
    public static let defaultDirectory = "$HOME/.local/share/nexus-agent"

    public var directory: String
    public var supportedOS: Set<String>
    public var provider: AgentBinaryProvider?

    public init(directory: String = AgentInstaller.defaultDirectory, supportedOS: Set<String> = ["Linux"],
                provider: AgentBinaryProvider? = BundledAgentBinaries()) {
        self.directory = directory
        self.supportedOS = supportedOS
        self.provider = provider
    }

    /// Каталог можно переопределить NEXUS_AGENT_DIR (разработка и проверки).
    public static func standard() -> AgentInstaller {
        AgentInstaller(directory: ProcessInfo.processInfo.environment["NEXUS_AGENT_DIR"] ?? defaultDirectory)
    }

    // MARK: Вспомогательное

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Каталог попадает в shell-команды, поэтому допускаются только безопасные символы.
    func validatedDirectory() throws -> String {
        guard directory.range(of: #"^[A-Za-z0-9_./$-]+$"#, options: .regularExpression) != nil,
              !directory.contains(".."), directory.count < 200 else { throw AgentError.invalidDirectory(directory) }
        return directory
    }

    private func script(_ body: String) throws -> String {
        let d = try validatedDirectory()
        return MetricsScript.remoteCommand(for: "D=\(d); export NEXUS_AGENT_HOME=\"$D\"\n" + body + "\n")
    }

    /// Команда запуска диалога с агентом (stdin/stdout остаются за агентом).
    public func serveCommand() throws -> String {
        let d = try validatedDirectory()
        return "sh -c 'D=\(d); NEXUS_AGENT_HOME=\"$D\" exec \"$D/nexus-agent\" serve'"
    }

    public func platformKey(os: String, arch: String) throws -> String {
        guard supportedOS.contains(os) else { throw AgentError.unsupportedPlatform(os) }
        let a: String
        switch arch {
        case "x86_64", "amd64": a = "amd64"
        case "aarch64", "arm64": a = "arm64"
        default: throw AgentError.unsupportedPlatform("\(os) \(arch)")
        }
        return "\(os.lowercased())-\(a)"
    }

    // MARK: Операции

    @MainActor
    public func detectPlatform(_ ex: RemoteExecutor) async throws -> String {
        let r = try await ex.exec(script("echo \"@@os\"; uname -s; echo \"@@arch\"; uname -m"), input: nil, timeout: 30)
        let s = MetricsParser.sections(r.stdoutString)
        let os = s["os"]?.first?.trimmingCharacters(in: .whitespaces) ?? ""
        let arch = s["arch"]?.first?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !os.isEmpty else { throw AgentError.badResponse("uname") }
        return try platformKey(os: Sanitize.text(os, maxLength: 32), arch: Sanitize.text(arch, maxLength: 32))
    }

    @MainActor
    public func inspect(_ ex: RemoteExecutor) async throws -> AgentInstallation {
        let r = try await ex.exec(script("""
            if [ -x "$D/nexus-agent" ]; then
              echo "@@present"; "$D/nexus-agent" version 2>&1; echo "@@rc $?"
            else
              echo "@@missing"
            fi
            """), input: nil, timeout: 30)
        let s = MetricsParser.sections(r.stdoutString)
        if s["missing"] != nil { return .notInstalled }
        guard let present = s["present"] else { return .broken(Sanitize.text(r.stderr, maxLength: 200)) }
        let rc = s.keys.first { $0.hasPrefix("rc ") }.flatMap { Int($0.dropFirst(3)) } ?? -1
        let text = present.joined(separator: "\n")
        guard rc == 0, let info = try? JSONDecoder().decode(AgentVersionInfo.self, from: Data(text.utf8)) else {
            return .broken(Sanitize.text(text, maxLength: 200))
        }
        return .installed(info)
    }

    /// Установка или обновление. Порядок: определить платформу → загрузить → проверить SHA-256 на сервере →
    /// запустить новую версию (до подмены) → заменить → запустить службу.
    @MainActor
    public func install(_ ex: RemoteExecutor, progress: (AgentInstallStep) -> Void = { _ in }) async throws -> ServiceResult {
        guard let provider else { throw AgentError.notInstalled }
        let d = try validatedDirectory()

        progress(.detect)
        let platform = try await detectPlatform(ex)
        let binary = try provider.binary(for: platform)
        guard let expected = provider.release.binaries[platform] else { throw AgentError.unsupportedPlatform(platform) }

        progress(.upload)
        let up = try await ex.exec("sh -c 'umask 077; D=\(d); mkdir -p \"$D\" && cat > \"$D/nexus-agent.new\"'",
                                   input: binary, timeout: 300)
        guard up.succeeded else {
            throw AgentError.uploadFailed(Sanitize.text(up.stderr.isEmpty ? "код \(up.exitCode)" : up.stderr, maxLength: 200))
        }

        progress(.verify)
        let sum = try await ex.exec(script("""
            f="$D/nexus-agent.new"
            if command -v sha256sum >/dev/null 2>&1; then sha256sum "$f" | cut -d" " -f1
            elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$f" | cut -d" " -f1
            elif command -v openssl >/dev/null 2>&1; then openssl dgst -sha256 "$f" | sed "s/.*= //"
            else echo NOHASH; fi
            """), input: nil, timeout: 60)
        let remote = sum.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if remote == "nohash" {
            _ = try? await ex.exec(script("rm -f \"$D/nexus-agent.new\""), input: nil, timeout: 20)
            throw AgentError.noHashTool
        }
        guard remote == expected else {
            _ = try? await ex.exec(script("rm -f \"$D/nexus-agent.new\""), input: nil, timeout: 20)
            throw AgentError.checksumMismatch
        }

        progress(.activate)
        let act = try await ex.exec(script("""
            chmod 700 "$D/nexus-agent.new" || exit 11
            "$D/nexus-agent.new" version >/dev/null 2>&1 || { rm -f "$D/nexus-agent.new"; exit 12; }
            if [ -x "$D/nexus-agent" ]; then "$D/nexus-agent" service stop >/dev/null 2>&1; fi
            mv -f "$D/nexus-agent.new" "$D/nexus-agent" || exit 13
            echo ok
            """), input: nil, timeout: 60)
        guard act.succeeded else {
            let why: String
            switch act.exitCode {
            case 12: why = L10n.t("agent.error.cannotRun")
            default: why = Sanitize.text(act.stderr, maxLength: 200)
            }
            throw AgentError.activationFailed(why)
        }

        progress(.start)
        return try await serviceCommand(ex, "install")
    }

    @MainActor
    func serviceCommand(_ ex: RemoteExecutor, _ verb: String) async throws -> ServiceResult {
        let r = try await ex.exec(script("\"$D/nexus-agent\" service \(verb) 2>&1"), input: nil, timeout: 60)
        let text = r.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        // Последняя строка вывода — JSON результата.
        let last = text.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        guard let res = try? JSONDecoder().decode(ServiceResult.self, from: Data(last.utf8)), r.succeeded else {
            throw AgentError.serviceFailed(Sanitize.text(text.isEmpty ? r.stderr : text, maxLength: 300))
        }
        return res
    }

    @MainActor public func startService(_ ex: RemoteExecutor) async throws -> ServiceResult {
        try await serviceCommand(ex, "start")
    }

    @MainActor public func stopService(_ ex: RemoteExecutor) async throws {
        let r = try await ex.exec(script("\"$D/nexus-agent\" service stop 2>&1"), input: nil, timeout: 30)
        guard r.succeeded else { throw AgentError.serviceFailed(Sanitize.text(r.stdoutString, maxLength: 300)) }
    }

    /// Удаление. purge=true удаляет и накопленную историю; иначе база остаётся на сервере.
    @MainActor
    public func uninstall(_ ex: RemoteExecutor, purge: Bool) async throws {
        let r = try await ex.exec(script("""
            if [ -x "$D/nexus-agent" ]; then "$D/nexus-agent" service uninstall\(purge ? " --purge" : "") 2>&1; fi
            rm -f "$D/nexus-agent" "$D/nexus-agent.new"
            \(purge ? "sleep 1; rm -rf \"$D\"" : "rmdir \"$D\" 2>/dev/null")
            exit 0
            """), input: nil, timeout: 60)
        guard r.succeeded else { throw AgentError.serviceFailed(Sanitize.text(r.stdoutString + r.stderr, maxLength: 300)) }
    }
}
