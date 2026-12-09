import SwiftUI

// MARK: - Настройки веб-поиска

struct ChatSearchSettingsView: View {
    @ObservedObject var hub: AIStudioHub
    @ObservedObject var chat: AIChatStore
    @ObservedObject var settings: AIStudioSettingsStore
    @State private var selected: String?
    @EnvironmentObject private var themes: ThemeStore
    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup(title: L10n.t("ai.search.group.general"), hint: L10n.t("ai.search.group.general.hint"), reset: { settings.settings.chat.searchAllowed = false; settings.settings.chat.searchMode = .off; var n = AISearchSettings(); n.providers = settings.settings.chat.search.providers; n.providerID = settings.settings.chat.search.providerID; settings.settings.chat.search = n }) {
                Toggle(L10n.t("ai.search.allowed"), isOn: $settings.settings.chat.searchAllowed).toggleStyle(.checkbox)
                Text(L10n.t("ai.search.allowed.hint")).font(.caption).foregroundColor(p.textSecondary)
                SettingsRow(title: L10n.t("ai.search.mode")) {
                    Picker("", selection: $settings.settings.chat.searchMode) { ForEach(AISearchMode.allCases) { Text($0.title).tag($0) } }.labelsHidden().frame(width: 280)
                }
                Text(L10n.t("ai.search.mode.\(settings.settings.chat.searchMode.rawValue).hint")).font(.caption).foregroundColor(p.textSecondary)
            }
            SettingsGroup(title: L10n.t("ai.search.group.params")) {
                SettingsRow(title: L10n.t("ai.search.queryCount")) { Stepper(value: $settings.settings.chat.search.queryCount, in: 1...3) { Text("\(settings.settings.chat.search.queryCount)").monospacedDigit() } }
                Text(L10n.t("ai.search.queryCount.hint")).font(.caption).foregroundColor(p.textSecondary)
                SettingsRow(title: L10n.t("ai.search.maxSources")) { Stepper(value: $settings.settings.chat.search.maxSources, in: 1...10) { Text("\(settings.settings.chat.search.maxSources)").monospacedDigit() } }
                SettingsRow(title: L10n.t("ai.search.depth")) {
                    Picker("", selection: $settings.settings.chat.search.depth) { Text(L10n.t("ai.search.depth.1")).tag(1); Text(L10n.t("ai.search.depth.2")).tag(2) }.labelsHidden().frame(width: 280)
                }
                SettingsRow(title: L10n.t("ai.search.timeRange")) {
                    Picker("", selection: $settings.settings.chat.search.timeRange) { ForEach(AISearchSettings.TimeRange.allCases) { Text($0.title).tag($0) } }.labelsHidden().frame(width: 200)
                }
                SettingsRow(title: L10n.t("ai.search.language")) { TextField("ru", text: $settings.settings.chat.search.language).textFieldStyle(.roundedBorder).frame(width: 100) }
                SettingsRow(title: L10n.t("ai.search.region")) { TextField("RU", text: $settings.settings.chat.search.region).textFieldStyle(.roundedBorder).frame(width: 100) }
                domains(L10n.t("ai.search.preferred"), Binding(get: { settings.settings.chat.search.preferredDomains.joined(separator: "\n") }, set: { settings.settings.chat.search.preferredDomains = lines($0) }))
                domains(L10n.t("ai.search.excluded"), Binding(get: { settings.settings.chat.search.excludedDomains.joined(separator: "\n") }, set: { settings.settings.chat.search.excludedDomains = lines($0) }))
                Toggle(L10n.t("ai.search.continueOnError"), isOn: $settings.settings.chat.search.continueOnError).toggleStyle(.checkbox)
                Text(L10n.t("ai.search.continueOnError.hint")).font(.caption).foregroundColor(p.textSecondary)
            }
            SettingsGroup(title: L10n.t("ai.search.group.providers"), hint: L10n.t("ai.search.group.providers.hint")) { providers }
        }
    }

    private func lines(_ s: String) -> [String] { s.split(whereSeparator: { $0 == "\n" || $0 == "," }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }

    private func domains(_ title: String, _ b: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.callout)
            TextEditor(text: b).font(.system(size: 12, design: .monospaced)).frame(height: 56).overlay(RoundedRectangle(cornerRadius: 6).stroke(p.border))
        }
    }

    private var providers: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Menu(L10n.t("ai.search.provider.add")) {
                    ForEach(AISearchProviderKind.allCases) { k in Button(k.title) { let n = AISearchProviderConfig(name: k.title, kind: k); chat.saveSearchProvider(n); selected = n.id } }
                }.fixedSize()
                Spacer()
            }
            ForEach(settings.settings.chat.search.providers) { cfg in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Button { selected = selected == cfg.id ? nil : cfg.id } label: { Label(cfg.name, systemImage: selected == cfg.id ? "chevron.down" : "chevron.right") }.buttonStyle(.clickingPlain).textSelection(.disabled)
                        Text(cfg.kind.title).font(.caption).foregroundColor(p.textSecondary)
                        if settings.settings.chat.search.providerID == cfg.id || (settings.settings.chat.search.providerID == nil && cfg.id == settings.settings.chat.search.providers.first?.id) { Text(L10n.t("ai.search.provider.active")).font(.caption).padding(.horizontal, 6).background(p.success.opacity(0.2)).clipShape(Capsule()) }
                        Spacer()
                    }
                    if selected == cfg.id { ProviderEditor(hub: hub, chat: chat, settings: settings, cfg: cfg) }
                }
            }
            if settings.settings.chat.search.providers.isEmpty { Text(L10n.t("ai.search.provider.none")).font(.caption).foregroundColor(p.textSecondary) }
        }
    }
}

private struct ProviderEditor: View {
    @ObservedObject var hub: AIStudioHub
    @ObservedObject var chat: AIChatStore
    @ObservedObject var settings: AIStudioSettingsStore
    let cfg: AISearchProviderConfig
    @State private var key = ""
    @State private var result: String?
    @State private var testing = false
    @State private var keyError: String?
    @EnvironmentObject private var themes: ThemeStore
    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            field(L10n.t("ai.search.provider.name"), Binding(get: { cfg.name }, set: { var n = cfg; n.name = $0; chat.saveSearchProvider(n) }))
            field(L10n.t("ai.search.provider.endpoint"), Binding(get: { cfg.endpoint }, set: { var n = cfg; n.endpoint = $0; chat.saveSearchProvider(n) }))
            if cfg.kind.hasNoKey { Text(L10n.t("ai.search.provider.noKey")).font(.caption).foregroundColor(p.textSecondary).fixedSize(horizontal: false, vertical: true) } else {
            HStack {
                Text(L10n.t("ai.search.provider.key")).frame(width: 170, alignment: .leading)
                SecureField(hub.hasSearchKey(cfg.id) ? L10n.t("ai.search.provider.keySaved") : L10n.t("ai.search.provider.keyEnter"), text: $key).textFieldStyle(.roundedBorder).frame(width: 260)
                Button(L10n.t("common.save")) { do { try hub.setSearchKey(key, providerID: cfg.id); key = ""; keyError = nil; chat.capabilityRevision += 1 } catch { keyError = error.localizedDescription } }.disabled(key.isEmpty)
                if hub.hasSearchKey(cfg.id) { Button(L10n.t("ai.studio.settings.keys.delete"), role: .destructive) { hub.deleteSearchKey(cfg.id); chat.capabilityRevision += 1 } }
            }
            Text(cfg.kind.needsKey ? L10n.t("ai.search.provider.key.hint") : L10n.t("ai.search.provider.key.optional")).font(.caption).foregroundColor(p.textSecondary)
            if let e = keyError { Text(e).font(.caption).foregroundColor(p.error) }
            }
            if cfg.kind == .custom { custom }
            HStack {
                Button { testing = true; result = nil; Task { let r = await chat.testSearchProvider(cfg); testing = false
                    switch r { case .success(let v): result = L10n.t("ai.search.test.ok", v.count, Fmt.decimal(v.seconds, decimals: 2)); case .failure(let e): result = e.errorDescription } } } label: { Text(L10n.t("ai.search.test")) }.disabled(testing)
                if testing { ProgressView().controlSize(.small) }
                Button(L10n.t("ai.search.provider.makeActive")) { settings.settings.chat.search.providerID = cfg.id }
                Spacer()
                Button(L10n.t("ai.chat.delete"), role: .destructive) { hub.deleteSearchKey(cfg.id); chat.deleteSearchProvider(cfg.id) }
            }
            if let r = result { Text(verbatim: r).font(.caption).foregroundColor(r.hasPrefix("Провайдер") || r.hasPrefix("Для") || r.hasPrefix("Адрес") || r.hasPrefix("Ответ") ? p.error : p.success).textSelection(.enabled) }
        }
        .padding(10).background(p.card).clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var custom: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.t("ai.search.custom.hint")).font(.caption).foregroundColor(p.textSecondary)
            field(L10n.t("ai.search.custom.queryParam"), Binding(get: { cfg.queryParam }, set: { var n = cfg; n.queryParam = $0; chat.saveSearchProvider(n) }))
            field(L10n.t("ai.search.custom.extra"), Binding(get: { cfg.extraParams }, set: { var n = cfg; n.extraParams = $0; chat.saveSearchProvider(n) }))
            field(L10n.t("ai.search.custom.keyHeader"), Binding(get: { cfg.keyHeader }, set: { var n = cfg; n.keyHeader = $0; chat.saveSearchProvider(n) }))
            field(L10n.t("ai.search.custom.keyPrefix"), Binding(get: { cfg.keyPrefix }, set: { var n = cfg; n.keyPrefix = $0; chat.saveSearchProvider(n) }))
            field(L10n.t("ai.search.custom.results"), Binding(get: { cfg.resultsKey }, set: { var n = cfg; n.resultsKey = $0; chat.saveSearchProvider(n) }))
            field(L10n.t("ai.search.custom.title"), Binding(get: { cfg.titleKey }, set: { var n = cfg; n.titleKey = $0; chat.saveSearchProvider(n) }))
            field(L10n.t("ai.search.custom.url"), Binding(get: { cfg.urlKey }, set: { var n = cfg; n.urlKey = $0; chat.saveSearchProvider(n) }))
            field(L10n.t("ai.search.custom.snippet"), Binding(get: { cfg.snippetKey }, set: { var n = cfg; n.snippetKey = $0; chat.saveSearchProvider(n) }))
            field(L10n.t("ai.search.custom.date"), Binding(get: { cfg.dateKey }, set: { var n = cfg; n.dateKey = $0; chat.saveSearchProvider(n) }))
        }
    }

    private func field(_ title: String, _ b: Binding<String>) -> some View {
        HStack { Text(title).frame(width: 170, alignment: .leading); TextField("", text: b).textFieldStyle(.roundedBorder) }
    }
}

// MARK: - Подтверждение поиска и источники

struct SearchConfirmationSheet: View {
    @ObservedObject var chat: AIChatStore
    let confirmation: AISearchConfirmation
    @EnvironmentObject private var themes: ThemeStore
    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("ai.search.confirm.title")).font(.headline)
            Text(L10n.t("ai.search.confirm.hint", confirmation.providerName ?? L10n.t("ai.search.confirm.noProvider"), confirmation.maxSources)).font(.callout).foregroundColor(p.textSecondary)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(confirmation.queries.enumerated()), id: \.offset) { _, q in Label(q, systemImage: "magnifyingglass").font(.callout).textSelection(.enabled) }
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading).background(p.card).clipShape(RoundedRectangle(cornerRadius: 8))
            Text(L10n.t("ai.search.confirm.privacy")).font(.caption).foregroundColor(p.textSecondary)
            HStack {
                Button(L10n.t("common.cancel")) { chat.cancelSearchConfirmation() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(L10n.t("ai.search.confirm.without")) { chat.resolveSearchConfirmation(search: false) }
                Button(L10n.t("ai.search.confirm.search")) { chat.resolveSearchConfirmation(search: true) }.keyboardShortcut(.defaultAction).buttonStyle(.clickingProminent)
            }
        }.padding(18).frame(width: 520)
    }
}

/// Источники ответа: нумерация, название, адрес, дата, открытие, связь с фрагментами ответа и список использованных.
/// Ссылки в тексте расставляет модель; приложение не проверяет, что источник содержит именно это утверждение.
struct ChatSourcesView: View {
    let sources: [AISearchSource]
    let answer: String
    @EnvironmentObject private var themes: ThemeStore
    @State private var open = false
    private var p: Palette { themes.palette }

    var body: some View {
        let cited = AISearchCitations.cited(in: answer, sources: sources)
        DisclosureGroup(isExpanded: $open) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("ai.search.sources.disclaimer")).font(.caption).foregroundColor(p.textSecondary)
                ForEach(sources) { s in row(s, cited: cited.contains(s.index)) }
            }.padding(.top, 4)
        } label: {
            Label(L10n.t("ai.search.sources.title", sources.count, cited.count), systemImage: "link").font(.caption).foregroundColor(p.textSecondary)
        }
    }

    private func row(_ s: AISearchSource, cited: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text("[\(s.index)]").font(.caption.monospacedDigit().weight(.semibold)).foregroundColor(cited ? p.accent : p.textSecondary)
                Text(verbatim: s.title).font(.callout.weight(.medium)).lineLimit(2)
                if let d = s.date { Text(verbatim: d).font(.caption).foregroundColor(p.textSecondary) }
                Spacer()
                if let u = URL(string: s.url) { Button(L10n.t("ai.search.sources.open")) { NSWorkspace.shared.open(u) }.buttonStyle(.clickingBorderless).textSelection(.disabled).font(.caption) }
            }
            Text(verbatim: s.url).font(.system(size: 10.5)).foregroundColor(p.textSecondary).lineLimit(1).textSelection(.enabled)
            if cited {
                ForEach(AISearchCitations.fragments(for: s.index, in: answer), id: \.self) { f in
                    Text(verbatim: "↳ " + f).font(.system(size: 11)).foregroundColor(p.text).lineLimit(2).textSelection(.enabled)
                }
            } else {
                Text(L10n.t("ai.search.sources.notCited")).font(.system(size: 10.5)).foregroundColor(p.textSecondary)
            }
        }
        .padding(6).frame(maxWidth: .infinity, alignment: .leading).background(p.card.opacity(0.6)).clipShape(RoundedRectangle(cornerRadius: 7))
    }
}
