import SwiftUI

/// Отчёт для диагностики: только то, что нужно для разбора проблем. Ключ API и его содержимое сюда не попадают
/// (в профиле хранится лишь путь к файлу ключа, а весь текст дополнительно проходит через AIRedactor).
public enum AIReport {
    @MainActor
    static func build(store: AIStore) -> String {
        build(profile: store.profile, state: store.state, snapshot: store.snapshot, preflight: store.preflight, test: store.testResult, log: store.logLines.map(\.text))
    }

    public static func build(profile pr: AIModelProfile, state: AIModelState, snapshot: AISnapshot?, preflight: [AIPreflightCheck], test: AITestResult?, log: [String]) -> String {
        var out: [String] = []
        out.append("NEXUS — отчёт ИИ-сервера")
        out.append("Время: \(Fmt.dateTime(Date()))")
        out.append("Профиль: \(pr.name)")
        out.append("Состояние: \(state.title)")
        if case .error(let m) = state { out.append("Ошибка: \(m)") }
        out.append("Адрес API: \(pr.baseURL)/v1")
        out.append("Команда запуска: \(pr.displayCommand)")
        if let s = snapshot {
            out.append("PID: \(s.process.map { String($0.pid) } ?? "—"), порт \(pr.port): \(s.portListening ? "слушает" : "свободен")")
            if let m = s.memory { out.append("RAM: занято \(Fmt.bytes(m.used)) из \(Fmt.bytes(m.total)), доступно \(Fmt.bytes(m.available)), swap \(Fmt.bytes(m.swapUsed)) / \(Fmt.bytes(m.swapTotal))") }
            out.append("CPU: \(Fmt.percent(s.cpuTotal)), частота \(Fmt.frequency(mhz: s.cpuFrequencyMHz))")
            for g in s.gpus {
                out.append("GPU #\(g.index) \(g.name): \(Fmt.percent(g.loadPercent)), VRAM \(g.memoryUsedMiB.map { String(Int($0)) } ?? "—") / \(g.memoryTotalMiB.map { String(Int($0)) } ?? "—") МиБ, \(Fmt.temperature(g.temperature)), \(Fmt.power(g.powerWatts))")
            }
            if let e = s.gpuProblem { out.append("GPU: \(e)") }
        }
        if !preflight.isEmpty {
            out.append("Проверки перед запуском:")
            preflight.forEach { out.append("  [\($0.status.rawValue)] \($0.message)") }
        }
        if let t = test {
            out.append("Тест генерации: \(t.ok ? "успешно" : "ошибка") за \(Fmt.decimal(t.totalSeconds)) с, HTTP \(t.httpCode)\(t.error.map { ", " + $0 } ?? "")")
        }
        if !log.isEmpty {
            out.append("Последние строки журнала:")
            log.suffix(40).forEach { out.append("  " + $0) }
        }
        return AIRedactor.redact(out.joined(separator: "\n"))
    }
}

struct AIReportSheet: View {
    let text: String
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("ai.report.title")).font(.headline)
            Text(L10n.t("ai.report.hint")).font(.caption).foregroundColor(p.textSecondary)
            ScrollView {
                Text(verbatim: text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.padding(8).background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
            HStack {
                CopyButton(text: text)
                Spacer()
                Button(L10n.t("common.close")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 640, height: 480)
    }
}

/// Редактор профиля: пути, адрес, порт и параметры запуска.
struct AIProfileEditor: View {
    @ObservedObject var store: AIStore
    @State var draft: AIModelProfile
    @State private var extra = ""
    @State private var error: String?
    @State private var confirmDelete = false
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themes: ThemeStore

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("ai.profile.title")).font(.headline)
                Spacer()
                Button(L10n.t("ai.profile.add")) { add(copy: false) }
                Button(L10n.t("ai.profile.duplicate")) { add(copy: true) }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    group(L10n.t("ai.profile.group.general")) {
                        text(L10n.t("ai.profile.name"), $draft.name)
                        text(L10n.t("ai.profile.host"), $draft.host)
                        HStack { Text(L10n.t("ai.profile.port")).frame(width: 200, alignment: .leading); TextField("", value: $draft.port, format: .number.grouping(.never)).textFieldStyle(.roundedBorder).frame(width: 100) }
                    }
                    group(L10n.t("ai.profile.group.paths")) {
                        text(L10n.t("ai.profile.binary"), $draft.binaryPath)
                        text(L10n.t("ai.profile.cli"), $draft.cliPath)
                        text(L10n.t("ai.profile.modelsRoot"), $draft.modelsRoot)
                        text(L10n.t("ai.profile.modelDir"), $draft.modelDir)
                        text(L10n.t("ai.profile.modelFile"), $draft.modelFile)
                        text(L10n.t("ai.profile.keyFile"), $draft.apiKeyFile)
                        Text(L10n.t("ai.profile.keyHint")).font(.caption).foregroundColor(p.textSecondary)
                    }
                    group(L10n.t("ai.profile.group.params")) {
                        num("-ngl", L10n.t("ai.profile.ngl"), $draft.gpuLayers)
                        num("-c", L10n.t("ai.profile.ctx"), $draft.contextSize)
                        num("-b", L10n.t("ai.profile.batch"), $draft.batchSize)
                        num("-ub", L10n.t("ai.profile.ubatch"), $draft.ubatchSize)
                        num("-t", L10n.t("ai.profile.threads"), $draft.threads)
                        HStack {
                            Text("-tb " + L10n.t("ai.profile.threadsBatch")).frame(width: 200, alignment: .leading)
                            TextField(L10n.t("ai.profile.auto"), text: Binding(get: { draft.threadsBatch.map(String.init) ?? "" }, set: { draft.threadsBatch = Int($0) }))
                                .textFieldStyle(.roundedBorder).frame(width: 100)
                        }
                        text("-ctk", $draft.cacheTypeK)
                        text("-ctv", $draft.cacheTypeV)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L10n.t("ai.profile.extra")).font(.callout)
                            TextEditor(text: $extra).font(.system(size: 12, design: .monospaced)).frame(height: 60).overlay(RoundedRectangle(cornerRadius: 6).stroke(p.border))
                            Text(L10n.t("ai.profile.extraHint")).font(.caption).foregroundColor(p.textSecondary)
                        }
                    }
                    group(L10n.t("ai.profile.group.timeouts")) {
                        num(nil, L10n.t("ai.profile.startTimeout"), $draft.startTimeoutSeconds)
                        num(nil, L10n.t("ai.profile.stopTimeout"), $draft.stopTimeoutSeconds)
                    }
                    group(L10n.t("ai.profile.preview")) {
                        Text(verbatim: previewCommand).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(8).background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
            if let e = error { Text(verbatim: e).font(.callout).foregroundColor(p.error) }
            HStack {
                Button(L10n.t("ai.profile.reset")) { let d = AIModelProfile(id: draft.id, name: draft.name, host: draft.host); draft = d; extra = "" }
                if store.profiles.count > 1 { Button(L10n.t("ai.profile.delete"), role: .destructive) { confirmDelete = true } }
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("common.save")) { save() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 620, height: 640)
        .onAppear { extra = draft.extraArgs.joined(separator: "\n") }
        .confirmationDialog(L10n.t("ai.profile.deleteConfirm", draft.name), isPresented: $confirmDelete, titleVisibility: .visible) {
            Button(L10n.t("ai.profile.delete"), role: .destructive) { store.deleteProfile(draft.id); dismiss() }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        }
    }

    private var previewCommand: String {
        var d = draft
        d.extraArgs = extra.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return d.displayCommand
    }

    private func save() {
        var d = draft
        d.extraArgs = extra.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let e = store.saveProfile(d) { error = e; return }
        store.selectedID = d.id
        dismiss()
    }

    private func add(copy: Bool) {
        var d = copy ? draft : AIModelProfile(host: draft.host)
        d.id = store.newProfileID()
        d.name = copy ? draft.name + " (копия)" : L10n.t("ai.profile.newName")
        d.port = copy ? draft.port + 1 : d.port + 1
        draft = d
        extra = d.extraArgs.joined(separator: "\n")
        error = nil
    }

    private func group<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        CardView { VStack(alignment: .leading, spacing: 8) { Text(title).font(.callout.weight(.semibold)); content() }.frame(maxWidth: .infinity, alignment: .leading) }
    }

    private func text(_ title: String, _ b: Binding<String>) -> some View {
        HStack { Text(title).frame(width: 200, alignment: .leading); TextField("", text: b).textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced)) }
    }

    private func num(_ flag: String?, _ title: String, _ b: Binding<Int>) -> some View {
        HStack {
            Text(flag.map { "\($0) \(title)" } ?? title).frame(width: 200, alignment: .leading)
            TextField("", value: b, format: .number.grouping(.never)).textFieldStyle(.roundedBorder).frame(width: 100)
        }
    }
}
