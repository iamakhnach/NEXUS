import SwiftUI
import AppKit

/// Редактор набора параметров генерации (для профиля, профиля параметров и значений модели по умолчанию).
struct ParamsEditor: View {
    @Binding var params: AIChatParams
    @EnvironmentObject private var themes: ThemeStore
    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            num("temperature", $params.temperature, 0...2, 0.05, 0.7)
            num("top_p", $params.topP, 0...1, 0.05, 0.95)
            int("top_k", $params.topK, 40)
            num("repeat_penalty", $params.repeatPenalty, 0.8...2, 0.05, 1.1)
            int("max_tokens", $params.maxTokens, 1024)
            int("seed", $params.seed, 42)
            HStack {
                Text("stop").frame(width: 120, alignment: .leading)
                TextField(L10n.t("ai.chat.stopSequences.hint"), text: Binding(get: { (params.stop ?? []).joined(separator: " | ") }, set: { v in
                    let parts = v.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    params.stop = parts.isEmpty ? nil : parts
                })).textFieldStyle(.roundedBorder)
            }
            Text(L10n.t("ai.chat.params.unsetHint")).font(.caption).foregroundColor(p.textSecondary)
        }
    }

    private func num(_ title: String, _ b: Binding<Double?>, _ range: ClosedRange<Double>, _ step: Double, _ def: Double) -> some View {
        HStack {
            Toggle(title, isOn: Binding(get: { b.wrappedValue != nil }, set: { b.wrappedValue = $0 ? def : nil })).toggleStyle(.checkbox).frame(width: 120, alignment: .leading)
            if let v = b.wrappedValue {
                Slider(value: Binding(get: { v }, set: { b.wrappedValue = ($0 / step).rounded() * step }), in: range).frame(width: 180)
                Text(verbatim: String(format: "%.2f", v)).font(.caption.monospacedDigit())
            }
        }
    }

    private func int(_ title: String, _ b: Binding<Int?>, _ def: Int) -> some View {
        HStack {
            Toggle(title, isOn: Binding(get: { b.wrappedValue != nil }, set: { b.wrappedValue = $0 ? def : nil })).toggleStyle(.checkbox).frame(width: 120, alignment: .leading)
            if let v = b.wrappedValue { TextField("", value: Binding(get: { v }, set: { b.wrappedValue = $0 }), format: .number.grouping(.never)).textFieldStyle(.roundedBorder).frame(width: 110) }
        }
    }
}

// MARK: - Инструкции, профили, шаблоны

struct ChatLibrarySheet: View {
    @ObservedObject var chat: AIChatStore
    @ObservedObject var settings: AIStudioSettingsStore
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themes: ThemeStore
    @State private var tab = 0

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Picker("", selection: $tab) {
                    Text(L10n.t("ai.chat.library.docs")).tag(0)
                    Text(L10n.t("ai.chat.library.profiles")).tag(1)
                    Text(L10n.t("ai.chat.library.params")).tag(2)
                    Text(L10n.t("ai.chat.library.templates")).tag(3)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 460)
                Spacer()
                Button(L10n.t("common.close")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
            switch tab {
            case 0: DocumentsPane(chat: chat, settings: settings)
            case 1: ProfilesPane(chat: chat)
            case 2: ParamProfilesPane(chat: chat)
            default: TemplatesPane(chat: chat)
            }
        }
        .padding(16).frame(width: 900, height: 640)
    }
}

private struct ListEditor<Item: Identifiable, Row: View, Editor: View>: View where Item.ID == String {
    let items: [Item]
    @Binding var selection: String?
    let row: (Item) -> Row
    let editor: (Item) -> Editor
    let toolbar: AnyView
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 6) {
                toolbar
                List(selection: $selection) { ForEach(items) { row($0).tag($0.id) } }.textSelection(.disabled).listStyle(.sidebar)
            }.frame(width: 260)
            Group {
                if let s = selection, let item = items.first(where: { $0.id == s }) { ScrollView { editor(item).padding(.trailing, 6) } }
                else { Text(L10n.t("ai.chat.library.pick")).foregroundColor(p.textSecondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
        }
    }
}

struct DocumentsPane: View {
    @ObservedObject var chat: AIChatStore
    @ObservedObject var settings: AIStudioSettingsStore
    @State private var selection: String?
    @State private var newKind = ""
    @EnvironmentObject private var themes: ThemeStore
    @State private var deleting: String?

    private var p: Palette { themes.palette }

    var body: some View {
        ListEditor(items: chat.documents, selection: $selection, row: { d in
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: d.title).lineLimit(1)
                Text(kindTitle(d.kind) + (chat.global.documentIDs.contains(d.id) ? " · " + L10n.t("ai.chat.library.active") : "")).font(.caption).foregroundColor(p.textSecondary)
            }
        }, editor: { d in editor(d) }, toolbar: AnyView(HStack {
            Button { selection = chat.newDocument(title: L10n.t("ai.chat.library.newDoc")).id } label: { Label(L10n.t("ai.chat.library.new"), systemImage: "plus") }
            Button { importDoc() } label: { Label(L10n.t("ai.chat.library.import"), systemImage: "square.and.arrow.down") }
            Spacer()
        }))
        .confirmationDialog(L10n.t("ai.chat.library.deleteDoc"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button(L10n.t("ai.chat.delete"), role: .destructive) { if let d = deleting { chat.deleteDocument(d); selection = nil }; deleting = nil }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        } message: { Text(L10n.t("ai.chat.library.deleteDoc.hint")) }
    }

    private func kindTitle(_ id: String) -> String { chat.documentKinds.first { $0.id == id }?.title ?? id }

    private func editor(_ d: AIDocument) -> some View {
        let globalIDs = chat.global.documentIDs
        let active = globalIDs.contains(d.id)
        return VStack(alignment: .leading, spacing: 10) {
            HStack { Text(L10n.t("ai.chat.library.title")).frame(width: 100, alignment: .leading); TextField("", text: Binding(get: { d.title }, set: { var n = d; n.title = $0; chat.saveDocument(n) })).textFieldStyle(.roundedBorder) }
            HStack {
                Text(L10n.t("ai.chat.library.kind")).frame(width: 100, alignment: .leading)
                Picker("", selection: Binding(get: { d.kind }, set: { var n = d; n.kind = $0; chat.saveDocument(n) })) { ForEach(chat.documentKinds) { Text($0.title).tag($0.id) } }.labelsHidden().frame(width: 240)
                TextField(L10n.t("ai.chat.library.newKind"), text: $newKind).textFieldStyle(.roundedBorder).frame(width: 160)
                Button(L10n.t("ai.chat.library.addKind")) { if let k = chat.addDocumentKind(newKind) { var n = d; n.kind = k.id; chat.saveDocument(n); newKind = "" } }.disabled(newKind.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            HStack {
                Text(L10n.t("ai.chat.library.format")).frame(width: 100, alignment: .leading)
                Picker("", selection: Binding(get: { d.format }, set: { var n = d; n.format = $0; chat.saveDocument(n) })) { Text("Markdown").tag(AIDocument.Format.markdown); Text(L10n.t("ai.chat.library.plain")).tag(AIDocument.Format.text) }.labelsHidden().frame(width: 160)
            }
            Toggle(L10n.t("ai.chat.library.activeAll"), isOn: Binding(get: { active }, set: { on in chat.setGlobalDocuments(on ? globalIDs + [d.id] : globalIDs.filter { $0 != d.id }) })).toggleStyle(.checkbox)
            if active, let i = globalIDs.firstIndex(of: d.id) {
                HStack {
                    Text(L10n.t("ai.chat.library.order", i + 1, globalIDs.count)).font(.caption).foregroundColor(p.textSecondary)
                    Button { chat.setGlobalDocuments(AIChatStore.moved(globalIDs, from: i, to: i - 1)) } label: { Image(systemName: "arrow.up") }.disabled(i == 0)
                    Button { chat.setGlobalDocuments(AIChatStore.moved(globalIDs, from: i, to: i + 1)) } label: { Image(systemName: "arrow.down") }.disabled(i == globalIDs.count - 1)
                }
            }
            TextEditor(text: Binding(get: { d.content }, set: { var n = d; n.content = $0; chat.saveDocument(n) })).font(.system(size: 12, design: .monospaced)).frame(minHeight: 280)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(p.border))
            Text(L10n.t("ai.chat.library.docHint", d.content.count)).font(.caption).foregroundColor(p.textSecondary)
            HStack {
                Button(L10n.t("ai.chat.library.duplicate")) { selection = chat.duplicateDocument(d.id)?.id }
                Button(L10n.t("ai.chat.delete"), role: .destructive) { deleting = d.id }
            }
        }
    }

    private func importDoc() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText, .plainText]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for u in panel.urls { if let d = chat.importDocument(from: u) { selection = d.id } }
    }
}

struct ProfilesPane: View {
    @ObservedObject var chat: AIChatStore
    @State private var selection: String?
    @EnvironmentObject private var themes: ThemeStore
    @State private var deleting: String?

    private var p: Palette { themes.palette }

    var body: some View {
        ListEditor(items: chat.profiles, selection: $selection, row: { pr in
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: pr.name).lineLimit(1)
                Text(pr.builtin ? L10n.t("ai.chat.library.builtin") : L10n.t("ai.chat.library.custom")).font(.caption).foregroundColor(p.textSecondary)
            }
        }, editor: { pr in editor(pr) }, toolbar: AnyView(HStack {
            Button { let n = AIBehaviorProfile(name: L10n.t("ai.chat.library.newProfile")); chat.saveProfile(n); selection = n.id } label: { Label(L10n.t("ai.chat.library.new"), systemImage: "plus") }
            Spacer()
        }))
        .confirmationDialog(L10n.t("ai.chat.library.deleteProfile"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button(L10n.t("ai.chat.delete"), role: .destructive) { if let d = deleting { chat.deleteProfile(d); selection = nil }; deleting = nil }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        } message: { Text(L10n.t("ai.chat.library.deleteProfile.hint")) }
    }

    private func save(_ x: AIBehaviorProfile) { chat.saveProfile(x) }

    private func editor(_ pr: AIBehaviorProfile) -> some View {
        let available = chat.documents.filter { !pr.documentIDs.contains($0.id) }
        let langs = chat.global.languages
        return VStack(alignment: .leading, spacing: 10) {
            HStack { Text(L10n.t("ai.chat.library.title")).frame(width: 140, alignment: .leading); TextField("", text: Binding(get: { pr.name }, set: { var n = pr; n.name = $0; save(n) })).textFieldStyle(.roundedBorder) }
            HStack { Text(L10n.t("ai.chat.library.summary")).frame(width: 140, alignment: .leading); TextField("", text: Binding(get: { pr.summary }, set: { var n = pr; n.summary = $0; save(n) })).textFieldStyle(.roundedBorder) }
            Text(L10n.t("ai.chat.library.profileDocs")).font(.callout.weight(.semibold))
            ForEach(Array(pr.documentIDs.enumerated()), id: \.element) { i, id in
                HStack {
                    Text(verbatim: chat.documents.first { $0.id == id }?.title ?? L10n.t("ai.chat.doc.missing"))
                    Spacer()
                    Button { var n = pr; n.documentIDs = AIChatStore.moved(pr.documentIDs, from: i, to: i - 1); save(n) } label: { Image(systemName: "arrow.up") }.buttonStyle(.clickingBorderless).textSelection(.disabled).disabled(i == 0)
                    Button { var n = pr; n.documentIDs = AIChatStore.moved(pr.documentIDs, from: i, to: i + 1); save(n) } label: { Image(systemName: "arrow.down") }.buttonStyle(.clickingBorderless).textSelection(.disabled).disabled(i == pr.documentIDs.count - 1)
                    Button { var n = pr; n.documentIDs.remove(at: i); save(n) } label: { Image(systemName: "xmark") }.buttonStyle(.clickingBorderless).textSelection(.disabled)
                }
            }
            Menu(L10n.t("ai.chat.settings.docs.add")) { ForEach(available) { d in Button(d.title) { var n = pr; n.documentIDs.append(d.id); save(n) } } }.fixedSize().disabled(available.isEmpty)
            Divider()
            HStack {
                Text(L10n.t("ai.chat.settings.level")).frame(width: 140, alignment: .leading)
                Picker("", selection: Binding(get: { pr.reasoning }, set: { var n = pr; n.reasoning = $0; save(n) })) {
                    Text(L10n.t("ai.chat.settings.inherit")).tag(AIReasoningLevel?.none)
                    ForEach(AIReasoningLevel.allCases) { Text($0.title).tag(Optional($0)) }
                }.labelsHidden().frame(width: 200)
            }
            Text(L10n.t("ai.chat.library.levelNote")).font(.caption).foregroundColor(p.textSecondary)
            langPicker(L10n.t("ai.chat.settings.answerLanguage"), pr.answerLanguage, langs) { var n = pr; n.answerLanguage = $0; save(n) }
            langPicker(L10n.t("ai.chat.settings.thinkingLanguage"), pr.thinkingLanguage, langs) { var n = pr; n.thinkingLanguage = $0; save(n) }
            HStack {
                Text(L10n.t("ai.chat.settings.paramProfile")).frame(width: 140, alignment: .leading)
                Picker("", selection: Binding(get: { pr.paramProfileID }, set: { var n = pr; n.paramProfileID = $0; save(n) })) {
                    Text(L10n.t("ai.chat.settings.inherit")).tag(String?.none)
                    ForEach(chat.paramProfiles) { Text($0.name).tag(Optional($0.id)) }
                }.labelsHidden().frame(width: 200)
            }
            DisclosureGroup(L10n.t("ai.chat.library.profileParams")) {
                ParamsEditor(params: Binding(get: { pr.params ?? AIChatParams() }, set: { var n = pr; n.params = $0.isEmpty ? nil : $0; save(n) })).padding(.top, 4)
            }
            HStack {
                Button(L10n.t("ai.chat.library.duplicate")) { selection = chat.duplicateProfile(pr.id)?.id }
                Button(L10n.t("ai.chat.delete"), role: .destructive) { deleting = pr.id }.disabled(pr.builtin).help(pr.builtin ? L10n.t("ai.chat.library.builtinNoDelete") : "")
            }
        }
    }

    private func langPicker(_ title: String, _ cur: String?, _ langs: [AILanguage], set: @escaping (String?) -> Void) -> some View {
        HStack {
            Text(title).frame(width: 140, alignment: .leading)
            Picker("", selection: Binding(get: { cur ?? "__inherit" }, set: { set($0 == "__inherit" ? nil : $0) })) {
                Text(L10n.t("ai.chat.settings.inherit")).tag("__inherit")
                ForEach(langs) { Text($0.name).tag($0.code) }
            }.labelsHidden().frame(width: 200)
        }
    }
}

struct ParamProfilesPane: View {
    @ObservedObject var chat: AIChatStore
    @State private var selection: String?
    @EnvironmentObject private var themes: ThemeStore

    private var p: Palette { themes.palette }

    var body: some View {
        ListEditor(items: chat.paramProfiles, selection: $selection, row: { pp in
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: pp.name).lineLimit(1)
                Text(summary(pp.params)).font(.caption).foregroundColor(p.textSecondary).lineLimit(1)
            }
        }, editor: { pp in
            VStack(alignment: .leading, spacing: 10) {
                HStack { Text(L10n.t("ai.chat.library.title")).frame(width: 100, alignment: .leading); TextField("", text: Binding(get: { pp.name }, set: { var n = pp; n.name = $0; chat.saveParamProfile(n) })).textFieldStyle(.roundedBorder) }
                ParamsEditor(params: Binding(get: { pp.params }, set: { var n = pp; n.params = $0; chat.saveParamProfile(n) }))
                HStack {
                    Button(L10n.t("ai.chat.settings.reset")) { var n = pp; n.params = AIChatParams(); chat.saveParamProfile(n) }
                    Button(L10n.t("ai.chat.library.duplicate")) { selection = chat.duplicateParamProfile(pp.id)?.id }
                    Button(L10n.t("ai.chat.delete"), role: .destructive) { chat.deleteParamProfile(pp.id); selection = nil }.disabled(pp.builtin).help(pp.builtin ? L10n.t("ai.chat.library.builtinNoDelete") : "")
                }
            }
        }, toolbar: AnyView(HStack {
            Button { let n = AIParamProfile(name: L10n.t("ai.chat.library.newParams"), params: AIChatParams(temperature: 0.7)); chat.saveParamProfile(n); selection = n.id } label: { Label(L10n.t("ai.chat.library.new"), systemImage: "plus") }
            Spacer()
        }))
    }

    private func summary(_ x: AIChatParams) -> String {
        var parts: [String] = []
        if let v = x.temperature { parts.append("T \(v)") }
        if let v = x.topP { parts.append("top_p \(v)") }
        if let v = x.topK { parts.append("top_k \(v)") }
        if let v = x.maxTokens { parts.append("max \(v)") }
        return parts.isEmpty ? L10n.t("ai.chat.library.empty") : parts.joined(separator: " · ")
    }
}

struct TemplatesPane: View {
    @ObservedObject var chat: AIChatStore
    @State private var selection: String?
    @State private var values: [String: String] = [:]
    @EnvironmentObject private var themes: ThemeStore

    private var p: Palette { themes.palette }

    var body: some View {
        ListEditor(items: chat.templates, selection: $selection, row: { t in
            VStack(alignment: .leading, spacing: 1) { Text(verbatim: t.title).lineLimit(1); Text(verbatim: t.category).font(.caption).foregroundColor(p.textSecondary) }
        }, editor: { t in
            VStack(alignment: .leading, spacing: 10) {
                HStack { Text(L10n.t("ai.chat.library.title")).frame(width: 100, alignment: .leading); TextField("", text: Binding(get: { t.title }, set: { var n = t; n.title = $0; chat.saveTemplate(n) })).textFieldStyle(.roundedBorder) }
                HStack {
                    Text(L10n.t("ai.chat.library.category")).frame(width: 100, alignment: .leading)
                    TextField("", text: Binding(get: { t.category }, set: { var n = t; n.category = $0; chat.saveTemplate(n) })).textFieldStyle(.roundedBorder).frame(width: 220)
                }
                TextEditor(text: Binding(get: { t.body }, set: { var n = t; n.body = $0; chat.saveTemplate(n) })).font(.system(size: 12, design: .monospaced)).frame(minHeight: 200)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(p.border))
                Text(L10n.t("ai.chat.library.templateHint")).font(.caption).foregroundColor(p.textSecondary)
                if !t.variables.isEmpty {
                    Text(L10n.t("ai.chat.library.variables")).font(.callout.weight(.semibold))
                    ForEach(t.variables, id: \.self) { v in
                        HStack { Text(verbatim: v).frame(width: 140, alignment: .leading); TextField("", text: Binding(get: { values[v] ?? "" }, set: { values[v] = $0 })).textFieldStyle(.roundedBorder) }
                    }
                }
                HStack {
                    Button(L10n.t("ai.chat.template.insert")) { chat.insertTemplate(t, values: values) }.buttonStyle(.clickingProminent).disabled(chat.selected == nil)
                    Button(L10n.t("ai.chat.delete"), role: .destructive) { chat.deleteTemplate(t.id); selection = nil }
                }
            }
        }, toolbar: AnyView(HStack {
            Button { let n = AITemplate(title: L10n.t("ai.chat.library.newTemplate"), body: ""); chat.saveTemplate(n); selection = n.id } label: { Label(L10n.t("ai.chat.library.new"), systemImage: "plus") }
            Spacer()
        }))
    }
}
