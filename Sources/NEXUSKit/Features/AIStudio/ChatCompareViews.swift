import SwiftUI

/// Параллельное отображение ответов нескольких моделей на один запрос и сравнение показателей.
struct ChatCompareView: View {
    let group: [AIChatMessage]
    let activeID: String
    let busy: Bool
    unowned let chat: AIChatStore
    let onChoose: () -> Void
    @EnvironmentObject private var themes: ThemeStore
    @Environment(\.chatStyle) private var style
    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(L10n.t("ai.chat.compare.title", group.count), systemImage: "rectangle.split.3x1").font(.callout.weight(.semibold))
                Spacer()
            }
            statsTable
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 10) { ForEach(group) { m in column(m) } }.padding(.bottom, 4)
            }
        }
        .padding(10).background(p.card.opacity(0.5)).clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func sec(_ v: Double?) -> String { v.map { Fmt.decimal($0, decimals: 2) } ?? L10n.t("ai.metric.na") }

    private var statsTable: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 3) {
            GridRow {
                ForEach([L10n.t("ai.chat.confirm.model"), L10n.t("ai.chat.compare.status"), L10n.t("ai.chat.diag.metric.ttft"), L10n.t("ai.chat.diag.metric.completionTokens"), L10n.t("ai.chat.diag.metric.genSpeed"), L10n.t("ai.chat.diag.metric.totalTime")], id: \.self) {
                    Text($0).font(.caption2).foregroundColor(p.textSecondary)
                }
            }
            ForEach(group) { m in
                GridRow {
                    Text(verbatim: m.model ?? "—").font(.caption.weight(m.id == activeID ? .semibold : .regular))
                    Text(m.status.title).font(.caption)
                    Text(sec(m.stats?.firstTokenSeconds)).font(.caption.monospacedDigit())
                    Text(m.stats?.completionTokens.map(String.init) ?? L10n.t("ai.metric.na")).font(.caption.monospacedDigit())
                    Text(m.stats?.generationPerSecond.map { Fmt.decimal($0, decimals: 1) } ?? L10n.t("ai.metric.na")).font(.caption.monospacedDigit())
                    Text(sec(m.stats?.seconds)).font(.caption.monospacedDigit())
                }
            }
        }
    }

    private func column(_ m: AIChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: m.model ?? "—").font(.system(size: 12, weight: .semibold))
                if m.id == activeID { Text(L10n.t("ai.chat.compare.chosen")).font(.caption2).padding(.horizontal, 5).background(p.success.opacity(0.25)).clipShape(Capsule()) }
                Spacer()
                if chat.isGenerating(message: m.id) { ProgressView().controlSize(.mini) }
            }
            ScrollView {
                if m.content.isEmpty && m.status == .streaming { Text(L10n.t("ai.chat.waiting")).font(.callout).foregroundColor(p.textSecondary) }
                else if m.content.isEmpty, let e = m.error { Label(e, systemImage: "xmark.octagon.fill").font(.caption).foregroundColor(p.error) }
                else { MarkdownView(m.content) }
            }.frame(height: 260)
            if let e = m.error, !m.content.isEmpty { Label(e, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundColor(p.warning) }
            HStack {
                CopyButton(text: m.content)
                Spacer()
                Button(L10n.t("ai.chat.compare.choose")) { chat.chooseCompareAnswer(m.id); onChoose() }.disabled(busy || m.content.isEmpty)
            }
        }
        .padding(8).frame(width: 340).background(p.background.opacity(0.6)).clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(m.id == activeID ? p.accent : p.border.opacity(0.5), lineWidth: m.id == activeID ? 1.5 : 0.5))
    }
}

/// Выбор моделей для сравнения: модели endpoint'ов, известные приложению.
struct CompareSheet: View {
    @ObservedObject var hub: AIStudioHub
    @ObservedObject var chat: AIChatStore
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themes: ThemeStore
    @State private var picked: Set<AIModelRef> = []
    private var p: Palette { themes.palette }

    private var choices: [(endpoint: String, refs: [AIModelRef])] {
        hub.endpoints().map { e in (e.endpoint.name, e.endpoint.cachedModels.map { AIModelRef(serverID: e.server.id, endpointID: e.endpoint.id, model: $0) }) }.filter { !$0.refs.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("ai.chat.compare.sheet.title")).font(.headline)
            Text(L10n.t("ai.chat.compare.sheet.hint")).font(.caption).foregroundColor(p.textSecondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(choices, id: \.endpoint) { grp in
                        Text(grp.endpoint).font(.callout.weight(.semibold))
                        ForEach(grp.refs, id: \.self) { r in
                            Toggle(r.model, isOn: Binding(get: { picked.contains(r) }, set: { if $0 { picked.insert(r) } else { picked.remove(r) } })).toggleStyle(.checkbox)
                        }
                    }
                    if choices.isEmpty { Text(L10n.t("ai.chat.compare.noModels")).font(.caption).foregroundColor(p.textSecondary) }
                }
            }.frame(height: 220)
            HStack {
                Text(L10n.t("ai.chat.compare.picked", picked.count)).font(.caption).foregroundColor(p.textSecondary)
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("ai.chat.compare.send")) { chat.sendCompare(chat.draft.text, models: Array(picked)); dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(.clickingProminent).disabled(picked.count < 2 || (chat.draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && chat.draft.quotes.isEmpty))
            }
        }.padding(18).frame(width: 460)
    }
}

/// Ветки диалога: у каждого конца ветки — последнее сообщение и размер; переключение не удаляет ни одну из веток.
struct BranchesView: View {
    @ObservedObject var chat: AIChatStore
    @EnvironmentObject private var themes: ThemeStore
    private var p: Palette { themes.palette }

    var body: some View {
        let t = chat.tree
        let active = chat.selected?.activeLeafID
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.t("ai.chat.branches.title")).font(.headline)
            Text(L10n.t("ai.chat.branches.hint")).font(.caption).foregroundColor(p.textSecondary)
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(Array(chat.branchLeaves().enumerated()), id: \.element.id) { i, leaf in
                        let path = t.path(to: leaf.id)
                        Button { chat.selectVariant(leaf.id) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack { Text(L10n.t("ai.chat.export.branch", i + 1)).font(.caption.weight(.semibold)); Text(L10n.t("ai.chat.branches.size", path.count)).font(.caption).foregroundColor(p.textSecondary); Spacer(); if leaf.id == active { Image(systemName: "checkmark.circle.fill").foregroundColor(p.success) } }
                                Text(verbatim: String(leaf.content.replacingOccurrences(of: "\n", with: " ").prefix(120))).font(.system(size: 11)).foregroundColor(p.textSecondary).lineLimit(2).multilineTextAlignment(.leading)
                            }.padding(6).frame(maxWidth: .infinity, alignment: .leading).background(p.card.opacity(leaf.id == active ? 1 : 0.6)).clipShape(RoundedRectangle(cornerRadius: 7))
                        }.buttonStyle(.clickingPlain).textSelection(.disabled)
                    }
                }
            }.frame(maxHeight: 280)
        }.padding(12).frame(width: 380)
    }
}
