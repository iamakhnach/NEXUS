import SwiftUI
import AppKit

// MARK: - Поле ввода с цитатами

struct ChatInputArea: View {
    @ObservedObject var hub: AIStudioHub
    @ObservedObject var chat: AIChatStore
    @ObservedObject var settings: AIStudioSettingsStore
    @Binding var showPreview: Bool
    @Binding var showCompare: Bool
    @EnvironmentObject private var themes: ThemeStore
    @State private var templateToFill: AITemplate?
    @State private var usage: AIContextUsage?

    private var p: Palette { themes.palette }

    var body: some View {
        let conv = chat.selected
        let busy = (conv.map { chat.isGenerating($0.id) } ?? false) || chat.isSearching
        let lines = max(1, min(8, chat.draft.text.split(separator: "\n", omittingEmptySubsequences: false).count))
        let empty = chat.draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && chat.draft.quotes.isEmpty
        return VStack(spacing: 6) {
            if !chat.draft.quotes.isEmpty { quotesList }
            if !chat.draftAttachments.isEmpty { attachmentsRow }
            HStack(alignment: .bottom, spacing: 10) {
                HStack(spacing: 10) {
                    addMenu
                    // Значок поиска появляется, только когда поиск включён.
                    if chat.forceSearch || conv.map({ chat.effectiveSearchMode(for: $0) != .off }) == true { searchMenu }
                }.frame(height: 28).padding(.bottom, 2)
                ChatInputField(text: $chat.draft.text, enterSends: settings.settings.enterSends, sendKey: chat.global.hotkey(.send), newlineKey: chat.global.hotkey(.newline), textColor: NSColor(p.text)) { if !busy && !empty { chat.sendDraft() } }
                    .frame(height: CGFloat(lines) * 19 + 14)
                    .padding(.horizontal, 8).background(p.card).clipShape(RoundedRectangle(cornerRadius: 10)).overlay(RoundedRectangle(cornerRadius: 10).stroke(p.border))
                    .help(settings.settings.enterSends ? L10n.t("ai.chat.enterHint.send") : L10n.t("ai.chat.enterHint.newline"))
                    .overlay(alignment: .topLeading) { if chat.draft.text.isEmpty { Text(L10n.t("ai.chat.placeholder")).font(.system(size: 14)).foregroundColor(p.textSecondary).padding(.leading, 14).padding(.top, 7).allowsHitTesting(false) } }
                if busy {
                    Button { chat.stop() } label: { Image(systemName: "stop.fill").frame(width: 28, height: 28) }.buttonStyle(.clickingProminent).tint(p.error).help(L10n.t("ai.chat.stop"))
                } else {
                    Button { chat.sendDraft() } label: { Image(systemName: "arrow.up").frame(width: 28, height: 28) }.buttonStyle(.clickingProminent).disabled(empty).help(L10n.t("ai.chat.send"))
                }
            }
            if chat.isSearching { HStack(spacing: 6) { ProgressView().controlSize(.small); Text(L10n.t("ai.search.searching")).font(.caption).foregroundColor(p.textSecondary); Spacer() } }
            if chat.shouldSuggestSummary { summaryBanner }
            if showContext || chat.global.confirmSend {
                HStack(spacing: 10) {
                    Spacer()
                    if showContext { contextIndicator }
                    if chat.global.confirmSend { Label(L10n.t("ai.chat.confirm.on"), systemImage: "checkmark.shield").font(.system(size: 10.5)).foregroundColor(p.textSecondary).help(L10n.t("ai.chat.confirm.help")) }
                }
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 10).frame(maxWidth: 900).frame(maxWidth: .infinity)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for pr in providers { _ = pr.loadObject(ofClass: URL.self) { url, _ in if let url { Task { @MainActor in await chat.attachFiles([url]) } } } }
            return true
        }
        .task(id: usageKey) {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if !Task.isCancelled { usage = chat.contextUsage() }
        }
        .sheet(item: $templateToFill) { t in TemplateFillSheet(chat: chat, template: t).environmentObject(themes) }
    }

    /// Расчёт контекста собирает весь запрос, поэтому выполняется с задержкой после последнего изменения, а не на каждое нажатие клавиши.
    private var usageKey: String {
        let last = chat.visible.last
        return "\(chat.selectedID ?? "")|\(last?.id ?? "")|\((last?.content.count ?? 0) / 200)|\(chat.draft.text.count)|\(chat.draft.quotes.count)|\(chat.capabilityRevision)|\(chat.draft.attachmentIDs.count)"
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true; panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { await chat.attachFiles(urls) }
    }

    /// Заполнение контекста показывается, когда пора обращать на него внимание.
    private var showContext: Bool { usage.map { $0.warn || ($0.fraction ?? 0) >= 0.5 } ?? false }

    /// Всё, что добавляется к сообщению, — в одном меню.
    private var addMenu: some View {
        Menu {
            Button { pickFiles() } label: { Label(L10n.t("ai.chat.attach.menu"), systemImage: "paperclip") }
            templatesMenu
            Menu(L10n.t("ai.chat.search.menu")) { searchItems }
            Button { showCompare = true } label: { Label(L10n.t("ai.chat.compare.menu"), systemImage: "rectangle.split.2x1") }
        } label: { Image(systemName: "plus.circle").font(.system(size: 17)) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(L10n.t("ai.chat.add"))
    }

    /// Веб-поиск: разовый запуск для следующего сообщения и режим для этого чата.
    private var searchMenu: some View {
        let mode = conv.map { chat.effectiveSearchMode(for: $0) } ?? .off
        let active = chat.forceSearch || mode != .off
        return Menu {
            searchItems
        } label: { Image(systemName: "globe").foregroundColor(active ? p.accent : p.textSecondary) }
            .menuStyle(.borderlessButton).fixedSize()
            .help(chat.forceSearch ? L10n.t("ai.search.menu.onceOn") : (mode == .off ? L10n.t("ai.search.menu.help.off") : L10n.t("ai.search.menu.help.on", mode.title)))
    }

    @ViewBuilder private var searchItems: some View {
        let mode = conv.map { chat.effectiveSearchMode(for: $0) } ?? .off
        Button((chat.forceSearch ? "✓ " : "") + L10n.t("ai.search.menu.once")) { chat.forceSearch.toggle() }
        Divider()
        Text(L10n.t("ai.search.menu.mode")).font(.caption)
        ForEach(AISearchMode.allCases) { m in
            Button((mode == m ? "✓ " : "") + m.title) { chat.setSearchMode(m) }
        }
        Divider()
        Text(L10n.t("ai.search.menu.hint")).font(.caption)
    }

    private var conv: AIConversation? { chat.selected }

    private var templatesMenu: some View {
        Menu(L10n.t("ai.chat.template.menu")) {
            let cats = Array(Set(chat.templates.map(\.category))).sorted()
            if chat.templates.isEmpty { Text(L10n.t("ai.chat.template.none")) }
            ForEach(cats, id: \.self) { cat in
                Menu(cat) {
                    ForEach(chat.templates.filter { $0.category == cat }) { t in
                        Button(t.title) { if t.variables.isEmpty { chat.insertTemplate(t) } else { templateToFill = t } }
                    }
                }
            }
        }
    }

    private var attachmentsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(chat.draftAttachments) { a in
                    HStack(spacing: 5) {
                        Image(systemName: a.text == nil ? "exclamationmark.triangle.fill" : "paperclip").foregroundColor(a.text == nil ? p.warning : p.textSecondary).font(.caption)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(verbatim: a.name).font(.system(size: 11.5)).lineLimit(1)
                            Text(verbatim: a.unsupportedReason ?? (Fmt.bytes(UInt64(a.sizeBytes)) + (a.truncated ? " · " + L10n.t("ai.chat.attach.truncated") : ""))).font(.system(size: 10)).foregroundColor(a.unsupportedReason != nil ? p.warning : p.textSecondary).lineLimit(1)
                        }
                        if a.text != nil { Toggle("", isOn: Binding(get: { a.included }, set: { chat.setAttachmentIncluded(a.id, $0) })).labelsHidden().toggleStyle(.switch).controlSize(.mini).help(L10n.t("ai.chat.attach.include")) }
                        Button { chat.deleteAttachment(a.id) } label: { Image(systemName: "xmark") }.buttonStyle(.clickingBorderless).textSelection(.disabled).help(L10n.t("ai.chat.attach.remove"))
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4).background(p.card).clipShape(RoundedRectangle(cornerRadius: 8))
                    .help(a.unsupportedReason ?? a.name)
                }
            }
        }
    }

    @ViewBuilder private var contextIndicator: some View {
        if let u = usage {
            HStack(spacing: 5) {
                if let f = u.fraction {
                    ProgressView(value: min(max(f, 0), 1)).tint(u.warn ? p.warning : p.accent).frame(width: 60)
                    Text(verbatim: "\(u.approximate ? "≈" : "")\(u.usedTokens) / \(u.limit ?? 0) · \(Int((f * 100).rounded()))%").font(.system(size: 10.5).monospacedDigit()).foregroundColor(u.warn ? p.warning : p.textSecondary)
                } else {
                    Text(verbatim: "\(u.approximate ? "≈" : "")\(u.usedTokens) " + L10n.t("ai.chat.tokens") + " · " + L10n.t("ai.chat.context.noLimit")).font(.system(size: 10.5).monospacedDigit()).foregroundColor(p.textSecondary)
                }
                if u.warn { Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundColor(p.warning) }
            }
            .help(contextHelp(u))
        }
    }

    private func contextHelp(_ u: AIContextUsage) -> String {
        var s = u.approximate ? L10n.t("ai.chat.context.help.approx") : L10n.t("ai.chat.context.help.server")
        if u.limit != nil { s += "\n" + L10n.t("ai.chat.context.help.limit", u.limitSource?.title ?? "") } else { s += "\n" + L10n.t("ai.chat.context.help.noLimit") }
        if u.warn { s += "\n" + L10n.t("ai.chat.context.help.warn") }
        return s
    }

    private var summaryBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "text.badge.minus").foregroundColor(p.warning)
            Text(L10n.t("ai.chat.summary.suggest")).font(.caption)
            Spacer()
            if chat.isSummarizing { ProgressView().controlSize(.small) }
            Button(L10n.t("ai.chat.summary.create")) { if let id = chat.defaultSummaryBoundary() { Task { await chat.createSummary(coveringUntil: id) } } }.disabled(chat.isSummarizing)
        }
        .padding(8).background(p.warning.opacity(0.12)).clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var quotesList: some View {
        VStack(spacing: 4) {
            ForEach(chat.draft.quotes) { q in
                HStack(alignment: .top, spacing: 8) {
                    Button { chat.reveal(q.messageID) } label: {
                        Text(verbatim: q.text).font(.system(size: 12)).lineLimit(2).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.clickingPlain).textSelection(.disabled).help(L10n.t("ai.chat.quote.jump"))
                    TextField(L10n.t("ai.chat.quote.commentField"), text: Binding(get: { chat.draft.quotes.first { $0.id == q.id }?.comment ?? "" }, set: { chat.setQuoteComment(q.id, $0) }))
                        .textFieldStyle(.roundedBorder).font(.system(size: 12)).frame(width: 220)
                    Button { chat.removeQuote(q.id) } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.clickingBorderless).textSelection(.disabled).foregroundColor(p.textSecondary).help(L10n.t("ai.chat.quote.remove"))
                }
                .padding(6).background(p.card).clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .leading) { Rectangle().fill(p.accent).frame(width: 3).clipShape(RoundedRectangle(cornerRadius: 2)) }
            }
        }
    }
}

// MARK: - Подтверждение отправки

struct SendConfirmationSheet: View {
    @ObservedObject var chat: AIChatStore
    let confirmation: AISendConfirmation
    @EnvironmentObject private var themes: ThemeStore

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("ai.chat.confirm.title.\(confirmation.kind.rawValue)")).font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                row(L10n.t("ai.chat.confirm.model"), confirmation.model)
                row(L10n.t("ai.chat.confirm.endpoint"), confirmation.endpointName ?? L10n.t("ai.metric.na"))
                row(L10n.t("ai.chat.confirm.size"), "\(Fmt.bytes(UInt64(confirmation.requestBytes))) · ≈\(confirmation.estimatedTokens) \(L10n.t("ai.chat.tokens")) (\(L10n.t("ai.chat.context.approx")))")
                row(L10n.t("ai.chat.confirm.history"), L10n.t("ai.chat.confirm.historyValue", confirmation.historyMessages, confirmation.quotes))
                if !confirmation.sections.isEmpty { row(L10n.t("ai.chat.confirm.instructions"), confirmation.sections.joined(separator: ", ")) }
            }
            if !confirmation.conflicts.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(confirmation.conflicts, id: \.self) { Label($0, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundColor(p.warning) }
                }
            }
            if !confirmation.text.isEmpty {
                ScrollView { Text(verbatim: String(confirmation.text.prefix(1500))).font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                    .frame(maxHeight: 110).padding(8).background(p.card).clipShape(RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                Button(L10n.t("ai.chat.confirm.back")) { chat.cancelPending() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(L10n.t("ai.chat.confirm.send")) { chat.confirmPending() }.keyboardShortcut(.defaultAction).buttonStyle(.clickingProminent)
            }
        }
        .padding(18).frame(width: 520)
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow { Text(k).font(.callout).foregroundColor(p.textSecondary).gridColumnAlignment(.trailing); Text(verbatim: v).font(.callout).textSelection(.enabled) }
    }
}

// MARK: - Предпросмотр запроса

/// Показывает ровно тот запрос, который уйдёт при отправке: тот же планировщик, то же тело.
struct RequestPreviewSheet: View {
    @ObservedObject var chat: AIChatStore
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themes: ThemeStore
    @State private var tab = 0

    private var p: Palette { themes.palette }

    var body: some View {
        let plan = chat.previewPlan()
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("ai.chat.preview.title")).font(.headline)
                Spacer()
                Picker("", selection: $tab) {
                    Text(L10n.t("ai.chat.preview.tab.parts")).tag(0)
                    Text(L10n.t("ai.chat.preview.tab.messages")).tag(1)
                    Text(L10n.t("ai.chat.preview.tab.body")).tag(2)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 330)
            }
            if let plan {
                Group {
                    switch tab {
                    case 0: parts(plan)
                    case 1: messages(plan)
                    default: body(plan)
                    }
                }
            } else {
                Text(L10n.t("ai.chat.preview.none")).foregroundColor(p.textSecondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                if let plan { CopyButton(text: String(decoding: plan.body, as: UTF8.self)); Text(L10n.t("ai.chat.preview.copyBody")).font(.caption).foregroundColor(p.textSecondary) }
                Spacer()
                Button(L10n.t("common.close")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 720, height: 560)
    }

    private func parts(_ plan: AIPlannedRequest) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                card(L10n.t("ai.chat.preview.request")) {
                    kv(L10n.t("ai.chat.confirm.model"), plan.meta.model ?? "—")
                    kv(L10n.t("ai.chat.confirm.endpoint"), plan.meta.endpointName ?? "—")
                    kv(L10n.t("ai.chat.preview.profile"), plan.meta.profileName ?? L10n.t("ai.chat.profile.none"))
                    kv(L10n.t("ai.chat.preview.reasoning"), plan.effectiveReasoning.map { ChatLevel.title($0.level, $0.style) } ?? (plan.reasoningNote ?? L10n.t("ai.chat.reasoning.notSent")))
                    kv(L10n.t("ai.chat.preview.size"), "\(Fmt.bytes(UInt64(plan.body.count))) · ≈\(plan.estimatedPromptTokens) \(L10n.t("ai.chat.tokens")) (\(L10n.t("ai.chat.context.approx")))")
                    kv(L10n.t("ai.chat.preview.summaryUsed"), plan.meta.summaryUsed == true ? L10n.t("common.yes") : L10n.t("common.no"))
                }
                card(L10n.t("ai.chat.preview.instructions")) {
                    if plan.sections.isEmpty { Text(L10n.t("ai.chat.preview.noInstructions")).font(.callout).foregroundColor(p.textSecondary) }
                    ForEach(plan.sections) { s in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(s.title) · \(L10n.t("ai.chat.layer.\(s.layer.rawValue)"))").font(.caption.weight(.semibold))
                            Text(verbatim: s.text).font(.system(size: 12)).foregroundColor(p.textSecondary).textSelection(.enabled)
                        }
                    }
                    ForEach(plan.conflicts) { c in Label(c.note, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundColor(p.warning) }
                }
                card(L10n.t("ai.chat.preview.params")) {
                    if plan.meta.params.isEmpty && plan.meta.skipped.isEmpty { Text(L10n.t("ai.chat.preview.serverDefaults")).font(.callout).foregroundColor(p.textSecondary) }
                    ForEach(plan.meta.params.sorted(by: { $0.key < $1.key }), id: \.key) { k, v in kv(k, v + " · " + (plan.resolved.paramSources[k]?.title ?? "")) }
                    ForEach(plan.meta.skipped.sorted(by: { $0.key < $1.key }), id: \.key) { k, v in kv(k, L10n.t("ai.chat.preview.notSent", v)) }
                }
                card(L10n.t("ai.chat.preview.history")) {
                    kv(L10n.t("ai.chat.preview.included"), "\(plan.includedMessageIDs.count)")
                    kv(L10n.t("ai.chat.preview.skipped"), plan.skippedMessageIDs.isEmpty ? "0" : "\(plan.skippedMessageIDs.count) — " + Set(plan.skippedMessageIDs.values).sorted().joined(separator: ", "))
                    kv(L10n.t("ai.chat.preview.attachments"), plan.meta.attachments.isEmpty ? "—" : plan.meta.attachments.joined(separator: ", "))
                    kv(L10n.t("ai.chat.preview.quotes"), "\(plan.meta.quotes ?? 0)")
                }
            }
        }
    }

    private func messages(_ plan: AIPlannedRequest) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(plan.turns.enumerated()), id: \.offset) { _, t in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(t.role.rawValue).font(.caption.weight(.semibold)).foregroundColor(p.accent)
                        Text(verbatim: t.content).font(.system(size: 12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.padding(8).background(p.card).clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    private func body(_ plan: AIPlannedRequest) -> some View {
        ScrollView { Text(verbatim: pretty(plan.body)).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            .padding(8).background(p.card).clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func pretty(_ d: Data) -> String {
        guard let o = try? JSONSerialization.jsonObject(with: d), let r = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]) else { return String(decoding: d, as: UTF8.self) }
        return String(decoding: r, as: UTF8.self)
    }

    private func card<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) { Text(title).font(.callout.weight(.semibold)); content() }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading).background(p.card).clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func kv(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top) { Text(k).font(.caption).foregroundColor(p.textSecondary).frame(width: 150, alignment: .leading); Text(verbatim: v).font(.caption).textSelection(.enabled); Spacer() }
    }
}

struct TemplateFillSheet: View {
    @ObservedObject var chat: AIChatStore
    let template: AITemplate
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themes: ThemeStore
    @State private var values: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(template.title).font(.headline)
            ForEach(template.variables, id: \.self) { v in
                HStack { Text(verbatim: v).frame(width: 140, alignment: .leading); TextField("", text: Binding(get: { values[v] ?? "" }, set: { values[v] = $0 })).textFieldStyle(.roundedBorder) }
            }
            HStack {
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(L10n.t("ai.chat.template.insert")) { chat.insertTemplate(template, values: values); dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(.clickingProminent)
            }
        }.padding(18).frame(width: 460)
    }
}
