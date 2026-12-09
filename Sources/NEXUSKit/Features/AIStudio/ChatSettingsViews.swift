import SwiftUI

// MARK: - Настройки текущего чата

/// Панель настроек чата: профиль, документы, рассуждение, языки, параметры генерации, закреплённая информация.
/// Рядом с каждым значением показано, что применяется сейчас и из какого слоя оно взято (общие → модель → профиль → чат); любое можно сбросить.
struct ChatSettingsSheet: View {
    @ObservedObject var hub: AIStudioHub
    @ObservedObject var chat: AIChatStore
    @ObservedObject var settings: AIStudioSettingsStore
    var openLibrary: () -> Void
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themes: ThemeStore

    private var p: Palette { themes.palette }
    @State private var unfolded: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text(L10n.t("ai.chat.params")).font(.headline); Spacer(); Button(L10n.t("common.close")) { dismiss() }.keyboardShortcut(.defaultAction) }
            if let c = chat.selected {
                let r = chat.resolvedSettings(for: c)
                let caps = chat.selectedCapabilities
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        profileSection(c)
                        documentsSection(c)
                        reasoningSection(c, r, caps)
                        languageSection(c, r)
                        paramsSection(c, r, caps)
                        searchSection(c, r)
                        infoSection(c)
                        contextSection(c)
                    }.padding(.trailing, 6)
                }
            }
        }
        .padding(18).frame(width: 640, height: 680)
    }

    /// Карточка раздела. Пояснение — в подсказке у значка рядом с названием; редкие разделы свёрнуты.
    private func group<C: View>(_ title: String, hint: String? = nil, folded: Bool = false, reset: (() -> Void)? = nil, @ViewBuilder _ content: () -> C) -> some View {
        let open = !folded || unfolded.contains(title)
        return CardView {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    if folded {
                        Button { if open { unfolded.remove(title) } else { unfolded.insert(title) } } label: {
                            HStack(spacing: 6) {
                                Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption2).foregroundColor(p.textSecondary).frame(width: 10)
                                Text(title).font(.callout.weight(.semibold))
                            }.contentShape(Rectangle())
                        }.buttonStyle(.clickingPlain).textSelection(.disabled)
                    } else { Text(title).font(.callout.weight(.semibold)) }
                    if let hint { Image(systemName: "info.circle").font(.caption).foregroundColor(p.textSecondary).help(hint).accessibilityLabel(hint) }
                    Spacer()
                    if let reset { Button(L10n.t("ai.chat.settings.reset")) { reset() }.buttonStyle(.clickingBorderless).textSelection(.disabled).font(.caption) }
                }
                if open { content() }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Что применяется сейчас; из какого слоя взято значение — в подсказке.
    private func appliedText(_ text: String, _ source: AISettingSource?) -> some View {
        Text(text).font(.caption).foregroundColor(p.textSecondary).help(source?.title ?? "")
    }

    // MARK: Профиль

    private func profileSection(_ c: AIConversation) -> some View {
        group(L10n.t("ai.chat.settings.profile"), hint: L10n.t("ai.chat.settings.profile.hint")) {
            HStack {
                Picker("", selection: Binding(get: { c.profileID }, set: { new in chat.requestProfileSwitch(to: new) })) {
                    Text(L10n.t("ai.chat.profile.none")).tag(String?.none)
                    ForEach(chat.profiles) { Text($0.name).tag(Optional($0.id)) }
                }.labelsHidden().frame(width: 260)
                Button(L10n.t("ai.chat.library.open"), action: openLibrary)
            }
            if let pr = chat.profiles.first(where: { $0.id == c.profileID }), !pr.summary.isEmpty { Text(pr.summary).font(.caption).foregroundColor(p.textSecondary) }
        }
    }

    // MARK: Документы

    private func documentsSection(_ c: AIConversation) -> some View {
        let globalDocs = chat.global.documentIDs.compactMap { id in chat.documents.first { $0.id == id } }
        let profileDocs = (chat.profiles.first { $0.id == c.profileID }?.documentIDs ?? []).compactMap { id in chat.documents.first { $0.id == id } }
        let own = c.overrides.documents
        let available = chat.documents.filter { d in !own.contains { $0.id == d.id } }
        return group(L10n.t("ai.chat.settings.docs"), hint: L10n.t("ai.chat.settings.docs.hint"), reset: own.isEmpty ? nil : { chat.setChatDocuments([]) }) {
            ForEach(globalDocs) { d in docRow(d.title, tag: L10n.t("ai.chat.layer.system"), on: true, fixed: true, up: nil, down: nil, toggle: nil, remove: nil) }
            ForEach(profileDocs) { d in docRow(d.title, tag: L10n.t("ai.chat.layer.profile"), on: true, fixed: true, up: nil, down: nil, toggle: nil, remove: nil) }
            ForEach(Array(own.enumerated()), id: \.element.id) { i, ref in
                let d = chat.documents.first { $0.id == ref.id }
                docRow(d?.title ?? L10n.t("ai.chat.doc.missing"), tag: L10n.t("ai.chat.layer.chat"), on: ref.enabled, fixed: false,
                       up: i > 0 ? { chat.setChatDocuments(AIChatStore.moved(own, from: i, to: i - 1)) } : nil,
                       down: i < own.count - 1 ? { chat.setChatDocuments(AIChatStore.moved(own, from: i, to: i + 1)) } : nil,
                       toggle: { var n = own; n[i].enabled.toggle(); chat.setChatDocuments(n) },
                       remove: { var n = own; n.remove(at: i); chat.setChatDocuments(n) })
            }
            Menu(L10n.t("ai.chat.settings.docs.add")) {
                if available.isEmpty { Text(L10n.t("ai.chat.settings.docs.none")) }
                ForEach(available) { d in Button(d.title) { chat.setChatDocuments(own + [AIDocRef(id: d.id)]) } }
            }.fixedSize()
        }
    }

    private func docRow(_ title: String, tag: String, on: Bool, fixed: Bool, up: (() -> Void)?, down: (() -> Void)?, toggle: (() -> Void)?, remove: (() -> Void)?) -> some View {
        HStack(spacing: 8) {
            if let toggle { Toggle("", isOn: Binding(get: { on }, set: { _ in toggle() })).labelsHidden().toggleStyle(.checkbox) } else { Image(systemName: "checkmark.circle.fill").foregroundColor(p.success) }
            Text(verbatim: title).font(.callout).foregroundColor(on ? p.text : p.textSecondary)
            Text(tag).font(.system(size: 10)).padding(.horizontal, 5).padding(.vertical, 1).background(p.border.opacity(0.4)).clipShape(Capsule()).foregroundColor(p.textSecondary)
            Spacer()
            if let up { Button(action: up) { Image(systemName: "arrow.up") }.buttonStyle(.clickingBorderless).textSelection(.disabled).help(L10n.t("ai.chat.doc.up")) }
            if let down { Button(action: down) { Image(systemName: "arrow.down") }.buttonStyle(.clickingBorderless).textSelection(.disabled).help(L10n.t("ai.chat.doc.down")) }
            if let remove { Button(action: remove) { Image(systemName: "xmark") }.buttonStyle(.clickingBorderless).textSelection(.disabled).help(L10n.t("ai.chat.doc.detach")) }
        }
    }

    // MARK: Рассуждение

    private func reasoningSection(_ c: AIConversation, _ r: AIResolvedChatSettings, _ caps: AIModelCapabilities?) -> some View {
        let cap = caps?.reasoning ?? .unsupported
        return group(L10n.t("ai.chat.settings.reasoning"), hint: cap.note, reset: c.overrides.reasoning == nil && c.overrides.showReasoning == nil ? nil : { var n = c; n.overrides.reasoning = nil; n.overrides.showReasoning = nil; chat.update(n) }) {
            if cap.isSupported {
                HStack {
                    Text(L10n.t("ai.chat.settings.level")).frame(width: 170, alignment: .leading)
                    Picker("", selection: Binding(get: { c.overrides.reasoning }, set: { var n = c; n.overrides.reasoning = $0; chat.update(n) })) {
                        Text(L10n.t("ai.chat.settings.inherit")).tag(AIReasoningLevel?.none)
                        ForEach(cap.levels) { Text(ChatLevel.title($0, cap.style)).tag(Optional($0)) }
                    }.labelsHidden().frame(width: 200)
                    appliedText(appliedReasoning(r.reasoning, cap), r.reasoning.source)
                }
                Text(L10n.t("ai.chat.settings.levelsAvailable", cap.levels.map { ChatLevel.title($0, cap.style) }.joined(separator: ", "), cap.basis.title)).font(.caption).foregroundColor(p.textSecondary)
            } else {
                Label(L10n.t("ai.chat.reasoning.unsupported"), systemImage: "nosign").font(.callout).foregroundColor(p.textSecondary)
                Text(L10n.t("ai.chat.settings.reasoning.declare")).font(.caption).foregroundColor(p.textSecondary)
            }
            Toggle(L10n.t("ai.chat.settings.showReasoning"), isOn: Binding(get: { r.showReasoning.value }, set: { var n = c; n.overrides.showReasoning = $0; chat.update(n) })).toggleStyle(.checkbox).help(r.showReasoning.source.title)
        }
    }

    private func appliedReasoning(_ a: AIApplied<AIReasoningLevel?>, _ cap: AIReasoningCapability) -> String {
        guard let v = a.value else { return L10n.t("ai.chat.settings.notSent") }
        guard cap.levels.contains(v) else { return L10n.t("ai.chat.settings.unavailableLevel", ChatLevel.title(v, cap.style)) }
        return L10n.t("ai.chat.settings.applied", ChatLevel.title(v, cap.style))
    }

    // MARK: Языки

    private func languageSection(_ c: AIConversation, _ r: AIResolvedChatSettings) -> some View {
        let langs = chat.global.languages
        return group(L10n.t("ai.chat.settings.language"), hint: L10n.t("ai.chat.settings.language.hint"),
                     reset: c.overrides.answerLanguage == nil && c.overrides.thinkingLanguage == nil ? nil : { var n = c; n.overrides.answerLanguage = nil; n.overrides.thinkingLanguage = nil; chat.update(n) }) {
            langRow(L10n.t("ai.chat.settings.answerLanguage"), current: c.overrides.answerLanguage, applied: r.answerLanguage, langs: langs) { var n = c; n.overrides.answerLanguage = $0; chat.update(n) }
            langRow(L10n.t("ai.chat.settings.thinkingLanguage"), current: c.overrides.thinkingLanguage, applied: r.thinkingLanguage, langs: langs) { var n = c; n.overrides.thinkingLanguage = $0; chat.update(n) }
            if !chat.global.languageInstructions { Text(L10n.t("ai.chat.settings.language.off")).font(.caption).foregroundColor(p.warning) }
        }
    }

    private func langRow(_ title: String, current: String?, applied: AIApplied<String>, langs: [AILanguage], set: @escaping (String?) -> Void) -> some View {
        HStack {
            Text(title).frame(width: 170, alignment: .leading)
            Picker("", selection: Binding(get: { current ?? "__inherit" }, set: { set($0 == "__inherit" ? nil : $0) })) {
                Text(L10n.t("ai.chat.settings.inherit")).tag("__inherit")
                ForEach(langs) { Text($0.name).tag($0.code) }
                if let cur = current, !langs.contains(where: { $0.code == cur }) { Text(cur).tag(cur) }
            }.labelsHidden().frame(width: 200)
            appliedText(L10n.t("ai.chat.settings.applied", langs.first { $0.code == applied.value }?.name ?? applied.value), applied.source)
        }
    }

    // MARK: Параметры

    private func paramsSection(_ c: AIConversation, _ r: AIResolvedChatSettings, _ caps: AIModelCapabilities?) -> some View {
        let rt = caps?.runtime
        return group(L10n.t("ai.chat.settings.gen"), hint: L10n.t("ai.chat.params.hint"), reset: c.params.isEmpty && c.overrides.paramProfileID == nil ? nil : { var n = c; n.params = AIChatParams(); n.overrides.paramProfileID = nil; chat.update(n) }) {
            HStack {
                Text(L10n.t("ai.chat.settings.paramProfile")).frame(width: 170, alignment: .leading)
                Picker("", selection: Binding(get: { c.overrides.paramProfileID }, set: { var n = c; n.overrides.paramProfileID = $0; chat.update(n) })) {
                    Text(L10n.t("ai.chat.settings.inherit")).tag(String?.none)
                    ForEach(chat.paramProfiles) { Text($0.name).tag(Optional($0.id)) }
                }.labelsHidden().frame(width: 200)
            }
            numRow("temperature", L10n.t("ai.chat.temperature"), supported: rt?.temperature ?? true, value: c.params.temperature, applied: r.params.temperature, source: r.paramSources["temperature"], range: 0...2, step: 0.05, def: 0.7) { var n = c; n.params.temperature = $0; chat.update(n) }
            numRow("top_p", "top_p", supported: rt?.topP ?? true, value: c.params.topP, applied: r.params.topP, source: r.paramSources["top_p"], range: 0...1, step: 0.05, def: 0.95) { var n = c; n.params.topP = $0; chat.update(n) }
            numRow("top_k", "top_k", supported: rt?.topK ?? false, value: c.params.topK.map(Double.init), applied: r.params.topK.map(Double.init), source: r.paramSources["top_k"], range: 1...200, step: 1, def: 40, integer: true) { var n = c; n.params.topK = $0.map { Int($0) }; chat.update(n) }
            numRow("repeat_penalty", L10n.t("ai.chat.repeatPenalty"), supported: rt?.repeatPenalty ?? false, value: c.params.repeatPenalty, applied: r.params.repeatPenalty, source: r.paramSources["repeat_penalty"], range: 0.8...2, step: 0.05, def: 1.1) { var n = c; n.params.repeatPenalty = $0; chat.update(n) }
            numRow("max_tokens", L10n.t("ai.chat.maxTokens"), supported: rt?.maxTokens ?? true, value: c.params.maxTokens.map(Double.init), applied: r.params.maxTokens.map(Double.init), source: r.paramSources["max_tokens"], range: 16...131072, step: 64, def: 1024, integer: true) { var n = c; n.params.maxTokens = $0.map { Int($0) }; chat.update(n) }
            numRow("seed", "seed", supported: rt?.seed ?? false, value: c.params.seed.map(Double.init), applied: r.params.seed.map(Double.init), source: r.paramSources["seed"], range: 0...2_147_483_647, step: 1, def: 42, integer: true, field: true) { var n = c; n.params.seed = $0.map { Int($0) }; chat.update(n) }
            stopRow(c, supported: rt?.stop ?? false, applied: r.params.stop, source: r.paramSources["stop"])
        }
    }

    private func numRow(_ key: String, _ title: String, supported: Bool, value: Double?, applied: Double?, source: AISettingSource?, range: ClosedRange<Double>, step: Double, def: Double, integer: Bool = false, field: Bool = false, set: @escaping (Double?) -> Void) -> some View {
        HStack(spacing: 8) {
            Toggle(title, isOn: Binding(get: { value != nil }, set: { set($0 ? (applied ?? def) : nil) })).toggleStyle(.checkbox).frame(width: 170, alignment: .leading).disabled(!supported)
            if let v = value, supported {
                if field { TextField("", value: Binding(get: { Int(v) }, set: { set(Double($0)) }), format: .number.grouping(.never)).textFieldStyle(.roundedBorder).frame(width: 130) }
                else {
                    Slider(value: Binding(get: { v }, set: { set(integer ? $0.rounded() : (($0 / step).rounded() * step)) }), in: range).frame(width: 160)
                    Text(verbatim: integer ? String(Int(v)) : String(format: "%.2f", v)).font(.caption.monospacedDigit()).frame(width: 52, alignment: .leading).help(source?.title ?? "")
                }
            } else if supported {
                appliedText(applied.map { L10n.t("ai.chat.settings.applied", integer ? String(Int($0)) : String(format: "%.2f", $0)) } ?? L10n.t("ai.chat.settings.serverDefault"), source)
            }
            if !supported { Label(L10n.t("ai.chat.settings.unsupportedParam"), systemImage: "nosign").font(.caption).foregroundColor(p.textSecondary).help(L10n.t("ai.chat.settings.unsupportedParam.help")) }
            Spacer()
        }
    }

    private func stopRow(_ c: AIConversation, supported: Bool, applied: [String]?, source: AISettingSource?) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(L10n.t("ai.chat.stopSequences")).frame(width: 170, alignment: .leading)
            if supported {
                TextField(L10n.t("ai.chat.stopSequences.hint"), text: Binding(get: { (c.params.stop ?? []).joined(separator: " | ") }, set: { v in
                    var n = c
                    let parts = v.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    n.params.stop = parts.isEmpty ? nil : parts
                    chat.update(n)
                })).textFieldStyle(.roundedBorder).help(source?.title ?? "")
            } else { Label(L10n.t("ai.chat.settings.unsupportedParam"), systemImage: "nosign").font(.caption).foregroundColor(p.textSecondary).help(L10n.t("ai.chat.settings.unsupportedParam.help")) }
        }
    }

    // MARK: Веб-поиск

    private func searchSection(_ c: AIConversation, _ r: AIResolvedChatSettings) -> some View {
        group(L10n.t("ai.search.settings.chat"), hint: L10n.t("ai.search.settings.chat.hint"), folded: true, reset: c.overrides.searchMode == nil ? nil : { var n = c; n.overrides.searchMode = nil; chat.update(n) }) {
            if !chat.global.searchAllowed { Label(L10n.t("ai.search.settings.disabled"), systemImage: "nosign").font(.callout).foregroundColor(p.warning) }
            HStack {
                Text(L10n.t("ai.search.mode")).frame(width: 170, alignment: .leading)
                Picker("", selection: Binding(get: { c.overrides.searchMode }, set: { var n = c; n.overrides.searchMode = $0; chat.update(n) })) {
                    Text(L10n.t("ai.chat.settings.inherit")).tag(AISearchMode?.none)
                    ForEach(AISearchMode.allCases) { Text($0.title).tag(Optional($0)) }
                }.labelsHidden().frame(width: 240)
                appliedText(L10n.t("ai.chat.settings.applied", chat.effectiveSearchMode(for: c).title), r.searchMode.source)
            }
        }
    }

    // MARK: Закреплённая информация

    private func infoSection(_ c: AIConversation) -> some View {
        group(L10n.t("ai.chat.settings.info"), hint: L10n.t("ai.chat.settings.info.hint"), folded: true, reset: c.infoText.isEmpty && !c.infoInContext ? nil : { var n = c; n.infoText = ""; n.infoInContext = false; chat.update(n) }) {
            TextEditor(text: Binding(get: { c.infoText }, set: { var n = c; n.infoText = $0; chat.update(n) })).font(.system(size: 12)).frame(height: 80)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(p.border))
            Toggle(L10n.t("ai.chat.settings.info.include"), isOn: Binding(get: { c.infoInContext }, set: { var n = c; n.infoInContext = $0; chat.update(n) })).toggleStyle(.checkbox)
            Text(L10n.t("ai.chat.settings.systemPrompt")).font(.caption).foregroundColor(p.textSecondary)
            TextEditor(text: Binding(get: { c.systemPrompt }, set: { var n = c; n.systemPrompt = $0; chat.update(n) })).font(.system(size: 12)).frame(height: 80)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(p.border))
        }
    }

    // MARK: Контекст

    private func contextSection(_ c: AIConversation) -> some View {
        let r = chat.resolvedSettings(for: c)
        return group(L10n.t("ai.chat.settings.context"), hint: L10n.t("ai.chat.settings.context.hint"), folded: true) {
            HStack {
                Button(L10n.t("ai.chat.context.new")) { chat.startNewContext() }.help(L10n.t("ai.chat.context.new.help"))
                Button(L10n.t("ai.chat.context.restore")) { chat.restoreContext() }.disabled(c.contextResetAfterID == nil)
            }
            if c.contextResetAfterID != nil { Text(L10n.t("ai.chat.context.resetActive")).font(.caption).foregroundColor(p.warning) }
            Toggle(L10n.t("ai.chat.summary.use"), isOn: Binding(get: { r.useSummary.value }, set: { var n = c; n.overrides.useSummary = $0; chat.update(n) })).toggleStyle(.checkbox)
            Text(L10n.t("ai.chat.summary.title")).font(.callout.weight(.semibold))
            if chat.summaries.isEmpty { Text(L10n.t("ai.chat.summary.none")).font(.caption).foregroundColor(p.textSecondary) }
            ForEach(chat.summaries) { s in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Toggle(L10n.t("ai.chat.summary.enabled"), isOn: Binding(get: { s.enabled }, set: { var n = s; n.enabled = $0; chat.saveSummary(n) })).toggleStyle(.checkbox)
                        Text(L10n.t("ai.chat.summary.covers", coveredCount(s))).font(.caption).foregroundColor(p.textSecondary)
                        Spacer()
                        Button(role: .destructive) { chat.deleteSummary(s.id) } label: { Image(systemName: "trash") }.buttonStyle(.clickingBorderless).textSelection(.disabled)
                    }
                    TextEditor(text: Binding(get: { s.text }, set: { var n = s; n.text = $0; chat.saveSummary(n) })).font(.system(size: 12)).frame(height: 90)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(p.border))
                }
            }
            HStack {
                Button { if let id = chat.defaultSummaryBoundary() { Task { await chat.createSummary(coveringUntil: id) } } } label: { Text(L10n.t("ai.chat.summary.create")) }
                    .disabled(chat.isSummarizing || chat.visible.count < 2)
                if chat.isSummarizing { ProgressView().controlSize(.small) }
            }
            Text(L10n.t("ai.chat.summary.hint")).font(.caption).foregroundColor(p.textSecondary)
        }
    }

    private func coveredCount(_ s: AISummary) -> Int { (chat.visible.firstIndex { $0.id == s.coversUntilMessageID }).map { $0 + 1 } ?? 0 }
}
