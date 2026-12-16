import Foundation

/// Раздел «ИИ» на телефоне: тот же реестр моделей и те же скрипты запуска, что в настольном AI Studio.
/// Идентификатор экземпляра = каталог состояния на сервере, поэтому запущенное с Mac видно и останавливается с телефона, и наоборот.
enum AIAPI {
    struct Model: Encodable { var id: String; var name: String; var port: Int; var file: String; var config: String; var problem: String? }

    static func registry(_ text: String) throws -> AIStudioRegistry {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try d.decode(AIStudioRegistry.self, from: Data(text.utf8))
    }

    static func profile(_ r: AIStudioRegistry, instance id: String) throws -> AIModelProfile {
        guard let i = r.instances.first(where: { $0.id == id }),
              let artifact = r.artifacts.first(where: { $0.id == i.artifactID }),
              let config = r.configs.first(where: { $0.id == i.configID }),
              let install = r.runtimes.first(where: { $0.id == i.runtimeID }) else {
            throw AIRuntimeError.invalid("В настройках модели не хватает файла, конфигурации или llama.cpp")
        }
        return try LlamaCppRuntime().launchSpec(instance: i, artifact: artifact, config: config, install: install).process
    }

    static func command(_ script: String) -> [String: Any] { ["command": MetricsScript.remoteCommand(for: script)] }

    static func object(_ o: [String: Any]) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: o)) ?? Data("{}".utf8), as: UTF8.self)
    }

    static func call(_ method: String, _ args: [String: Any]) -> String? {
        func str(_ k: String) -> String { args[k] as? String ?? "" }
        do {
            switch method {
            case "ai.models":
                let r = try registry(str("registry"))
                let list = r.instances.sorted { $0.port < $1.port }.map { i -> Model in
                    var problem: String?
                    do { _ = try profile(r, instance: i.id) } catch { problem = error.localizedDescription }
                    return Model(id: i.id, name: i.name, port: i.port, file: r.artifacts.first { $0.id == i.artifactID }?.fileName ?? "",
                                 config: r.configs.first { $0.id == i.configID }?.name ?? "", problem: problem)
                }
                return String(decoding: try JSONEncoder().encode(list), as: UTF8.self)

            case "ai.registryScript":
                return object(command(AIStudioPublish.readScript()))

            case "ai.script":
                let p = try profile(try registry(str("registry")), instance: str("instance"))
                let script: String
                switch str("action") {
                case "status": script = AIScripts.status(p)
                case "start": script = AIScripts.start(p)
                case "stop": script = AIScripts.stop(p, force: false)
                case "kill": script = AIScripts.stop(p, force: true)
                case "release": script = AIScripts.release(p)
                default: return object(["error": "неизвестное действие"])
                }
                var o = command(script)
                o["startTimeout"] = p.startTimeoutSeconds
                o["stopTimeout"] = p.stopTimeoutSeconds
                return object(o)

            case "ai.parseStatus":
                var section = "", parts: [String: [String]] = [:]
                for line in str("output").split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
                    if line.hasPrefix("@@") { section = String(line.dropFirst(2)) } else { parts[section, default: []].append(line) }
                }
                guard let state = parts["state"]?.first?.split(separator: "|", omittingEmptySubsequences: false).map(String.init), state.count >= 3 else {
                    return object(["error": "Не удалось разобрать состояние модели"])
                }
                let health = Int(parts["health"]?.first ?? "") ?? 0
                return object(["running": state[0] == "running", "external": !state[2].isEmpty, "ready": health == 200, "loading": health == 503,
                               "log": AIRedactor.clean((parts["logtail"] ?? []).suffix(4).joined(separator: "\n"), maxLength: 600)])

            case "ai.parseStart":
                switch AIParser.parseStart(str("output"), exitCode: Int32((args["exitCode"] as? NSNumber)?.intValue ?? 0)) {
                case .started(let pid): return object(["pid": pid])
                case .failed(let code, let detail, let log):
                    return object(["error": AIParser.startErrorMessage(code: code, detail: detail) + (log.isEmpty ? "" : "\n" + log.suffix(4).joined(separator: "\n"))])
                }

            case "ai.parseStop":
                switch AIParser.parseStop(str("output")) {
                case .sent: return object(["result": "sent"])
                case .none, .gone: return object(["result": "stopped"])
                case .foreign: return object(["error": "Процесс запущен не из NEXUS, останавливать его приложение не будет"])
                case .failed: return object(["error": "Не удалось остановить модель"])
                }

            case "ai.chatScript":
                let p = try profile(try registry(str("registry")), instance: str("instance"))
                let messages = (args["messages"] as? [[String: String]]) ?? []
                let body: [String: Any] = ["model": "local", "messages": messages, "stream": false, "max_tokens": 2048]
                return object(command(AIScripts.chat(p, requestBody: try JSONSerialization.data(withJSONObject: body), timeoutSeconds: 600)))

            case "ai.parseChat":
                guard let r = AIParser.parseChat(str("output")) else { return object(["error": "Модель не ответила"]) }
                if let e = r.error { return object(["error": e]) }
                return object(["content": r.content, "reasoning": r.reasoning, "speed": r.generationPerSecond ?? 0, "cut": r.finishReason == "length"])

            default:
                return nil
            }
        } catch {
            return object(["error": error.localizedDescription])
        }
    }
}
