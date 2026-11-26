import Foundation

extension AIChatStore {
    /// Пробный запрос списка моделей: доступность endpoint, задержка и состояние сервера (например, «модель загружается»).
    /// Ошибки не скрываются: причина недоступности попадает и в состояние, и в журнал ошибок (один раз на смену причины).
    public func probeConnection() async {
        guard let c = selected, let r = ref(of: c), let backend = resolver(r.serverID, r.endpointID) else {
            var s = AIConnectionStatus(); s.checkedAt = Date(); s.state = .unreachable; s.detail = L10n.t("ai.chat.error.noBackend"); connection = s; return
        }
        let started = Date()
        var status = AIConnectionStatus()
        status.endpointID = r.endpointID
        do {
            let models = try await backend.transport.listModels()
            status.state = .ok; status.modelCount = models.count
        } catch let e as AIChatError {
            switch e {
            case .loading: status.state = .loading; status.detail = e.errorDescription
            case .unauthorized: status.state = .unauthorized; status.detail = e.errorDescription
            case .notFound: status.state = .ok; status.detail = L10n.t("ai.chat.connection.noModelsEndpoint")
            default: status.state = .unreachable; status.detail = e.errorDescription
            }
        } catch { status.state = .unreachable; status.detail = AIRedactor.clean(error.localizedDescription, maxLength: 200) }
        status.latencyMs = Int((Date().timeIntervalSince(started) * 1000).rounded())
        status.checkedAt = Date()
        if status.state == .unreachable || status.state == .unauthorized, status.detail != connection.detail || connection.state == .ok || connection.state == .unknown {
            logError(kind: .connection, endpoint: backend.name, model: r.model, message: status.detail ?? "")
        }
        connection = status
    }

    /// Текст для обращения в поддержку: версия, endpoint, состояние, возможности и последние ошибки. Ключей и текста переписки в нём нет.
    public func diagnosticsReport(limit: Int = 30) -> String {
        AIChatDiagnostics.report(entries: Array(errorLog.prefix(limit)), conversation: selected, capabilities: selectedCapabilities, connection: connection, backendName: selected.flatMap { c in ref(of: c).flatMap { resolver($0.serverID, $0.endpointID)?.name } })
    }
}

public enum AIChatDiagnostics {
    public static func report(entries: [AIChatErrorEntry], conversation c: AIConversation?, capabilities: AIModelCapabilities?, connection: AIConnectionStatus, backendName: String?, now: Date = Date()) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "ru_RU"); f.dateFormat = "dd.MM.yyyy HH:mm:ss"
        var out = [L10n.t("ai.chat.diag.report.title"), L10n.t("ai.chat.diag.report.time", f.string(from: now))]
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String { out.append(L10n.t("ai.chat.diag.report.version", v)) }
        if let c { out.append(L10n.t("ai.chat.diag.report.chat", c.model.isEmpty ? "—" : c.model, backendName ?? "—")) }
        out.append(L10n.t("ai.chat.diag.report.connection", connection.state.rawValue, connection.latencyMs.map { "\($0) мс" } ?? "—", connection.checkedAt.map { f.string(from: $0) } ?? "—"))
        if let d = connection.detail { out.append("  " + d) }
        if let cap = capabilities {
            out.append(L10n.t("ai.chat.diag.report.reasoning", cap.reasoning.isSupported ? cap.reasoning.levels.map(\.rawValue).joined(separator: ",") + " (" + cap.reasoning.basis.rawValue + ")" : "—"))
            out.append(L10n.t("ai.chat.diag.report.context", cap.contextLimit.map(String.init) ?? "—"))
        }
        out.append(L10n.t("ai.chat.diag.report.errors", entries.count))
        for e in entries { out.append("  [\(f.string(from: e.at))] \(e.kind.rawValue) · \(e.endpointName ?? "—") · \(e.model ?? "—"): \(e.message)") }
        return AIRedactor.redact(out.joined(separator: "\n"))
    }
}
