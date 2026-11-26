import Foundation

/// Обнаружение файлов моделей на сервере и чтение их метаданных. Формат GGUF поддержан полностью;
/// новые форматы добавляются новым разбором, без изменения остальной части каталога.
public enum AIModelCatalog {
    public static let maxFiles = 200
    public static let headerBytes = 262_144

    public struct ScanResult: Equatable, Sendable {
        public var artifacts: [AIModelArtifact]
        public var skipped: Int
        public var truncated: Bool
        public var rootProblems: [String]
    }

    /// Скрипт обхода каталогов. Для каждого файла: размер, время изменения и начало файла (base64).
    /// Каталоги подставляются только после проверки пути и экранируются.
    public static func scanScript(roots: [String], maxFiles: Int = maxFiles, headerBytes: Int = headerBytes) -> String {
        let dirs = roots.filter { RemotePath.isValid($0) }.map { RemotePath.shell($0) }.joined(separator: " ")
        return """
        LC_ALL=C; export LC_ALL
        echo "@@begin"
        _n=0
        for _d in \(dirs) ; do
          if [ ! -d "$_d" ]; then echo "ROOT|missing|$_d"; continue; fi
          [ -r "$_d" ] && [ -x "$_d" ] || { echo "ROOT|denied|$_d"; continue; }
          find "$_d" -maxdepth 8 -type f -iname '*.gguf' 2>/dev/null | sort | while IFS= read -r _f; do
            echo "$_f"
          done
        done | while IFS= read -r _f; do
          case "$_f" in "ROOT|"*) echo "$_f"; continue;; esac
          _n=$((_n+1))
          if [ $_n -gt \(maxFiles) ]; then echo "MORE|1"; break; fi
          case "$_f" in *"|"*) echo "SKIP|$_f"; continue;; esac
          _sz=$(stat -c %s "$_f" 2>/dev/null || stat -f %z "$_f" 2>/dev/null); _mt=$(stat -c %Y "$_f" 2>/dev/null || stat -f %m "$_f" 2>/dev/null)
          echo "FILE|$_f|${_sz:-}|${_mt:-}"
          if [ -r "$_f" ]; then echo "HDR|$(head -c \(headerBytes) "$_f" 2>/dev/null | base64 | tr -d '\\n')"; else echo "HDRERR|denied"; fi
        done
        echo "@@end"

        """
    }

    public static func parseScan(_ output: String, serverID: UUID) -> ScanResult? {
        guard output.contains("@@begin"), output.contains("@@end") else { return nil }
        var result = ScanResult(artifacts: [], skipped: 0, truncated: false, rootProblems: [])
        var current: AIModelArtifact?
        func flush() { if let c = current { result.artifacts.append(c); current = nil } }
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            switch parts.first {
            case "ROOT" where parts.count >= 3:
                result.rootProblems.append(parts[1] == "missing" ? L10n.t("ai.studio.scan.rootMissing", parts[2]) : L10n.t("ai.studio.scan.rootDenied", parts[2]))
            case "MORE": result.truncated = true
            case "SKIP": result.skipped += 1
            case "FILE" where parts.count >= 4:
                flush()
                var a = AIModelArtifact(serverID: serverID, path: parts[1], sizeBytes: UInt64(parts[2]), modifiedAt: TimeInterval(parts[3]).map { Date(timeIntervalSince1970: $0) })
                if !RemotePath.isValid(a.path) { result.skipped += 1; current = nil; continue }
                a.metadataError = L10n.t("ai.studio.gguf.noHeader")
                current = a
            case "HDR" where parts.count >= 2:
                guard var a = current else { continue }
                a = apply(header: parts[1], to: a)
                current = a
            case "HDRERR":
                current?.metadataError = L10n.t("ai.studio.gguf.denied")
            default: break
            }
        }
        flush()
        return result
    }

    static func apply(header b64: String, to artifact: AIModelArtifact) -> AIModelArtifact {
        var a = artifact
        guard let data = Data(base64Encoded: b64) else { a.metadataError = L10n.t("ai.studio.gguf.noHeader"); return a }
        do {
            a.metadata = try GGUFParser.parse(data)
            a.metadataError = nil
        } catch {
            a.metadata = nil
            a.metadataError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        return a
    }

    public static func scan(roots: [String], serverID: UUID, runner: AdminRunner) async throws -> ScanResult {
        let r = try await runner.run(scanScript(roots: roots), timeout: 120)
        guard let res = parseScan(r.stdout, serverID: serverID) else { throw AdminError.failed(r.message) }
        return res
    }

    /// Читает метаданные одного файла (путь добавлен вручную или нужно перечитать).
    public static func inspect(path: String, serverID: UUID, runner: AdminRunner) async throws -> AIModelArtifact {
        guard RemotePath.isValid(path) else { throw AIRuntimeError.invalid(L10n.t("ai.studio.error.manualPath")) }
        let script = """
        LC_ALL=C; export LC_ALL
        F=\(RemotePath.shell(path))
        echo "@@begin"
        if [ ! -f "$F" ]; then echo "NOFILE"; else
          _sz=$(stat -c %s "$F" 2>/dev/null || stat -f %z "$F" 2>/dev/null); _mt=$(stat -c %Y "$F" 2>/dev/null || stat -f %m "$F" 2>/dev/null)
          echo "FILE|$F|${_sz:-}|${_mt:-}"
          if [ -r "$F" ]; then echo "HDR|$(head -c \(headerBytes) "$F" 2>/dev/null | base64 | tr -d '\\n')"; else echo "HDRERR|denied"; fi
        fi
        echo "@@end"

        """
        let r = try await runner.run(script, timeout: 30)
        if r.stdout.contains("NOFILE") { throw AIRuntimeError.invalid(L10n.t("ai.studio.error.noFile", path)) }
        guard let res = parseScan(r.stdout, serverID: serverID), var a = res.artifacts.first else { throw AdminError.failed(r.message) }
        a.source = .manual
        return a
    }
}
