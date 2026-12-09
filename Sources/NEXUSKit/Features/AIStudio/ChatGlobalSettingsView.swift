import SwiftUI
import AppKit

/// Общие настройки чата: поведение, рассуждение и языки, внешний вид, диагностика, поиск, уведомления, модели.
/// Это самый нижний слой иерархии (общие → модель → профиль → чат): всё, что здесь задано, можно переопределить на более специфичном уровне.
struct ChatGlobalSettingsView: View {
    @ObservedObject var hub: AIStudioHub
    @ObservedObject var chat: AIChatStore
    @ObservedObject var settings: AIStudioSettingsStore
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themes: ThemeStore
    @State private var category: Category = .behavior
    @State private var query = ""

    enum Category: String, CaseIterable, Identifiable {
        case behavior, reasoning, appearance, diagnostics, search, notifications, hotkeys, models, connection
        var id: String { rawValue }
        var title: String { L10n.t("ai.chat.global.cat.\(rawValue)") }
        var icon: String {
            switch self {
            case .behavior: return "slider.horizontal.3"; case .reasoning: return "brain"; case .appearance: return "textformat.size"; case .diagnostics: return "waveform.path.ecg"
            case .search: return "magnifyingglass.circle"; case .notifications: return "bell"; case .hotkeys: return "command"; case .models: return "cpu"; case .connection: return "network"
            }
        }
        var keywords: String { L10n.t("ai.chat.global.kw.\(rawValue)") }
    }

    private var p: Palette { themes.palette }
    private var cats: [Category] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? Category.allCases : Category.allCases.filter { ($0.title + " " + $0.keywords).lowercased().contains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L10n.t("ai.chat.global.title")).font(.headline)
                Spacer()
                HStack(spacing: 5) { Image(systemName: "magnifyingglass").foregroundColor(p.textSecondary); TextField(L10n.t("ai.chat.global.search"), text: $query).textFieldStyle(.plain).frame(width: 200) }
                    .padding(.horizontal, 8).padding(.vertical, 4).background(p.card).clipShape(RoundedRectangle(cornerRadius: 7))
                Button(L10n.t("common.close")) { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding(14)
            Divider()
            HStack(spacing: 0) {
                List(selection: Binding(get: { Optional(category) }, set: { if let c = $0 { category = c } })) {
                    ForEach(cats) { c in Label(c.title, systemImage: c.icon).tag(c) }
                }.textSelection(.disabled).listStyle(.sidebar).frame(width: 200)
                Divider()
                ScrollView {
                    content.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(width: 900, height: 640)
        .onChange(of: query) { _ in if !cats.contains(category), let f = cats.first { category = f } }
    }

    @ViewBuilder private var content: some View {
        switch category {
        case .behavior: ChatBehaviorSettings(chat: chat, settings: settings)
        case .reasoning: ChatReasoningSettings(settings: settings)
        case .appearance: ChatAppearanceSettings(settings: settings)
        case .diagnostics: ChatDiagnosticsSettings(settings: settings)
        case .search: ChatSearchSettingsView(hub: hub, chat: chat, settings: settings)
        case .notifications: ChatNotificationSettings(settings: settings)
        case .models: ChatModelSettings(hub: hub, chat: chat, settings: settings)
        case .connection: ChatConnectionSettings(chat: chat)
        case .hotkeys: ChatHotkeySettings(settings: settings)
        }
    }
}

// MARK: - Общие элементы

struct SettingsGroup<C: View>: View {
    let title: String
    var hint: String?
    var reset: (() -> Void)?
    @ViewBuilder var content: () -> C
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                HStack { Text(title).font(.callout.weight(.semibold)); Spacer(); if let reset { Button(L10n.t("ai.chat.global.resetGroup"), action: reset).buttonStyle(.clickingBorderless).textSelection(.disabled).font(.caption) } }
                if let hint { Text(hint).font(.caption).foregroundColor(p.textSecondary).fixedSize(horizontal: false, vertical: true) }
                content()
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct SettingsRow<C: View>: View {
    let title: String
    var help: String?
    @ViewBuilder var content: () -> C
    var body: some View {
        HStack(spacing: 10) { Text(title).frame(width: 230, alignment: .leading); content(); Spacer(minLength: 0) }.help(help ?? "")
    }
}

// MARK: - Поведение

struct ChatBehaviorSettings: View {
    @ObservedObject var chat: AIChatStore
    @ObservedObject var settings: AIStudioSettingsStore
    @EnvironmentObject private var themes: ThemeStore
    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup(title: L10n.t("ai.chat.global.sending"), reset: { var s = settings.settings; s.enterSends = true; s.chat.confirmSend = false; s.chat.confirmRegeneration = false; settings.settings = s }) {
                Picker(L10n.t("ai.studio.settings.enter"), selection: $settings.settings.enterSends) {
                    Text(L10n.t("ai.studio.settings.enterSends")).tag(true); Text(L10n.t("ai.studio.settings.enterNewline")).tag(false)
                }.pickerStyle(.radioGroup)
                Toggle(L10n.t("ai.chat.global.confirmSend"), isOn: $settings.settings.chat.confirmSend).toggleStyle(.checkbox)
                Text(L10n.t("ai.chat.global.confirmSend.hint")).font(.caption).foregroundColor(p.textSecondary)
                Toggle(L10n.t("ai.chat.global.confirmRegen"), isOn: $settings.settings.chat.confirmRegeneration).toggleStyle(.checkbox)
                Text(L10n.t("ai.chat.global.confirmRegen.hint")).font(.caption).foregroundColor(p.textSecondary)
            }
            SettingsGroup(title: L10n.t("ai.chat.global.defaults"), hint: L10n.t("ai.chat.global.defaults.hint"), reset: { settings.settings.chat.defaultProfileID = nil; settings.settings.chat.paramProfileID = nil; settings.settings.chat.params = AIChatParams(); settings.settings.defaultSystemPrompt = "" }) {
                SettingsRow(title: L10n.t("ai.chat.global.defaultProfile")) {
                    Picker("", selection: $settings.settings.chat.defaultProfileID) { Text(L10n.t("ai.chat.profile.none")).tag(String?.none); ForEach(chat.profiles) { Text($0.name).tag(Optional($0.id)) } }.labelsHidden().frame(width: 220)
                }
                SettingsRow(title: L10n.t("ai.chat.global.defaultParams")) {
                    Picker("", selection: $settings.settings.chat.paramProfileID) { Text(L10n.t("ai.chat.global.noParamProfile")).tag(String?.none); ForEach(chat.paramProfiles) { Text($0.name).tag(Optional($0.id)) } }.labelsHidden().frame(width: 220)
                }
                Text(L10n.t("ai.chat.global.baseParams")).font(.callout)
                ParamsEditor(params: $settings.settings.chat.params)
                Text(L10n.t("ai.chat.systemPrompt") + " (" + L10n.t("ai.studio.settings.forNew") + ")").font(.callout)
                TextEditor(text: $settings.settings.defaultSystemPrompt).font(.system(size: 12)).frame(height: 70).overlay(RoundedRectangle(cornerRadius: 6).stroke(p.border))
            }
            SettingsGroup(title: L10n.t("ai.chat.global.context"), reset: { settings.settings.chat.autoSummary = false; settings.settings.chat.summaryThresholdPercent = 85; settings.settings.chat.contextWarnPercent = 85 }) {
                SettingsRow(title: L10n.t("ai.chat.global.warnAt")) {
                    Slider(value: $settings.settings.chat.contextWarnPercent, in: 50...100, step: 5).frame(width: 180)
                    Text(verbatim: "\(Int(settings.settings.chat.contextWarnPercent))%").monospacedDigit()
                }
                Toggle(L10n.t("ai.chat.global.autoSummary"), isOn: $settings.settings.chat.autoSummary).toggleStyle(.checkbox)
                Text(L10n.t("ai.chat.global.autoSummary.hint")).font(.caption).foregroundColor(p.textSecondary)
                if settings.settings.chat.autoSummary {
                    SettingsRow(title: L10n.t("ai.chat.global.autoSummaryAt")) {
                        Slider(value: $settings.settings.chat.summaryThresholdPercent, in: 50...95, step: 5).frame(width: 180)
                        Text(verbatim: "\(Int(settings.settings.chat.summaryThresholdPercent))%").monospacedDigit()
                    }
                }
            }
            SettingsGroup(title: L10n.t("ai.studio.settings.history"), reset: { settings.settings.historyRetentionDays = 0; settings.settings.chat.autoScroll = true }) {
                Picker(L10n.t("ai.studio.settings.retention"), selection: $settings.settings.historyRetentionDays) {
                    Text(L10n.t("ai.studio.settings.forever")).tag(0); Text(L10n.t("ai.studio.settings.days", 30)).tag(30); Text(L10n.t("ai.studio.settings.days", 90)).tag(90); Text(L10n.t("ai.studio.settings.days", 365)).tag(365)
                }.frame(width: 330)
                Toggle(L10n.t("ai.chat.global.autoScroll"), isOn: $settings.settings.chat.autoScroll).toggleStyle(.checkbox)
            }
        }
    }
}

// MARK: - Рассуждение и языки

struct ChatReasoningSettings: View {
    @ObservedObject var settings: AIStudioSettingsStore
    @State private var newLang = ""
    @EnvironmentObject private var themes: ThemeStore
    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup(title: L10n.t("ai.chat.settings.reasoning"), hint: L10n.t("ai.chat.global.reasoning.hint"), reset: { settings.settings.chat.reasoning = nil; settings.settings.chat.showReasoning = true }) {
                SettingsRow(title: L10n.t("ai.chat.global.reasoningDefault")) {
                    Picker("", selection: $settings.settings.chat.reasoning) {
                        Text(L10n.t("ai.chat.global.reasoningNotSet")).tag(AIReasoningLevel?.none)
                        ForEach(AIReasoningLevel.allCases) { Text($0.title).tag(Optional($0)) }
                    }.labelsHidden().frame(width: 220)
                }
                Toggle(L10n.t("ai.chat.settings.showReasoning"), isOn: $settings.settings.chat.showReasoning).toggleStyle(.checkbox)
                Text(L10n.t("ai.chat.global.showReasoning.hint")).font(.caption).foregroundColor(p.textSecondary)
            }
            SettingsGroup(title: L10n.t("ai.chat.settings.language"), hint: L10n.t("ai.chat.settings.language.hint"), reset: { settings.settings.chat.answerLanguage = "auto"; settings.settings.chat.thinkingLanguage = "auto"; settings.settings.chat.languageInstructions = true; settings.settings.chat.languages = AILanguage.defaults }) {
                Toggle(L10n.t("ai.chat.global.langOn"), isOn: $settings.settings.chat.languageInstructions).toggleStyle(.checkbox)
                SettingsRow(title: L10n.t("ai.chat.settings.answerLanguage")) { picker($settings.settings.chat.answerLanguage) }
                SettingsRow(title: L10n.t("ai.chat.settings.thinkingLanguage")) { picker($settings.settings.chat.thinkingLanguage) }
                HStack {
                    TextField(L10n.t("ai.chat.global.customLang"), text: $newLang).textFieldStyle(.roundedBorder).frame(width: 220)
                    Button(L10n.t("ai.chat.global.addLang")) {
                        let n = newLang.trimmingCharacters(in: .whitespaces)
                        if !n.isEmpty, !settings.settings.chat.languages.contains(where: { $0.name.lowercased() == n.lowercased() }) { settings.settings.chat.languages.append(AILanguage(code: n, name: n)) }
                        newLang = ""
                    }.disabled(newLang.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Text(L10n.t("ai.chat.global.langList")).font(.caption).foregroundColor(p.textSecondary)
                ForEach(settings.settings.chat.languages.filter { !AILanguage.defaults.map(\.code).contains($0.code) }) { l in
                    HStack { Text(l.name); Spacer(); Button { settings.settings.chat.languages.removeAll { $0.code == l.code } } label: { Image(systemName: "xmark") }.buttonStyle(.clickingBorderless).textSelection(.disabled) }
                }
            }
        }
    }

    private func picker(_ b: Binding<String>) -> some View {
        Picker("", selection: b) { ForEach(settings.settings.chat.languages) { Text($0.name).tag($0.code) } }.labelsHidden().frame(width: 220)
    }
}

// MARK: - Внешний вид

struct ChatAppearanceSettings: View {
    @ObservedObject var settings: AIStudioSettingsStore
    @EnvironmentObject private var themes: ThemeStore
    private var p: Palette { themes.palette }
    private var fonts: [String] { [""] + NSFontManager.shared.availableFontFamilies.sorted() }
    private var monoFonts: [String] { [""] + NSFontManager.shared.availableFontFamilies.filter { f in NSFont(name: f, size: 12)?.isFixedPitch ?? false }.sorted() }

    var body: some View {
        let a = settings.settings.chat.appearance
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup(title: L10n.t("ai.chat.global.cat.appearance"), reset: { settings.settings.chat.appearance = AIChatAppearance() }) {
                SettingsRow(title: L10n.t("ai.chat.appearance.fontSize")) { Slider(value: $settings.settings.chat.appearance.fontSize, in: 11...22, step: 1).frame(width: 180); Text(verbatim: "\(Int(a.fontSize))").monospacedDigit() }
                SettingsRow(title: L10n.t("ai.chat.appearance.font")) { fontPicker($settings.settings.chat.appearance.fontName, fonts) }
                SettingsRow(title: L10n.t("ai.chat.appearance.codeFont")) { fontPicker($settings.settings.chat.appearance.codeFontName, monoFonts) }
                SettingsRow(title: L10n.t("ai.chat.appearance.lineSpacing")) { Slider(value: $settings.settings.chat.appearance.lineSpacing, in: 0...10, step: 1).frame(width: 180); Text(verbatim: "\(Int(a.lineSpacing))").monospacedDigit() }
                SettingsRow(title: L10n.t("ai.chat.appearance.width")) { Slider(value: $settings.settings.chat.appearance.maxWidth, in: 560...1400, step: 20).frame(width: 180); Text(verbatim: "\(Int(a.maxWidth))").monospacedDigit() }
                Picker(L10n.t("ai.chat.appearance.density"), selection: $settings.settings.chat.appearance.compact) { Text(L10n.t("ai.chat.appearance.normal")).tag(false); Text(L10n.t("ai.chat.appearance.compact")).tag(true) }.pickerStyle(.segmented).frame(width: 400)
                Toggle(L10n.t("ai.chat.appearance.userBubble"), isOn: $settings.settings.chat.appearance.userBubble).toggleStyle(.checkbox)
                SettingsRow(title: L10n.t("ai.chat.appearance.userScale")) { Slider(value: $settings.settings.chat.appearance.userFontScale, in: 0.8...1.4, step: 0.05).frame(width: 180); Text(verbatim: String(format: "%.2f", a.userFontScale)).monospacedDigit() }
                SettingsRow(title: L10n.t("ai.chat.appearance.modelScale")) { Slider(value: $settings.settings.chat.appearance.modelFontScale, in: 0.8...1.4, step: 0.05).frame(width: 180); Text(verbatim: String(format: "%.2f", a.modelFontScale)).monospacedDigit() }
                Toggle(L10n.t("ai.chat.appearance.lineNumbers"), isOn: $settings.settings.chat.appearance.showLineNumbers).toggleStyle(.checkbox)
                SettingsRow(title: L10n.t("ai.chat.appearance.collapse")) {
                    Stepper(value: $settings.settings.chat.appearance.collapseCodeAfterLines, in: 0...500, step: 10) { Text(a.collapseCodeAfterLines == 0 ? L10n.t("ai.chat.appearance.noCollapse") : "\(a.collapseCodeAfterLines)").monospacedDigit() }
                }
            }
            SettingsGroup(title: L10n.t("ai.chat.appearance.preview")) {
                let style = ChatRenderStyle.make(a, palette: p, scale: CGFloat(a.modelFontScale))
                MarkdownView(L10n.t("ai.chat.appearance.sample"), showLineNumbers: a.showLineNumbers, collapseAfter: a.collapseCodeAfterLines)
                    .environment(\.chatStyle, style).frame(maxWidth: CGFloat(a.maxWidth) * 0.6, alignment: .leading)
            }
        }
    }

    private func fontPicker(_ b: Binding<String>, _ list: [String]) -> some View {
        Picker("", selection: b) { Text(L10n.t("ai.chat.appearance.systemFont")).tag(""); ForEach(list.filter { !$0.isEmpty }, id: \.self) { Text($0).tag($0) } }.labelsHidden().frame(width: 220)
    }
}

// MARK: - Диагностика

struct ChatDiagnosticsSettings: View {
    @ObservedObject var settings: AIStudioSettingsStore
    @EnvironmentObject private var themes: ThemeStore
    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup(title: L10n.t("ai.chat.global.cat.diagnostics"), hint: L10n.t("ai.chat.global.diag.hint"), reset: { settings.settings.chat.diagnosticsMode = .compact; settings.settings.chat.diagnosticsMetrics = []; settings.settings.chat.dateFormat = .medium; settings.settings.chat.showMessageTimes = true }) {
                Picker(L10n.t("ai.chat.global.diagMode"), selection: $settings.settings.chat.diagnosticsMode) { ForEach(AIDiagnosticsMode.allCases) { Text($0.title).tag($0) } }.pickerStyle(.segmented).frame(width: 420)
                Text(L10n.t("ai.chat.global.diagMode.\(settings.settings.chat.diagnosticsMode.rawValue)")).font(.caption).foregroundColor(p.textSecondary)
                Text(L10n.t("ai.chat.global.diagMetrics")).font(.callout)
                ForEach(AIDiagMetric.allCases) { m in
                    Toggle(m.title, isOn: Binding(get: { settings.settings.chat.diagnosticsMetrics.contains(m.rawValue) }, set: { on in
                        var l = settings.settings.chat.diagnosticsMetrics.filter { $0 != m.rawValue }; if on { l.append(m.rawValue) }; settings.settings.chat.diagnosticsMetrics = l
                    })).toggleStyle(.checkbox)
                }
                Text(L10n.t("ai.chat.global.diagMetrics.hint")).font(.caption).foregroundColor(p.textSecondary)
            }
            SettingsGroup(title: L10n.t("ai.chat.global.times")) {
                Toggle(L10n.t("ai.chat.global.showTimes"), isOn: $settings.settings.chat.showMessageTimes).toggleStyle(.checkbox)
                SettingsRow(title: L10n.t("ai.chat.global.dateFormat")) {
                    Picker("", selection: $settings.settings.chat.dateFormat) { ForEach(AIDateFormat.allCases) { Text($0.title + " — " + $0.format(Date())).tag($0) } }.labelsHidden().frame(width: 320)
                }
            }
        }
    }
}

// MARK: - Уведомления

struct ChatNotificationSettings: View {
    @ObservedObject var settings: AIStudioSettingsStore
    var body: some View {
        SettingsGroup(title: L10n.t("ai.chat.global.cat.notifications"), hint: L10n.t("ai.chat.global.notif.hint"), reset: { settings.settings.chat.notifications = AINotificationSettings() }) {
            Toggle(L10n.t("ai.chat.global.notif.soundOk"), isOn: $settings.settings.chat.notifications.soundOnFinish).toggleStyle(.checkbox)
            Toggle(L10n.t("ai.chat.global.notif.soundErr"), isOn: $settings.settings.chat.notifications.soundOnError).toggleStyle(.checkbox)
            Toggle(L10n.t("ai.chat.global.notif.sysOk"), isOn: $settings.settings.chat.notifications.systemOnFinish).toggleStyle(.checkbox)
            Toggle(L10n.t("ai.chat.global.notif.sysErr"), isOn: $settings.settings.chat.notifications.systemOnError).toggleStyle(.checkbox)
            Toggle(L10n.t("ai.chat.global.notif.inactive"), isOn: $settings.settings.chat.notifications.onlyWhenInactive).toggleStyle(.checkbox)
        }
    }
}

// MARK: - Модели

/// Значения по умолчанию для конкретной модели (слой «модель») и ручное объявление её возможностей.
/// Автоматически определённое показывается с источником; объявленное вручную главнее и помечается.
struct ChatModelSettings: View {
    @ObservedObject var hub: AIStudioHub
    @ObservedObject var chat: AIChatStore
    @ObservedObject var settings: AIStudioSettingsStore
    @State private var selected: AIModelRef?
    @State private var refreshing = false
    @EnvironmentObject private var themes: ThemeStore
    private var p: Palette { themes.palette }

    private var choices: [AIModelRef] {
        var out: [AIModelRef] = []
        for e in hub.endpoints() { for m in e.endpoint.cachedModels { out.append(AIModelRef(serverID: e.server.id, endpointID: e.endpoint.id, model: m)) } }
        for c in chat.conversations { if let r = chat.ref(of: c), !r.model.isEmpty, !out.contains(r) { out.append(r) } }
        return out
    }

    private func label(_ r: AIModelRef) -> String {
        let ep = hub.endpoints().first { $0.endpoint.id == r.endpointID }?.endpoint.name ?? r.endpointID
        return "\(r.model) — \(ep)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup(title: L10n.t("ai.chat.global.cat.models"), hint: L10n.t("ai.chat.global.models.hint")) {
                Picker("", selection: $selected) {
                    Text(L10n.t("ai.chat.global.models.pick")).tag(AIModelRef?.none)
                    ForEach(choices, id: \.self) { Text(verbatim: label($0)).tag(Optional($0)) }
                }.labelsHidden().frame(width: 420)
            }
            if let r = selected { editor(r) }
        }
    }

    private func editor(_ r: AIModelRef) -> some View {
        let backend = hub.endpoints().first { $0.endpoint.id == r.endpointID }.flatMap { hub.backendFor($0) }
        let d = settings.settings.modelDefaults[chat.modelKey(r)] ?? AIModelDefaults()
        let detected = chat.capabilities(for: r, backend: backend)
        let auto = AIModelCapabilityDetector.detect(kind: backend?.kind ?? .openAICompatible, model: r.model, base: backend?.capabilities ?? AIStudioHub.capabilities(for: .openAICompatible), props: chat.propsCache["\(r.serverID?.uuidString ?? "-")|\(r.endpointID)"]?.1, override: nil)
        func save(_ n: AIModelDefaults) { chat.setModelDefaults(n, for: r) }
        let o = d.capabilities ?? AICapabilityOverride()
        func saveO(_ x: AICapabilityOverride) { var n = d; n.capabilities = x; save(n) }
        return VStack(alignment: .leading, spacing: 14) {
            SettingsGroup(title: L10n.t("ai.chat.global.models.detected"), hint: L10n.t("ai.chat.global.models.detected.hint")) {
                capRow(L10n.t("ai.chat.settings.reasoning"), detected.reasoning.isSupported ? detected.reasoning.levels.map { ChatLevel.title($0, detected.reasoning.style) }.joined(separator: ", ") + " · " + detected.reasoning.basis.title : L10n.t("ai.chat.global.models.none"))
                capRow(L10n.t("ai.chat.global.models.context"), detected.contextLimit.map { "\($0) · " + (detected.contextLimitSource?.title ?? "") } ?? L10n.t("ai.chat.global.models.unknown"))
                capRow(L10n.t("ai.chat.global.models.sampling"), [("temperature", detected.runtime.temperature), ("top_p", detected.runtime.topP), ("top_k", detected.runtime.topK), ("repeat_penalty", detected.runtime.repeatPenalty), ("max_tokens", detected.runtime.maxTokens), ("stop", detected.runtime.stop), ("seed", detected.runtime.seed)].map { ($1 ? "✓ " : "✗ ") + $0 }.joined(separator: "  "))
                capRow(L10n.t("ai.chat.global.models.vision"), detected.vision ? L10n.t("common.yes") : L10n.t("ai.chat.global.models.noVision"))
                HStack {
                    Button { refreshing = true; Task { await chat.refreshCapabilities(force: true); refreshing = false } } label: { Text(L10n.t("ai.chat.global.models.refresh")) }.disabled(refreshing || chat.selected == nil || chat.ref(of: chat.selected!) != r)
                    Text(L10n.t("ai.chat.global.models.refresh.hint")).font(.caption).foregroundColor(p.textSecondary)
                }
            }
            SettingsGroup(title: L10n.t("ai.chat.global.models.defaults"), hint: L10n.t("ai.chat.global.models.defaults.hint"), reset: { chat.setModelDefaults(nil, for: r) }) {
                SettingsRow(title: L10n.t("ai.chat.settings.level")) {
                    Picker("", selection: Binding(get: { d.reasoning }, set: { var n = d; n.reasoning = $0; save(n) })) {
                        Text(L10n.t("ai.chat.settings.inherit")).tag(AIReasoningLevel?.none)
                        ForEach(AIReasoningLevel.allCases) { Text($0.title).tag(Optional($0)) }
                    }.labelsHidden().frame(width: 220)
                }
                Picker(L10n.t("ai.chat.settings.showReasoning"), selection: Binding(get: { d.showReasoning.map { $0 ? 1 : 0 } ?? -1 }, set: { var n = d; n.showReasoning = $0 < 0 ? nil : $0 == 1; save(n) })) {
                    Text(L10n.t("ai.chat.settings.inherit")).tag(-1); Text(L10n.t("common.yes")).tag(1); Text(L10n.t("common.no")).tag(0)
                }.frame(width: 360)
                ParamsEditor(params: Binding(get: { d.params ?? AIChatParams() }, set: { var n = d; n.params = $0.isEmpty ? nil : $0; save(n) }))
            }
            SettingsGroup(title: L10n.t("ai.chat.global.models.declare"), hint: L10n.t("ai.chat.global.models.declare.hint"), reset: { var n = d; n.capabilities = nil; save(n) }) {
                SettingsRow(title: L10n.t("ai.chat.global.models.reasoningStyle")) {
                    Picker("", selection: Binding(get: { o.reasoning?.style.rawValue ?? "auto" }, set: { v in
                        var x = o
                        if v == "auto" { x.reasoning = nil } else {
                            let style = AIReasoningStyle(rawValue: v) ?? .none
                            x.reasoning = AIReasoningCapability(style: style, levels: o.reasoning?.levels ?? (style == .enableThinking ? [.off, .high] : [.low, .medium, .high]), basis: .declaredByUser)
                        }
                        saveO(x)
                    })) {
                        Text(L10n.t("ai.chat.global.models.auto")).tag("auto")
                        Text(L10n.t("ai.chat.global.models.style.none")).tag(AIReasoningStyle.none.rawValue)
                        Text(L10n.t("ai.chat.global.models.style.openAI")).tag(AIReasoningStyle.openAIEffort.rawValue)
                        Text(L10n.t("ai.chat.global.models.style.template")).tag(AIReasoningStyle.templateEffort.rawValue)
                        Text(L10n.t("ai.chat.global.models.style.toggle")).tag(AIReasoningStyle.enableThinking.rawValue)
                    }.labelsHidden().frame(width: 360)
                }
                if let rc = o.reasoning, rc.style != .none, rc.style != .enableThinking {
                    HStack { Text(L10n.t("ai.chat.global.models.levels")).frame(width: 230, alignment: .leading)
                        ForEach(AIReasoningLevel.allCases) { l in
                            Toggle(l.title, isOn: Binding(get: { rc.levels.contains(l) }, set: { on in var x = o; var lv = rc.levels.filter { $0 != l }; if on { lv.append(l) }; x.reasoning?.levels = AIReasoningLevel.allCases.filter { lv.contains($0) }; saveO(x) })).toggleStyle(.checkbox)
                        }
                    }
                }
                SettingsRow(title: L10n.t("ai.chat.global.models.contextLimit")) {
                    TextField(L10n.t("ai.chat.global.models.auto"), text: Binding(get: { o.contextLimit.map(String.init) ?? "" }, set: { var x = o; x.contextLimit = Int($0); saveO(x) })).textFieldStyle(.roundedBorder).frame(width: 130)
                }
                Text(L10n.t("ai.chat.global.models.paramSupport")).font(.callout)
                HStack(spacing: 14) {
                    triState("temperature", o.temperature) { var x = o; x.temperature = $0; saveO(x) }
                    triState("top_p", o.topP) { var x = o; x.topP = $0; saveO(x) }
                    triState("top_k", o.topK) { var x = o; x.topK = $0; saveO(x) }
                    triState("repeat_penalty", o.repeatPenalty) { var x = o; x.repeatPenalty = $0; saveO(x) }
                }
                HStack(spacing: 14) {
                    triState("max_tokens", o.maxTokens) { var x = o; x.maxTokens = $0; saveO(x) }
                    triState("stop", o.stop) { var x = o; x.stop = $0; saveO(x) }
                    triState("seed", o.seed) { var x = o; x.seed = $0; saveO(x) }
                }
                Text(L10n.t("ai.chat.global.models.noVision.hint")).font(.caption).foregroundColor(p.textSecondary)
            }
        }
    }

    private func capRow(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top) { Text(k).font(.callout).foregroundColor(p.textSecondary).frame(width: 200, alignment: .leading); Text(verbatim: v).font(.callout).textSelection(.enabled); Spacer() }
    }

    private func triState(_ title: String, _ v: Bool?, set: @escaping (Bool?) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundColor(p.textSecondary)
            Picker("", selection: Binding(get: { v.map { $0 ? 1 : 0 } ?? -1 }, set: { set($0 < 0 ? nil : $0 == 1) })) {
                Text(L10n.t("ai.chat.global.models.auto")).tag(-1); Text(L10n.t("ai.chat.global.models.on")).tag(1); Text(L10n.t("ai.chat.global.models.off")).tag(0)
            }.labelsHidden().frame(width: 100)
        }
    }
}

// MARK: - Соединение и журнал ошибок

struct ChatConnectionSettings: View {
    @ObservedObject var chat: AIChatStore
    @State private var kind: AIChatErrorEntry.Kind?
    @State private var copied = false
    @EnvironmentObject private var themes: ThemeStore
    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup(title: L10n.t("ai.chat.global.cat.connection")) {
                let c = chat.connection
                HStack {
                    Circle().fill(ChatConnectionBadge.color(c.state, p)).frame(width: 10, height: 10)
                    Text(ChatConnectionBadge.title(c)).font(.callout)
                    Spacer()
                    Button(L10n.t("ai.chat.connection.check")) { Task { await chat.probeConnection() } }
                }
                if let d = c.detail { Text(d).font(.caption).foregroundColor(p.textSecondary).textSelection(.enabled) }
                if let t = c.checkedAt { Text(L10n.t("ai.chat.connection.last", Fmt.dateTime(t))).font(.caption).foregroundColor(p.textSecondary) }
            }
            SettingsGroup(title: L10n.t("ai.chat.errors.title"), hint: L10n.t("ai.chat.errors.hint")) {
                HStack {
                    Picker("", selection: $kind) { Text(L10n.t("ai.chat.find.any")).tag(AIChatErrorEntry.Kind?.none); ForEach([AIChatErrorEntry.Kind.api, .connection, .generation, .search, .storage], id: \.self) { Text(L10n.t("ai.chat.errors.kind.\($0.rawValue)")).tag(Optional($0)) } }.labelsHidden().frame(width: 200)
                    Spacer()
                    Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(chat.diagnosticsReport(), forType: .string); copied = true } label: { Label(copied ? L10n.t("ai.copy") + " ✓" : L10n.t("ai.chat.errors.copy"), systemImage: "doc.on.doc") }
                    Button(L10n.t("ai.chat.errors.clear"), role: .destructive) { chat.clearErrorLog() }.disabled(chat.errorLog.isEmpty)
                }
                let list = chat.errorLog.filter { kind == nil || $0.kind == kind }
                if list.isEmpty { Text(L10n.t("ai.chat.errors.empty")).font(.callout).foregroundColor(p.textSecondary) }
                ForEach(list.prefix(100)) { e in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(L10n.t("ai.chat.errors.kind.\(e.kind.rawValue)")).font(.caption2).padding(.horizontal, 5).padding(.vertical, 1).background(p.error.opacity(0.2)).clipShape(Capsule())
                            Text(Fmt.dateTime(e.at)).font(.caption).foregroundColor(p.textSecondary)
                            Text(verbatim: [e.endpointName, e.model].compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundColor(p.textSecondary)
                        }
                        Text(verbatim: e.message).font(.system(size: 12)).textSelection(.enabled)
                    }.padding(6).frame(maxWidth: .infinity, alignment: .leading).background(p.card.opacity(0.6)).clipShape(RoundedRectangle(cornerRadius: 7))
                }
            }
        }
    }
}

enum ChatConnectionBadge {
    static func color(_ s: AIConnectionStatus.State, _ p: Palette) -> Color {
        switch s { case .ok: return p.success; case .loading: return p.warning; case .unauthorized, .unreachable: return p.error; case .unknown: return p.textSecondary }
    }
    static func title(_ c: AIConnectionStatus) -> String {
        var t = L10n.t("ai.chat.connection.\(c.state.rawValue)")
        if c.state == .ok, let ms = c.latencyMs { t += " · \(ms) " + L10n.t("unit.ms") }
        return t
    }
}

// MARK: - Горячие клавиши

struct ChatHotkeySettings: View {
    @ObservedObject var settings: AIStudioSettingsStore
    @State private var error: String?
    @EnvironmentObject private var themes: ThemeStore
    private var p: Palette { themes.palette }

    var body: some View {
        SettingsGroup(title: L10n.t("ai.chat.global.cat.hotkeys"), hint: L10n.t("ai.chat.hotkey.hint"), reset: { settings.settings.chat.hotkeys = [:]; error = nil }) {
            ForEach(AIHotkeyAction.allCases) { a in
                HStack(spacing: 10) {
                    Text(a.title).frame(width: 230, alignment: .leading)
                    HotkeyRecorder(hotkey: Binding(get: { settings.settings.chat.hotkey(a) }, set: { settings.settings.chat.hotkeys[a.rawValue] = $0 }), action: a, onError: { error = $0 }, check: { h in
                        if let other = AIHotkeyAction.allCases.first(where: { $0 != a && settings.settings.chat.hotkey($0) == h }) { return L10n.t("ai.chat.hotkey.duplicate", other.title) }
                        return nil
                    })
                    Button(L10n.t("ai.chat.hotkey.reset")) { settings.settings.chat.hotkeys[a.rawValue] = nil }.buttonStyle(.clickingBorderless).textSelection(.disabled).disabled(settings.settings.chat.hotkeys[a.rawValue] == nil)
                    Spacer()
                }
            }
            if let e = error { Text(e).font(.caption).foregroundColor(p.error) }
        }
    }
}
