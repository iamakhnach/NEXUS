import Foundation

/// Единая точка входа логики для моста: метод + JSON → JSON. Сеть здесь не используется:
/// ядро только готовит команды для сервера и разбирает ответы. Исполняет команды слой SSH.
public enum LogicAPI {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var previousSamples: [String: RawSample] = [:]

    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .millisecondsSince1970
        e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return e
    }

    static func json<T: Encodable>(_ v: T) -> String {
        (try? String(decoding: encoder().encode(v), as: UTF8.self)) ?? "null"
    }

    static func err(_ message: String) -> String { json(["error": message]) }

    public static func call(_ method: String, _ input: String) -> String {
        let args = (try? JSONSerialization.jsonObject(with: Data(input.utf8))) as? [String: Any] ?? [:]
        func str(_ k: String) -> String { args[k] as? String ?? "" }
        func int(_ k: String) -> Int { (args[k] as? NSNumber)?.intValue ?? 0 }
        func bool(_ k: String) -> Bool { (args[k] as? NSNumber)?.boolValue ?? false }

        if method.hasPrefix("ai."), let out = AIAPI.call(method, args) { return out }

        switch method {
        // MARK: Дашборд
        case "metrics.staticScript":
            return json(["command": MetricsScript.remoteCommand(for: MetricsScript.staticScript())])
        case "metrics.parseStatic":
            return json(MetricsParser.parseStatic(str("output")))
        case "metrics.sampleScript":
            let o = MetricsScript.Options(includeProcesses: bool("processes"), includeInterfaces: bool("interfaces"))
            return json(["command": MetricsScript.remoteCommand(for: MetricsScript.sampleScript(o))])
        case "metrics.parseSample":
            let key = str("key")
            let raw = MetricsParser.parseSample(str("output"))
            guard raw.complete else { return err("incomplete") }
            lock.lock()
            let prev = previousSamples[key]
            previousSamples[key] = raw
            lock.unlock()
            return json(MetricsComputer.snapshot(previous: prev, current: raw))
        case "metrics.reset":
            lock.lock(); previousSamples[str("key")] = nil; lock.unlock()
            return "{}"

        // MARK: Процессы
        case "proc.script":
            return json(["command": MetricsScript.remoteCommand(for: ProcessScript.snapshot())])
        case "proc.parse":
            guard let s = ProcessParser.parse(str("output")) else { return err("parse") }
            return json(ProcessListDTO(s))
        case "proc.detailsScript":
            return json(["command": MetricsScript.remoteCommand(for: ProcessScript.details(pid: int("pid")))])
        case "proc.parseDetails":
            guard let d = ProcessParser.parseDetails(str("output"), pid: int("pid")) else { return err("parse") }
            return json(ProcessDetailsDTO(d))
        case "proc.kill":
            return json(["command": ProcessScript.kill(pid: int("pid"), force: bool("force"))])

        // MARK: Службы
        case "svc.listScript":
            return json(["command": MetricsScript.remoteCommand(for: ServicesScript.list())])
        case "svc.parseList":
            guard let l = ServicesParser.parseList(str("output")) else { return err("parse") }
            return json(ServiceListDTO(l))
        case "svc.detailsScript":
            guard ShellQuote.isUnitName(str("unit")) else { return err("unit") }
            return json(["command": MetricsScript.remoteCommand(for: ServicesScript.details(unit: str("unit")))])
        case "svc.parseDetails":
            guard let d = ServicesParser.parseDetails(str("output")) else { return err("parse") }
            return json(ServiceDetailsDTO(properties: d.properties, config: d.config))
        case "svc.journalScript":
            guard ShellQuote.isUnitName(str("unit")) else { return err("unit") }
            return json(["command": MetricsScript.remoteCommand(for: ServicesScript.journal(unit: str("unit"), lines: int("lines")))])
        case "svc.actionScript":
            guard ShellQuote.isUnitName(str("unit")), let a = ServiceAction(rawValue: str("action")) else { return err("unit") }
            return json(ServiceActionDTO(script: ServicesScript.action(a, unit: str("unit")), needsConfirmation: a.needsConfirmation))

        // MARK: Права администратора
        case "admin.plainCommand":
            return json(["command": AdminRunner.plainCommand(str("script"))])
        case "admin.sudoCommand":
            return json(["command": AdminRunner.sudoCommand(str("script"), usePassword: bool("usePassword"))])
        case "admin.classifySudo":
            let e = AdminRunner.classifySudo(stderr: str("stderr"), exitCode: Int32(int("exitCode")))
            return json(["kind": e.map { "\($0)" } ?? ""])

        // MARK: Команды
        case "cmd.defaults":
            return json(DefaultCommands.make())
        case "cmd.render":
            let values = (args["values"] as? [String: String]) ?? [:]
            do { return json(["text": try CommandRender.render(str("text"), values: values)]) }
            catch { return err(error.localizedDescription) }
        case "cmd.safety":
            let t = str("text")
            return json(SafetyDTO(dangerous: CommandSafety.isDangerous(t), sudo: CommandSafety.usesSudo(t)))
        case "shell.quote":
            return json(["text": ShellQuote.quote(str("text"))])

        default:
            return err("unknown method \(method)")
        }
    }
}
