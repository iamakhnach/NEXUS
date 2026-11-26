import SwiftUI
import Charts

// MARK: - Техническая информация о запросе

/// Технические показатели одного запроса. Что прислал сервер — помечено как подтверждённое; то, что измерило приложение
/// (время до первого токена, шкала прихода фрагментов, времена), — как приблизительное, потому что включает сеть и SSH.
/// Нет данных — «Н/Д». Набор показателей задаёт режим диагностики (компактный / расширенный / подробный) и ручной выбор в настройках чата.
struct ChatTechnicalPanel: View {
    let message: AIChatMessage
    var g = AIChatGlobalSettings()
    @EnvironmentObject private var themes: ThemeStore
    @State private var open = false

    private var p: Palette { themes.palette }

    var body: some View {
        let visible = AIDiagMetric.visible(mode: g.diagnosticsMode, selected: g.diagnosticsMetrics)
        let st = message.stats
        DisclosureGroup(isExpanded: $open) {
            VStack(alignment: .leading, spacing: 10) {
                let cells = AIDiagMetric.allCases.filter { visible.contains($0) && $0 != .requestInfo && $0 != .timeline }
                let columns = [GridItem(.adaptive(minimum: 170), alignment: .topLeading)]
                LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                    ForEach(cells) { m in cell(m) }
                }
                if visible.contains(.timeline) { timeline(st) }
                if visible.contains(.requestInfo) { RequestInfoView(message: message) }
                if st == nil || (st?.promptPerSecond == nil && st?.generationPerSecond == nil) {
                    Text(L10n.t("ai.chat.tech.noTimings")).font(.caption).foregroundColor(p.textSecondary)
                }
                if let e = message.error { Label(e, systemImage: "exclamationmark.triangle").font(.caption).foregroundColor(p.warning).textSelection(.enabled) }
            }.padding(.top, 6)
        } label: {
            HStack(spacing: 6) {
                Text(L10n.t("ai.chat.tech.title")).font(.caption).foregroundColor(p.textSecondary)
                Text(g.diagnosticsMode.title).font(.system(size: 10)).padding(.horizontal, 5).padding(.vertical, 1).background(p.border.opacity(0.4)).clipShape(Capsule()).foregroundColor(p.textSecondary)
            }
        }
    }

    // MARK: Значения

    struct Value { var text: String?; var confidence: AIMetricConfidence; var source: AIMetricSource; var note: String? = nil }

    private func sec(_ v: Double?) -> String? { v.map { Fmt.decimal($0, decimals: 2) + " " + L10n.t("unit.sec") } }
    private func tps(_ v: Double?) -> String? { v.map { Fmt.decimal($0, decimals: 1) + " " + L10n.t("ai.chat.tps") } }

    func value(_ m: AIDiagMetric) -> Value {
        let st = message.stats
        let df = g.dateFormat
        func time(_ d: Date?) -> Value { Value(text: d.map { df.format($0) }, confidence: .approximate, source: .app, note: L10n.t("ai.chat.tech.time.note")) }
        switch m {
        case .status: return Value(text: message.status.title, confidence: .confirmed, source: .app)
        case .finishReason:
            let f = st?.finishReason ?? (message.error != nil ? L10n.t("ai.chat.tech.byError") : nil)
            return Value(text: f, confidence: st?.finishReason == nil && message.error == nil ? .unavailable : .confirmed, source: .runtimeAPI)
        case .totalTime: return Value(text: sec(st?.seconds), confidence: .confirmed, source: .app)
        case .ttft: return Value(text: sec(st?.firstTokenSeconds), confidence: .approximate, source: .app, note: L10n.t("ai.chat.tech.ttft.note"))
        case .ttfc: return Value(text: sec(st?.firstContentSeconds), confidence: .approximate, source: .app, note: L10n.t("ai.chat.tech.ttft.note"))
        case .serverPrompt: return Value(text: sec(st?.serverPromptSeconds), confidence: .confirmed, source: .runtimeAPI)
        case .promptTokens: return Value(text: st?.promptTokens.map(String.init), confidence: .confirmed, source: .runtimeAPI)
        case .completionTokens: return Value(text: st?.completionTokens.map(String.init), confidence: .confirmed, source: .runtimeAPI)
        case .totalTokens: return Value(text: (st?.promptTokens).flatMap { a in st?.completionTokens.map { String(a + $0) } }, confidence: .confirmed, source: .runtimeAPI)
        case .promptSpeed: return Value(text: tps(st?.promptPerSecond), confidence: .confirmed, source: .runtimeAPI)
        case .genSpeed: return Value(text: tps(st?.generationPerSecond), confidence: .confirmed, source: .runtimeAPI)
        case .cachedTokens: return Value(text: st?.cachedTokens.map(String.init), confidence: .confirmed, source: .runtimeAPI)
        case .timeSent: return time(message.sentAt)
        case .timeStarted: return time(message.genStartedAt)
        case .timeFinished: return time(message.genFinishedAt)
        case .timeLastToken: return time(message.lastTokenAt)
        case .requestInfo, .timeline: return Value(text: nil, confidence: .unavailable, source: .app)
        }
    }

    private func cell(_ m: AIDiagMetric) -> some View {
        let v = value(m)
        return VStack(alignment: .leading, spacing: 2) {
            Text(m.title).font(.caption2).foregroundColor(p.textSecondary)
            Text(verbatim: v.text ?? L10n.t("ai.metric.na")).font(.callout.monospacedDigit()).foregroundColor(v.text == nil ? p.textSecondary : p.text)
            MetricBadge(confidence: v.text == nil ? .unavailable : v.confidence, source: v.text == nil ? nil : v.source, updatedAt: message.createdAt, note: v.note)
        }
    }

    @ViewBuilder private func timeline(_ st: AIChatStats?) -> some View {
        if let tl = st?.timeline, tl.count >= 2 {
            HStack(spacing: 6) {
                Text(L10n.t("ai.chat.tech.timeline")).font(.caption.weight(.semibold)).foregroundColor(p.textSecondary)
                MetricBadge(confidence: .approximate, source: .app, updatedAt: message.createdAt, note: L10n.t("ai.chat.tech.timeline.note"))
            }
            Chart(Array(tl.enumerated()), id: \.offset) { i, n in
                BarMark(x: .value("t", Double(i) * AIChatStats.timelineStep), y: .value("фрагм./с", Double(n) / AIChatStats.timelineStep), width: .fixed(max(2, 300 / CGFloat(tl.count))))
                    .foregroundStyle(p.chart[1])
            }
            .chartXAxisLabel(L10n.t("ai.chat.tech.timeline.x")).chartYAxisLabel(L10n.t("ai.chat.tech.timeline.y")).frame(height: 90)
        } else if st != nil {
            Text(L10n.t("ai.chat.tech.noTimeline")).font(.caption).foregroundColor(p.textSecondary)
        }
    }
}

/// Из чего состоял запрос, на который получен ответ.
struct RequestInfoView: View {
    let message: AIChatMessage
    @EnvironmentObject private var themes: ThemeStore
    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.t("ai.chat.diag.metric.requestInfo")).font(.caption.weight(.semibold)).foregroundColor(p.textSecondary)
            if let m = message.meta {
                row(L10n.t("ai.chat.confirm.model"), m.model ?? message.model ?? L10n.t("ai.metric.na"))
                row(L10n.t("ai.chat.confirm.endpoint"), [m.endpointName, m.endpointKind].compactMap { $0 }.joined(separator: " · ").nilIfEmpty ?? L10n.t("ai.metric.na"))
                row(L10n.t("ai.chat.preview.profile"), m.profileName ?? L10n.t("ai.chat.profile.none"))
                row(L10n.t("ai.chat.tech.docs"), m.documents.isEmpty ? L10n.t("ai.chat.tech.none") : m.documents.joined(separator: ", "))
                row(L10n.t("ai.chat.preview.reasoning"), m.reasoning ?? L10n.t("ai.chat.reasoning.notSent"))
                row(L10n.t("ai.chat.preview.params"), m.params.isEmpty ? L10n.t("ai.chat.preview.serverDefaults") : m.params.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
                if !m.skipped.isEmpty { row(L10n.t("ai.chat.tech.skipped"), m.skipped.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "; ")) }
                row(L10n.t("ai.chat.confirm.history"), L10n.t("ai.chat.confirm.historyValue", m.historyMessages ?? 0, m.quotes ?? 0))
                if !m.attachments.isEmpty { row(L10n.t("ai.chat.preview.attachments"), m.attachments.joined(separator: ", ")) }
                row(L10n.t("ai.chat.preview.summaryUsed"), m.summaryUsed == true ? L10n.t("common.yes") : L10n.t("common.no"))
                if let t = m.estimatedPromptTokens { row(L10n.t("ai.chat.tech.estimated"), "≈\(t) (\(L10n.t("ai.chat.context.approx")))") }
                if !m.searchQueries.isEmpty { row(L10n.t("ai.chat.tech.searchQueries"), m.searchQueries.joined(separator: "; ")) }
                if !m.sources.isEmpty { row(L10n.t("ai.chat.tech.sources"), m.sources.map { "[\($0.index)] \($0.title)" }.joined(separator: "; ")) }
                if let n = m.searchNote { row(L10n.t("ai.chat.tech.searchNote"), n) }
                if !m.continuationOffsets.isEmpty { row(L10n.t("ai.chat.tech.continued"), L10n.t("ai.chat.tech.continuedValue", m.continuationOffsets.count)) }
            } else {
                Text(L10n.t("ai.chat.tech.noMeta")).font(.caption).foregroundColor(p.textSecondary)
            }
        }
        .padding(8).background(p.card.opacity(0.6)).clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top, spacing: 8) { Text(k).font(.caption).foregroundColor(p.textSecondary).frame(width: 150, alignment: .leading); Text(verbatim: v).font(.caption).textSelection(.enabled); Spacer(minLength: 0) }
    }
}

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }
