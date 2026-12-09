import SwiftUI

struct AutomationRoute: View {
    var body: some View { AutomationScreen() }
}

struct AutomationScreen: View {
    @EnvironmentObject private var library: ScenarioLibrary
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var servers: ServerStore
    @EnvironmentObject private var admin: AdminWorkspace
    @EnvironmentObject private var manager: ConnectionManager

    @State private var selection: UUID?
    @State private var editing: Scenario?
    @State private var runRequest: Scenario?
    @State private var deleteScenario: Scenario?
    @State private var logRun: ScenarioRun?

    private var p: Palette { themes.palette }

    var body: some View {
        HSplitView {
            list.frame(minWidth: 280, idealWidth: 320, maxWidth: 420)
            if let s = selection.flatMap({ library.scenario($0) }) { detail(s) }
            else { EmptyStateView(systemImage: "list.number", title: L10n.t("auto.empty.title"), message: L10n.t("auto.empty.message")) }
        }
        .background(p.background)
        .overlay(alignment: .bottom) { NoticeBanner(text: $library.notice, palette: p) }
        .privilegePrompt(sudoExecutor)
        .sheet(item: $editing) { s in ScenarioEditorSheet(library: library, draft: s) }
        .sheet(item: $runRequest) { s in ScenarioRunSheet(library: library, scenario: s) }
        .sheet(item: $logRun) { r in RunLogSheet(run: r) }
        .confirmationDialog(deleteScenario.map { L10n.t("auto.delete.title", $0.name) } ?? "", isPresented: Binding(get: { deleteScenario != nil }, set: { if !$0 { deleteScenario = nil } }), titleVisibility: .visible) {
            if let s = deleteScenario {
                Button(L10n.t("auto.delete.confirm"), role: .destructive) { library.delete(s.id); if selection == s.id { selection = nil }; deleteScenario = nil }
                Button(L10n.t("common.cancel"), role: .cancel) { deleteScenario = nil }
            }
        } message: { Text(L10n.t("auto.delete.message")) }
    }

    /// Окно пароля sudo привязано к выбранному серверу.
    private var sudoExecutor: PrivilegedExecutor {
        if let c = manager.connection(for: app.selectedServerID) { return admin.bundle(for: c).executor }
        // Заглушка: без выбранного сервера sudo-шагов нет.
        return Self.idle
    }
    private static let idle = PrivilegedExecutor(runner: AdminRunner(executor: NullExecutor()))

    // MARK: Список

    private var list: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L10n.t("section.scripts")).font(.title3.weight(.bold))
                Spacer()
                Button { editing = Scenario(name: "", steps: [ScenarioStep(title: "")]) } label: { Label(L10n.t("auto.new"), systemImage: "plus") }
            }.padding(.horizontal, 12).padding(.vertical, 8).background(p.backgroundSecondary)
            Rectangle().fill(p.border).frame(height: 1)
            List(selection: $selection) {
                if !library.live.isEmpty {
                    Section(L10n.t("auto.section.running")) {
                        ForEach(Array(library.live.values).sorted { $0.start < $1.start }) { r in
                            HStack {
                                ProgressView().controlSize(.small)
                                VStack(alignment: .leading) {
                                    Text(verbatim: r.scenarioName).font(.callout)
                                    Text(verbatim: "\(r.serverName) · \(L10n.t("auto.step.of", r.logs.count))").font(.caption).foregroundColor(p.textSecondary)
                                }
                                Spacer()
                                Button { logRun = r } label: { Image(systemName: "text.alignleft") }.buttonStyle(.clickingBorderless).textSelection(.disabled)
                                Button { library.cancel(r.id) } label: { Image(systemName: "stop.circle") }.buttonStyle(.clickingBorderless).textSelection(.disabled).help(L10n.t("auto.cancel"))
                            }
                        }
                    }
                }
                Section(L10n.t("auto.section.scenarios")) {
                    ForEach(library.scenarios) { s in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: s.name).font(.callout.weight(.medium))
                            HStack(spacing: 6) {
                                Text(L10n.t("auto.stepsCount", s.steps.count)).font(.caption).foregroundColor(p.textSecondary)
                                if s.hasSudo { Image(systemName: "lock.shield").font(.caption).foregroundColor(p.warning) }
                                if let last = library.runs(for: s.id).first {
                                    Image(systemName: last.status == .ok ? "checkmark.circle.fill" : "xmark.octagon.fill").font(.caption).foregroundColor(last.status == .ok ? p.success : p.error)
                                }
                            }
                        }.tag(s.id)
                        .contentShape(Rectangle())
                        .contextMenu {
                            CopyMenuItem(title: L10n.t("copy.name"), value: s.name)
                        }
                    }
                }
            }.textSelection(.disabled).listStyle(.inset).scrollContentBackground(.hidden).background(p.background)
        }
    }

    // MARK: Подробности и визуальные шаги

    private func detail(_ s: Scenario) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(verbatim: s.name).font(.title2.weight(.bold))
                    Spacer()
                    Button { runRequest = s } label: { Label(L10n.t("auto.run"), systemImage: "play.fill") }.buttonStyle(.clickingProminent)
                    Button { editing = s } label: { Label(L10n.t("auto.edit"), systemImage: "pencil") }
                    Button { if let d = library.duplicate(s.id) { selection = d.id } } label: { Image(systemName: "doc.on.doc") }.help(L10n.t("cmd.duplicate"))
                    Button(role: .destructive) { deleteScenario = s } label: { Image(systemName: "trash") }
                }
                if !s.description.isEmpty { Text(verbatim: s.description).foregroundColor(p.textSecondary) }
                StepFlowView(scenario: s, palette: p)
                Divider()
                Text(L10n.t("auto.history")).font(.headline)
                let runs = library.runs(for: s.id)
                if runs.isEmpty { Text(L10n.t("auto.history.none")).font(.callout).foregroundColor(p.textSecondary) }
                ForEach(runs.prefix(20)) { r in
                    Button { logRun = r } label: {
                        HStack {
                            Image(systemName: icon(r.status)).foregroundColor(color(r.status))
                            Text(verbatim: Fmt.dateTime(r.start)).font(.system(size: 12).monospacedDigit())
                            Text(verbatim: r.serverName).font(.caption).foregroundColor(p.textSecondary)
                            Spacer()
                            if let e = r.end { Text(verbatim: Fmt.duration(e.timeIntervalSince(r.start))).font(.caption).foregroundColor(p.textSecondary) }
                            Text(L10n.t("auto.status.\(r.status.rawValue)")).font(.caption).foregroundColor(color(r.status))
                        }.contentShape(Rectangle())
                    }.buttonStyle(.clickingPlain).textSelection(.disabled)
                }
            }.padding(18)
        }
    }

    private func icon(_ s: ScenarioRun.Status) -> String {
        switch s { case .ok: return "checkmark.circle.fill"; case .failed: return "xmark.octagon.fill"; case .cancelled: return "stop.circle.fill"; case .running: return "hourglass" }
    }
    private func color(_ s: ScenarioRun.Status) -> Color {
        switch s { case .ok: return p.success; case .failed: return p.error; case .cancelled: return p.warning; case .running: return p.textSecondary }
    }
}

final class NullExecutor: RemoteExecutor {
    var isReadyForCommands: Bool { false }
    func exec(_ command: String, timeout: TimeInterval) async throws -> ExecResult { throw SSHError.notConnected }
    func openStream(_ command: String) async throws -> AgentTransport { throw SSHError.notConnected }
}

/// Визуальное представление сценария: шаги карточками, связи и условия — подписями между ними.
struct StepFlowView: View {
    let scenario: Scenario
    let palette: Palette

    private func name(_ id: UUID) -> String {
        guard let i = scenario.steps.firstIndex(where: { $0.id == id }) else { return "?" }
        return "\(i + 1). \(scenario.steps[i].title)"
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(scenario.steps.enumerated()), id: \.element.id) { i, s in
                if i > 0 {
                    Rectangle().fill(palette.border).frame(width: 2, height: 14)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(verbatim: "\(i + 1)").font(.caption.weight(.bold)).frame(width: 22, height: 22).background(palette.accent).foregroundColor(palette.background).clipShape(Circle())
                        Image(systemName: s.kind == .pause ? "pause.circle" : (s.sudo ? "lock.shield" : "terminal")).foregroundColor(s.sudo ? palette.warning : palette.accent)
                        Text(verbatim: s.title).font(.callout.weight(.medium))
                        Spacer()
                        if s.retries > 0 { Label("×\(s.retries + 1)", systemImage: "arrow.triangle.2.circlepath").font(.caption2).foregroundColor(palette.textSecondary) }
                    }
                    Text(verbatim: s.kind == .pause ? L10n.t("auto.pause.text", Int(s.pauseSeconds)) : s.text)
                        .font(.system(size: 11, design: .monospaced)).foregroundColor(palette.textSecondary).lineLimit(2)
                    HStack(spacing: 6) {
                        if s.condition != .always { badge(L10n.t("auto.badge.if", s.condition.title), palette.warning) }
                        if s.expectedCodes != [0] { badge(L10n.t("auto.badge.codes", s.expectedCodes.map(String.init).joined(separator: ", ")), palette.textSecondary) }
                        switch s.onFailure {
                        case .stop: EmptyView()
                        case .continue: badge(L10n.t("auto.badge.continue"), palette.textSecondary)
                        case .goTo(let t): badge(L10n.t("auto.badge.onFailGoto", name(t)), palette.error)
                        }
                        if let t = s.onSuccessGoTo { badge(L10n.t("auto.badge.onOkGoto", name(t)), palette.success) }
                    }
                }
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.card).clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border))
            }
        }
    }

    private func badge(_ t: String, _ c: Color) -> some View {
        Text(verbatim: t).font(.caption2).padding(.horizontal, 6).padding(.vertical, 2).background(c.opacity(0.18)).foregroundColor(c).clipShape(Capsule())
    }
}

// MARK: - Предупреждение перед запуском

struct ScenarioRunSheet: View {
    @ObservedObject var library: ScenarioLibrary
    let scenario: Scenario
    @EnvironmentObject private var servers: ServerStore
    @EnvironmentObject private var manager: ConnectionManager
    @EnvironmentObject private var themes: ThemeStore
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Set<UUID> = []
    @State private var confirmed = false

    private var p: Palette { themes.palette }
    private var candidates: [ServerProfile] {
        scenario.serverIDs.isEmpty ? servers.servers : servers.servers.filter { scenario.serverIDs.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("auto.run.title", scenario.name)).font(.headline)
            Text(L10n.t("auto.run.warning")).font(.callout).foregroundColor(p.warning)
            Text(L10n.t("auto.run.commands")).font(.caption).foregroundColor(p.textSecondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(scenario.steps.enumerated()), id: \.element.id) { i, s in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: "\(i + 1). \(s.title)" + (s.sudo ? " · sudo" : "")).font(.caption.weight(.semibold))
                            if s.kind == .command { Text(verbatim: s.text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled) }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }.frame(height: 150).background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
            Text(L10n.t("auto.run.servers")).font(.caption).foregroundColor(p.textSecondary)
            ForEach(candidates) { s in
                let on = manager.connection(for: s.id)?.state == .connected
                Toggle(isOn: Binding(get: { chosen.contains(s.id) }, set: { v in if v { chosen.insert(s.id) } else { chosen.remove(s.id) } })) {
                    HStack { Text(verbatim: s.name); if !on { Text(L10n.t("auto.run.offline")).font(.caption).foregroundColor(p.textSecondary) } }
                }.toggleStyle(.checkbox).disabled(!on)
            }
            if candidates.isEmpty { Text(L10n.t("auto.run.noServers")).font(.caption).foregroundColor(p.textSecondary) }
            if scenario.hasSudo { Text(L10n.t("auto.run.sudo")).font(.caption).foregroundColor(p.textSecondary) }
            Toggle(L10n.t("auto.run.confirm"), isOn: $confirmed).toggleStyle(.checkbox)
            HStack {
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("auto.run")) { library.start(scenario, servers: candidates.map(\.id).filter { chosen.contains($0) }); dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(chosen.isEmpty || !confirmed)
            }
        }
        .padding(20).frame(width: 560)
    }
}

// MARK: - Журнал запуска

struct RunLogSheet: View {
    let run: ScenarioRun
    @EnvironmentObject private var library: ScenarioLibrary
    @EnvironmentObject private var themes: ThemeStore
    @Environment(\.dismiss) private var dismiss

    private var current: ScenarioRun { library.live[run.id] ?? library.history.first { $0.id == run.id } ?? run }

    var body: some View {
        let p = themes.palette
        let r = current
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: "\(r.scenarioName) — \(r.serverName)").font(.headline)
                Spacer()
                if r.status == .running { ProgressView().controlSize(.small); Button(L10n.t("auto.cancel")) { library.cancel(r.id) } }
                else { Text(L10n.t("auto.status.\(r.status.rawValue)")).foregroundColor(r.status == .ok ? p.success : p.error) }
            }
            if let f = r.failureReason { Text(verbatim: f).font(.callout).foregroundColor(p.error) }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(r.logs) { l in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Image(systemName: l.status == .ok ? "checkmark.circle.fill" : (l.status == .skipped ? "arrow.uturn.right.circle" : "xmark.octagon.fill"))
                                    .foregroundColor(l.status == .ok ? p.success : (l.status == .skipped ? p.textSecondary : p.error))
                                Text(verbatim: l.title).font(.callout.weight(.medium))
                                if l.attempt > 1 { Text(L10n.t("auto.log.attempt", l.attempt)).font(.caption).foregroundColor(p.textSecondary) }
                                Spacer()
                                if let c = l.exitCode { Text(L10n.t("sched.exit", c)).font(.caption).foregroundColor(p.textSecondary) }
                            }
                            if let n = l.note { Text(verbatim: n).font(.caption).foregroundColor(p.textSecondary) }
                            if !l.output.isEmpty {
                                Text(verbatim: l.output).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(6).background(p.background).clipShape(RoundedRectangle(cornerRadius: 5))
                            }
                        }
                    }
                    if r.status == .running { Text(L10n.t("auto.log.running")).font(.caption).foregroundColor(p.textSecondary) }
                }
            }
            HStack { Spacer(); Button(L10n.t("common.close")) { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(20).frame(width: 640, height: 520)
    }
}

// MARK: - Редактор сценария

struct ScenarioEditorSheet: View {
    @ObservedObject var library: ScenarioLibrary
    @State var draft: Scenario
    @EnvironmentObject private var servers: ServerStore
    @EnvironmentObject private var themes: ThemeStore
    @Environment(\.dismiss) private var dismiss
    @State private var stepIndex: Int?
    @State private var error: String?

    init(library: ScenarioLibrary, draft: Scenario) {
        self.library = library
        _draft = State(initialValue: draft)
    }

    private var p: Palette { themes.palette }
    private var isNew: Bool { library.scenario(draft.id) == nil }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.t(isNew ? "auto.editor.new" : "auto.editor.edit")).font(.headline)
                TextField(L10n.t("auto.editor.name"), text: $draft.name).textFieldStyle(.roundedBorder)
                TextField(L10n.t("auto.editor.description"), text: $draft.description).textFieldStyle(.roundedBorder)
                Text(L10n.t("auto.editor.servers")).font(.caption).foregroundColor(p.textSecondary)
                Text(L10n.t("auto.editor.serversHint")).font(.caption2).foregroundColor(p.textSecondary)
                ForEach(servers.servers) { s in
                    Toggle(isOn: Binding(get: { draft.serverIDs.contains(s.id) }, set: { on in
                        if on { draft.serverIDs.append(s.id) } else { draft.serverIDs.removeAll { $0 == s.id } } })) { Text(verbatim: s.name) }.toggleStyle(.checkbox)
                }
                Spacer()
                if let e = error ?? (draft.name.isEmpty ? nil : draft.validationError) { Text(e).font(.caption).foregroundColor(p.error) }
                HStack {
                    Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(L10n.t("auto.editor.save")) { if let e = library.save(draft) { error = e } else { dismiss() } }
                        .keyboardShortcut(.defaultAction).disabled(draft.validationError != nil)
                }
            }.padding(20).frame(width: 250)
            Rectangle().fill(p.border).frame(width: 1)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L10n.t("auto.editor.steps")).font(.headline)
                    Spacer()
                    Button { draft.steps.append(ScenarioStep(title: "")); stepIndex = draft.steps.count - 1 } label: { Label(L10n.t("auto.editor.addStep"), systemImage: "plus") }
                    Button { draft.steps.append(ScenarioStep(title: L10n.t("auto.editor.pauseTitle"), kind: .pause, pauseSeconds: 5)); stepIndex = draft.steps.count - 1 } label: { Label(L10n.t("auto.editor.addPause"), systemImage: "pause.circle") }
                }
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(Array(draft.steps.enumerated()), id: \.element.id) { i, s in
                            HStack(spacing: 6) {
                                VStack(spacing: 0) {
                                    Button { move(i, -1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.clickingBorderless).textSelection(.disabled).disabled(i == 0)
                                    Button { move(i, 1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.clickingBorderless).textSelection(.disabled).disabled(i == draft.steps.count - 1)
                                }
                                Button { stepIndex = i } label: {
                                    HStack {
                                        Text(verbatim: "\(i + 1)").font(.caption.weight(.bold)).frame(width: 20, height: 20).background(p.accent).foregroundColor(p.background).clipShape(Circle())
                                        VStack(alignment: .leading) {
                                            Text(verbatim: s.title.isEmpty ? L10n.t("auto.editor.untitled") : s.title).font(.callout)
                                            Text(verbatim: s.kind == .pause ? L10n.t("auto.pause.text", Int(s.pauseSeconds)) : s.text).font(.system(size: 10, design: .monospaced)).foregroundColor(p.textSecondary).lineLimit(1)
                                        }
                                        Spacer()
                                        if let e = s.validationError { Image(systemName: "exclamationmark.triangle.fill").foregroundColor(p.warning).help(e) }
                                    }
                                    .padding(8).background(stepIndex == i ? p.selection : p.card).clipShape(RoundedRectangle(cornerRadius: 6))
                                }.buttonStyle(.clickingPlain).textSelection(.disabled)
                                Button { draft.steps.remove(at: i); stepIndex = nil } label: { Image(systemName: "trash") }.buttonStyle(.clickingBorderless).textSelection(.disabled)
                            }
                        }
                    }
                }
                if let i = stepIndex, draft.steps.indices.contains(i) {
                    Divider()
                    StepEditor(step: $draft.steps[i], others: draft.steps.enumerated().filter { $0.offset != i }.map { ($0.element.id, "\($0.offset + 1). \($0.element.title)") }, palette: p)
                }
            }.padding(20).frame(width: 520, height: 640)
        }
    }

    private func move(_ i: Int, _ d: Int) {
        let j = i + d
        guard draft.steps.indices.contains(j) else { return }
        draft.steps.swapAt(i, j)
        stepIndex = j
    }
}

struct StepEditor: View {
    @Binding var step: ScenarioStep
    let others: [(UUID, String)]
    let palette: Palette

    private enum CondKind: String, CaseIterable { case always, previousOK, previousFailed, contains, notContains }
    private enum FailKind: String, CaseIterable { case stop, `continue`, goTo }

    private var condKind: CondKind {
        switch step.condition { case .always: return .always; case .previousOK: return .previousOK; case .previousFailed: return .previousFailed
        case .outputContains: return .contains; case .outputNotContains: return .notContains }
    }
    private var condText: String {
        switch step.condition { case .outputContains(let s), .outputNotContains(let s): return s; default: return "" }
    }
    private var failKind: FailKind {
        switch step.onFailure { case .stop: return .stop; case .continue: return .continue; case .goTo: return .goTo }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(L10n.t("auto.step.title"), text: $step.title).textFieldStyle(.roundedBorder)
            if step.kind == .command {
                TextEditor(text: $step.text).font(.system(size: 12, design: .monospaced)).frame(height: 70).overlay(RoundedRectangle(cornerRadius: 6).stroke(palette.border))
                Toggle(L10n.t("auto.step.sudo"), isOn: $step.sudo).toggleStyle(.checkbox)
                HStack {
                    Stepper(value: $step.timeoutSeconds, in: 1...3600, step: 10) { Text(L10n.t("auto.step.timeout", Int(step.timeoutSeconds))).font(.caption) }
                    Stepper(value: $step.retries, in: 0...5) { Text(L10n.t("auto.step.retries", step.retries)).font(.caption) }
                }
                TextField(L10n.t("auto.step.codes"), text: Binding(get: { step.expectedCodes.map(String.init).joined(separator: ", ") },
                                                                    set: { step.expectedCodes = $0.split(whereSeparator: { $0 == "," || $0 == " " }).compactMap { Int($0) } })).textFieldStyle(.roundedBorder)
            } else {
                Stepper(value: $step.pauseSeconds, in: 0...3600, step: 1) { Text(L10n.t("auto.step.pause", Int(step.pauseSeconds))) }
            }
            Picker(L10n.t("auto.step.condition"), selection: Binding(get: { condKind }, set: { k in
                switch k {
                case .always: step.condition = .always
                case .previousOK: step.condition = .previousOK
                case .previousFailed: step.condition = .previousFailed
                case .contains: step.condition = .outputContains(condText)
                case .notContains: step.condition = .outputNotContains(condText)
                }
            })) { ForEach(CondKind.allCases, id: \.self) { Text(L10n.t("auto.condkind.\($0.rawValue)")).tag($0) } }
            if condKind == .contains || condKind == .notContains {
                TextField(L10n.t("auto.step.condText"), text: Binding(get: { condText }, set: { step.condition = condKind == .contains ? .outputContains($0) : .outputNotContains($0) })).textFieldStyle(.roundedBorder)
            }
            Picker(L10n.t("auto.step.onFailure"), selection: Binding(get: { failKind }, set: { k in
                switch k { case .stop: step.onFailure = .stop; case .continue: step.onFailure = .continue; case .goTo: if let f = others.first { step.onFailure = .goTo(f.0) } }
            })) { ForEach(FailKind.allCases, id: \.self) { Text(L10n.t("auto.failkind.\($0.rawValue)")).tag($0) } }
            if case .goTo(let t) = step.onFailure {
                Picker(L10n.t("auto.step.gotoTarget"), selection: Binding(get: { t }, set: { step.onFailure = .goTo($0) })) { ForEach(others, id: \.0) { Text(verbatim: $0.1).tag($0.0) } }
            }
            Picker(L10n.t("auto.step.onSuccess"), selection: Binding(get: { step.onSuccessGoTo }, set: { step.onSuccessGoTo = $0 })) {
                Text(L10n.t("auto.step.next")).tag(UUID?.none)
                ForEach(others, id: \.0) { Text(verbatim: L10n.t("auto.step.goto", $0.1)).tag(UUID?.some($0.0)) }
            }
        }
    }
}
