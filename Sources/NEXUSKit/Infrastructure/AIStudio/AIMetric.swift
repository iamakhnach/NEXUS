import Foundation

/// Подтверждено — значение прислал сам источник. Приблизительно — значение получено вычислением или косвенным путём
/// (например, разность счётчиков, измерение со стороны клиента). Недоступно — источника нет.
public enum AIMetricConfidence: String, Codable, Sendable {
    case confirmed, approximate, unavailable
    public var title: String { L10n.t("ai.metric.confidence.\(rawValue)") }
}

public enum AIMetricSource: String, Codable, Sendable {
    case runtimeAPI, runtimeLog, driver, os, app, config, fileMetadata
    public var title: String { L10n.t("ai.metric.source.\(rawValue)") }
}

/// Показатель диагностики вместе с происхождением и достоверностью. Интерфейс не показывает «голое» число:
/// рядом всегда видно, откуда оно взято и когда получено; недоступное так и называется — «Недоступно».
public struct AIMetric<Value: Equatable & Sendable>: Equatable, Sendable {
    public typealias Confidence = AIMetricConfidence
    public typealias Source = AIMetricSource

    public var value: Value?
    public var confidence: Confidence
    public var source: Source?
    public var updatedAt: Date?
    /// Почему показатель недоступен или как он получен.
    public var note: String?

    public init(value: Value?, confidence: Confidence, source: Source?, updatedAt: Date?, note: String? = nil) {
        self.value = value; self.confidence = confidence; self.source = source; self.updatedAt = updatedAt; self.note = note
    }

    public static func confirmed(_ v: Value, _ s: Source, at: Date = Date(), note: String? = nil) -> AIMetric { AIMetric(value: v, confidence: .confirmed, source: s, updatedAt: at, note: note) }
    public static func approximate(_ v: Value, _ s: Source, at: Date = Date(), note: String? = nil) -> AIMetric { AIMetric(value: v, confidence: .approximate, source: s, updatedAt: at, note: note) }
    public static func unavailable(_ reason: String? = nil) -> AIMetric { AIMetric(value: nil, confidence: .unavailable, source: nil, updatedAt: nil, note: reason) }

    public var isAvailable: Bool { value != nil && confidence != .unavailable }

    /// Показатель устарел, если не обновлялся дольше `seconds`.
    public func isStale(after seconds: TimeInterval, now: Date = Date()) -> Bool {
        guard let t = updatedAt else { return false }
        return now.timeIntervalSince(t) > seconds
    }
}

