import Foundation

/// Когда выполнять шаг (проверяется по результату предыдущего выполненного шага).
public enum StepCondition: Codable, Equatable, Sendable {
    case always
    case previousOK
    case previousFailed
    case outputContains(String)
    case outputNotContains(String)

    public var title: String {
        switch self {
        case .always: return L10n.t("auto.cond.always")
        case .previousOK: return L10n.t("auto.cond.previousOK")
        case .previousFailed: return L10n.t("auto.cond.previousFailed")
        case .outputContains(let s): return L10n.t("auto.cond.contains", s)
        case .outputNotContains(let s): return L10n.t("auto.cond.notContains", s)
        }
    }
}

/// Что делать после неудачного шага.
public enum FailureAction: Codable, Equatable, Sendable {
    case stop
    case `continue`
    /// Перейти к шагу с этим идентификатором (ветвление).
    case goTo(UUID)
}

public struct ScenarioStep: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case command, pause }

    public var id: UUID
    public var title: String
    public var kind: Kind
    public var text: String
    public var sudo: Bool
    public var pauseSeconds: Double
    public var timeoutSeconds: Double
    public var condition: StepCondition
    /// Коды возврата, считающиеся успехом.
    public var expectedCodes: [Int]
    public var onFailure: FailureAction
    /// После успеха перейти не к следующему шагу, а к этому (ветвление).
    public var onSuccessGoTo: UUID?
    public var retries: Int
    public var retryDelaySeconds: Double

    public init(id: UUID = UUID(), title: String, kind: Kind = .command, text: String = "", sudo: Bool = false, pauseSeconds: Double = 0,
                timeoutSeconds: Double = 120, condition: StepCondition = .always, expectedCodes: [Int] = [0], onFailure: FailureAction = .stop,
                onSuccessGoTo: UUID? = nil, retries: Int = 0, retryDelaySeconds: Double = 5) {
        self.id = id; self.title = title; self.kind = kind; self.text = text; self.sudo = sudo; self.pauseSeconds = pauseSeconds
        self.timeoutSeconds = timeoutSeconds; self.condition = condition; self.expectedCodes = expectedCodes
        self.onFailure = onFailure; self.onSuccessGoTo = onSuccessGoTo; self.retries = retries; self.retryDelaySeconds = retryDelaySeconds
    }

    public var validationError: String? {
        if title.trimmingCharacters(in: .whitespaces).isEmpty { return L10n.t("auto.error.stepTitle") }
        if kind == .command, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return L10n.t("auto.error.stepText") }
        if kind == .pause, !(0...3600).contains(pauseSeconds) { return L10n.t("auto.error.pause") }
        if !(1...3600).contains(timeoutSeconds) { return L10n.t("auto.error.timeout") }
        if !(0...5).contains(retries) { return L10n.t("auto.error.retries") }
        if expectedCodes.isEmpty { return L10n.t("auto.error.codes") }
        return nil
    }
}

public struct Scenario: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var description: String
    public var steps: [ScenarioStep]
    /// Серверы, на которых сценарий разрешено запускать (пусто — выбирается при запуске).
    public var serverIDs: [UUID]
    public var created: Date

    public init(id: UUID = UUID(), name: String, description: String = "", steps: [ScenarioStep] = [], serverIDs: [UUID] = [], created: Date = Date()) {
        self.id = id; self.name = name; self.description = description; self.steps = steps; self.serverIDs = serverIDs; self.created = created
    }

    public var validationError: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return L10n.t("auto.error.name") }
        if steps.isEmpty { return L10n.t("auto.error.noSteps") }
        for (i, s) in steps.enumerated() {
            if let e = s.validationError { return L10n.t("auto.error.step", i + 1, e) }
            var targets: [UUID] = []
            if case .goTo(let t) = s.onFailure { targets.append(t) }
            if let t = s.onSuccessGoTo { targets.append(t) }
            if targets.contains(where: { t in !steps.contains { $0.id == t } }) { return L10n.t("auto.error.badGoto", i + 1) }
        }
        return nil
    }

    public var hasSudo: Bool { steps.contains { $0.kind == .command && $0.sudo } }
}

// MARK: - Выполнение

public struct StepOutput: Sendable, Equatable {
    public var exitCode: Int
    public var output: String
    public init(exitCode: Int, output: String) { self.exitCode = exitCode; self.output = output }
}

/// Как сценарий выполняет шаги. Реализация знает про сервер и повышение прав.
public protocol StepExecutor: Sendable {
    func run(script: String, sudo: Bool, timeout: TimeInterval) async throws -> StepOutput
}

public struct StepLog: Codable, Identifiable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case ok, failed, skipped, cancelled, error }
    public var id = UUID()
    public var stepID: UUID
    public var title: String
    public var status: Status
    public var attempt: Int
    public var exitCode: Int?
    public var output: String
    public var start: Date
    public var end: Date
    /// Причина пропуска или ошибки.
    public var note: String?
}

public struct ScenarioRun: Codable, Identifiable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case running, ok, failed, cancelled }
    public var id: UUID
    public var scenarioID: UUID
    public var scenarioName: String
    public var serverID: UUID
    public var serverName: String
    public var status: Status
    public var logs: [StepLog]
    public var start: Date
    public var end: Date?
    public var failureReason: String?
}

public enum ScenarioEngine {
    public static let maxSteps = 500
    public static let maxVisitsPerStep = 25
    static let outputLimit = 60_000

    /// Выполняет сценарий последовательно с условиями, проверкой кодов возврата, повторами и переходами.
    /// Отмена (`Task.cancel`) прерывает паузы и ожидание; выполняющаяся на сервере команда завершается по своему таймауту.
    public static func run(_ scenario: Scenario, serverID: UUID, serverName: String, executor: StepExecutor,
                           render: @Sendable (ScenarioStep) throws -> String = { $0.text },
                           sleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
                           onUpdate: @Sendable (ScenarioRun) -> Void = { _ in }) async -> ScenarioRun {
        var run = ScenarioRun(id: UUID(), scenarioID: scenario.id, scenarioName: scenario.name, serverID: serverID, serverName: serverName,
                              status: .running, logs: [], start: Date(), end: nil, failureReason: nil)
        onUpdate(run)
        var index = 0
        var executed = 0
        var visits: [UUID: Int] = [:]
        var previous: (ok: Bool, output: String)?

        func finish(_ status: ScenarioRun.Status, _ reason: String? = nil) -> ScenarioRun {
            run.status = status; run.failureReason = reason; run.end = Date()
            onUpdate(run)
            return run
        }
        func log(_ s: ScenarioStep, _ status: StepLog.Status, attempt: Int = 1, code: Int? = nil, out: String = "", start: Date, note: String? = nil) {
            run.logs.append(StepLog(stepID: s.id, title: s.title, status: status, attempt: attempt, exitCode: code,
                                    output: String(out.prefix(outputLimit)), start: start, end: Date(), note: note))
            onUpdate(run)
        }

        while index < scenario.steps.count {
            if Task.isCancelled { return finish(.cancelled) }
            let step = scenario.steps[index]
            executed += 1
            visits[step.id, default: 0] += 1
            if executed > maxSteps || visits[step.id]! > maxVisitsPerStep {
                return finish(.failed, L10n.t("auto.error.loop", step.title))
            }
            let started = Date()

            // Условие выполнения.
            let allowed: Bool = {
                switch step.condition {
                case .always: return true
                case .previousOK: return previous?.ok ?? true
                case .previousFailed: return previous.map { !$0.ok } ?? false
                case .outputContains(let s): return previous?.output.contains(s) ?? false
                case .outputNotContains(let s): return !(previous?.output.contains(s) ?? false)
                }
            }()
            if !allowed {
                log(step, .skipped, start: started, note: step.condition.title)
                index += 1
                continue
            }

            if step.kind == .pause {
                do { try await sleep(step.pauseSeconds) } catch { log(step, .cancelled, start: started); return finish(.cancelled) }
                log(step, .ok, start: started, note: L10n.t("auto.log.paused", Int(step.pauseSeconds)))
                index = next(after: index, step: step, success: true, steps: scenario.steps)
                continue
            }

            let script: String
            do { script = try render(step) } catch {
                log(step, .error, start: started, note: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                return finish(.failed, L10n.t("auto.error.render", step.title))
            }

            // Выполнение с повторами.
            var attempt = 0
            var result: StepOutput?
            var errorNote: String?
            while true {
                attempt += 1
                if Task.isCancelled { log(step, .cancelled, attempt: attempt, start: started); return finish(.cancelled) }
                do {
                    let r = try await executor.run(script: script, sudo: step.sudo, timeout: step.timeoutSeconds)
                    result = r
                    errorNote = nil
                    if step.expectedCodes.contains(r.exitCode) { break }
                } catch is CancellationError {
                    log(step, .cancelled, attempt: attempt, start: started); return finish(.cancelled)
                } catch {
                    result = nil
                    errorNote = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    if case AdminError.needsPassword = error { break }
                    if case AdminError.wrongPassword = error { break }
                    if case AdminError.notAllowed = error { break }
                }
                if attempt > step.retries { break }
                do { try await sleep(step.retryDelaySeconds) } catch { log(step, .cancelled, attempt: attempt, start: started); return finish(.cancelled) }
            }

            let ok = result.map { step.expectedCodes.contains($0.exitCode) } ?? false
            previous = (ok, result?.output ?? "")
            log(step, ok ? .ok : (errorNote != nil ? .error : .failed), attempt: attempt, code: result?.exitCode, out: result?.output ?? "", start: started, note: errorNote)

            if ok {
                index = next(after: index, step: step, success: true, steps: scenario.steps)
            } else {
                switch step.onFailure {
                case .stop:
                    return finish(.failed, errorNote ?? L10n.t("auto.error.stepFailed", step.title, result?.exitCode ?? -1))
                case .continue:
                    index += 1
                case .goTo(let id):
                    index = scenario.steps.firstIndex { $0.id == id } ?? scenario.steps.count
                }
            }
        }
        return finish(.ok)
    }

    static func next(after index: Int, step: ScenarioStep, success: Bool, steps: [ScenarioStep]) -> Int {
        if success, let t = step.onSuccessGoTo { return steps.firstIndex { $0.id == t } ?? steps.count }
        return index + 1
    }
}

public enum DefaultScenarios {
    /// Пример из ТЗ: подготовка сервера к обслуживанию.
    public static func make() -> [Scenario] {
        let steps = [
            ScenarioStep(title: "Состояние CPU и RAM", text: "uptime; echo; free -h", onFailure: .continue),
            ScenarioStep(title: "Свободное место", text: "df -hT -x tmpfs -x devtmpfs", onFailure: .continue),
            ScenarioStep(title: "Состояние Docker", text: "if command -v docker >/dev/null 2>&1; then docker ps --format '{{.Names}}: {{.Status}}'; else echo 'Docker не установлен'; fi", onFailure: .continue),
            ScenarioStep(title: "Ошибочные службы", text: "systemctl --failed --no-pager 2>/dev/null || echo 'systemd недоступен'", onFailure: .continue),
            ScenarioStep(title: "Сохранить диагностический снимок", text: "F=\"$HOME/nexus-diagnostic-$(date +%Y%m%d-%H%M%S).txt\"; { date; uptime; free -h; df -h; } > \"$F\" 2>&1 && echo \"Снимок сохранён: $F\""),
            ScenarioStep(title: "Показать результат", text: "echo 'Диагностика завершена'; ls -1t \"$HOME\"/nexus-diagnostic-*.txt 2>/dev/null | head -3"),
        ]
        return [Scenario(name: "Подготовка сервера к обслуживанию", description: "Собирает состояние CPU и RAM, место на дисках, Docker и ошибочные службы и сохраняет снимок.", steps: steps)]
    }
}
