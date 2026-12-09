import SwiftUI

struct SchedulerRoute: View {
    var body: some View {
        AdminRoute(section: .scheduler) { conn, bundle in SchedulerScreen(store: bundle.scheduler, connection: conn) }
    }
}

struct SchedulerScreen: View {
    @ObservedObject var store: SchedulerStore
    @ObservedObject var connection: ServerConnection
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var workspace: AdminWorkspace

    @State private var editor: TaskDraft?
    @State private var deleteTask: ScheduledTask?
    @State private var showForeign = false

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Rectangle().fill(p.border).frame(height: 1)
            if let l = store.listing {
                if !l.cronAvailable && !l.systemd {
                    EmptyStateView(systemImage: "clock.badge.exclamationmark", title: L10n.t("sched.unsupported.title"), message: L10n.t("sched.unsupported.message"))
                } else {
                    HSplitView {
                        list(l).frame(minWidth: 440)
                        if let t = store.selectedTask { detail(t).frame(minWidth: 320, idealWidth: 420, maxWidth: 620) }
                    }
                }
            } else {
                VStack { if let e = store.error { Text(e).foregroundColor(p.error) } else { ProgressView(L10n.t("sched.loading")) } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(p.background)
        .overlay(alignment: .bottom) { NoticeBanner(text: $store.notice, palette: p) }
        .onAppear { store.refresh() }
        .privilegePrompt(workspace.bundle(for: connection).executor)
        .sheet(item: $editor) { draft in TaskEditorSheet(store: store, draft: draft) }
        .confirmationDialog(deleteTask.map { L10n.t("sched.delete.title", $0.meta.name) } ?? "", isPresented: Binding(get: { deleteTask != nil }, set: { if !$0 { deleteTask = nil } }), titleVisibility: .visible) {
            if let t = deleteTask {
                Button(L10n.t("sched.delete.confirm"), role: .destructive) { store.delete(t); deleteTask = nil }
                Button(L10n.t("common.cancel"), role: .cancel) { deleteTask = nil }
            }
        } message: { Text(L10n.t("sched.delete.message")) }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Text(L10n.t("section.scheduler")).font(.title3.weight(.bold))
            Spacer()
            if store.loading || store.busy { ProgressView().controlSize(.small) }
            Button {
                var d = TaskDraft(); d.mechanism = store.recommended; editor = d
            } label: { Label(L10n.t("sched.new"), systemImage: "plus") }
            Button { store.refresh() } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.clickingBorderless).textSelection(.disabled)
        }
        .padding(.horizontal, 12).padding(.vertical, 8).background(p.backgroundSecondary)
    }

    // MARK: Список

    private func list(_ l: SchedulerListing) -> some View {
        List(selection: Binding(get: { store.selection }, set: { store.select($0) })) {
            Section(L10n.t("sched.section.tasks")) {
                if l.tasks.isEmpty {
                    Text(L10n.t("sched.empty")).foregroundColor(p.textSecondary).font(.callout)
                }
                ForEach(l.tasks) { t in
                    taskRow(t).tag(t.id)
                        .contentShape(Rectangle())
                        .contextMenu {
                            CopyMenuItem(title: L10n.t("copy.name"), value: t.meta.name)
                            CopyMenuItem(title: L10n.t("copy.command"), value: t.meta.command)
                            CopyMenuItem(title: L10n.t("copy.schedule"), value: t.meta.schedule.humanDescription)
                        }
                }
            }
            Section {
                DisclosureGroup(isExpanded: $showForeign) {
                    if l.foreign.isEmpty { Text(L10n.t("sched.foreign.none")).font(.callout).foregroundColor(p.textSecondary) }
                    ForEach(l.foreign) { f in
                        VStack(alignment: .leading, spacing: 1) {
                            HStack {
                                Text(verbatim: f.schedule).font(.system(size: 12, design: .monospaced))
                                Spacer()
                                Text(verbatim: f.detail).font(.caption2).foregroundColor(p.textSecondary).lineLimit(1)
                            }
                            Text(verbatim: f.command).font(.caption).foregroundColor(p.textSecondary).lineLimit(2)
                        }
                        .contentShape(Rectangle())
                        .contextMenu {
                            CopyMenuItem(title: L10n.t("copy.command"), value: f.command)
                            CopyMenuItem(title: L10n.t("copy.schedule"), value: f.schedule)
                        }
                    }
                    Text(L10n.t("sched.foreign.hint")).font(.caption2).foregroundColor(p.textSecondary)
                } label: {
                    Text(L10n.t("sched.section.foreign", l.foreign.count)).font(.subheadline.weight(.semibold))
                }
            }
        }
        .textSelection(.disabled).listStyle(.inset).scrollContentBackground(.hidden).background(p.background)
    }

    private func taskRow(_ t: ScheduledTask) -> some View {
        HStack(spacing: 10) {
            Circle().fill(t.driftNote != nil ? p.warning : (t.enabled ? p.success : p.textSecondary)).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: t.meta.name).font(.callout.weight(.medium)).lineLimit(1)
                Text(verbatim: t.meta.schedule.humanDescription).font(.caption).foregroundColor(p.textSecondary).lineLimit(1)
                HStack(spacing: 8) {
                    Text(t.meta.mechanism == .cron ? "cron" : "systemd").font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
                        .background(p.border.opacity(0.5)).clipShape(Capsule())
                    if let n = t.nextRun, t.enabled { Text(L10n.t("sched.next", Fmt.dateTime(n))).font(.caption2).foregroundColor(p.textSecondary) }
                    if !t.enabled { Text(L10n.t("sched.paused.badge")).font(.caption2).foregroundColor(p.warning) }
                }
            }
            Spacer()
            if let r = t.lastRun {
                Image(systemName: r.ok ? "checkmark.circle.fill" : "xmark.octagon.fill").foregroundColor(r.ok ? p.success : p.error)
                    .help(L10n.t(r.ok ? "sched.lastOk" : "sched.lastFail", Fmt.dateTime(r.start), r.exitCode))
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: Подробности

    private func detail(_ t: ScheduledTask) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(verbatim: t.meta.name).font(.title3.weight(.semibold)).lineLimit(2)
                    Spacer()
                    Button { store.select(nil) } label: { Image(systemName: "xmark") }.buttonStyle(.clickingBorderless).textSelection(.disabled)
                }
                if let d = t.driftNote {
                    Label(d, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundColor(p.warning)
                }
                field(L10n.t("sched.field.schedule"), t.meta.schedule.humanDescription)
                field(L10n.t("sched.field.expression"), (t.meta.mechanism == .cron ? t.meta.schedule.cronExpression : t.meta.schedule.onCalendar) ?? "—", mono: true)
                field(L10n.t("sched.field.mechanism"), t.meta.mechanism.title)
                field(L10n.t("sched.field.command"), t.meta.command, mono: true)
                HStack {
                    Button { store.runNow(t) } label: { Label(L10n.t("sched.action.run"), systemImage: "play.fill") }.disabled(store.busy)
                    Button { store.setEnabled(t, !t.enabled) } label: {
                        Label(L10n.t(t.enabled ? "sched.action.pause" : "sched.action.resume"), systemImage: t.enabled ? "pause.fill" : "play.circle")
                    }.disabled(store.busy)
                    Button { editor = TaskDraft(task: t) } label: { Label(L10n.t("sched.action.edit"), systemImage: "pencil") }
                    Button(role: .destructive) { deleteTask = t } label: { Label(L10n.t("sched.action.delete"), systemImage: "trash") }
                }
                Divider()
                Text(L10n.t("sched.history")).font(.headline)
                if t.runs.isEmpty {
                    Text(L10n.t("sched.history.none")).font(.callout).foregroundColor(p.textSecondary)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(t.runs.suffix(15).reversed())) { r in
                            HStack {
                                Image(systemName: r.ok ? "checkmark.circle.fill" : "xmark.octagon.fill").foregroundColor(r.ok ? p.success : p.error)
                                Text(verbatim: Fmt.dateTime(r.start)).font(.system(size: 12).monospacedDigit())
                                Spacer()
                                Text(verbatim: Fmt.duration(r.duration)).font(.caption).foregroundColor(p.textSecondary)
                                Text(L10n.t("sched.exit", r.exitCode)).font(.caption).foregroundColor(r.ok ? p.textSecondary : p.error).frame(width: 90, alignment: .trailing)
                            }.padding(.vertical, 3)
                        }
                    }
                }
                Text(L10n.t("sched.output")).font(.headline)
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: store.output ?? "…").font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .topLeading).padding(8)
                }
                .frame(height: 160).background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
            }.padding(14)
        }
        .background(p.card)
    }

    private func field(_ k: String, _ v: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(.caption).foregroundColor(p.textSecondary)
            Text(verbatim: v).font(mono ? .system(size: 12, design: .monospaced) : .callout).textSelection(.enabled).lineLimit(10)
        }
    }
}

extension TaskDraft: Identifiable {}

// MARK: - Визуальный редактор

struct TaskEditorSheet: View {
    @ObservedObject var store: SchedulerStore
    @State var draft: TaskDraft
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themes: ThemeStore

    init(store: SchedulerStore, draft: TaskDraft) {
        self.store = store
        _draft = State(initialValue: draft)
    }

    private var p: Palette { themes.palette }
    private var l: SchedulerListing? { store.listing }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t(draft.id == nil ? "sched.editor.new" : "sched.editor.edit")).font(.headline)
            TextField(L10n.t("sched.editor.name"), text: $draft.name).textFieldStyle(.roundedBorder)

            Picker(L10n.t("sched.editor.mechanism"), selection: $draft.mechanism) {
                Text(mechTitle(.cron)).tag(TaskMechanism.cron).disabled(l?.cronAvailable == false)
                Text(mechTitle(.timer)).tag(TaskMechanism.timer).disabled(l?.systemd == false)
            }
            Text(L10n.t(draft.mechanism == .cron ? "sched.editor.cron.hint" : "sched.editor.timer.hint")).font(.caption).foregroundColor(p.textSecondary)

            scheduleEditor

            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.t("sched.editor.preview")).font(.caption).foregroundColor(p.textSecondary)
                Text(verbatim: draft.schedule.humanDescription).font(.callout.weight(.semibold))
                    .foregroundColor(draft.schedule.validationError == nil ? p.text : p.error)
                if draft.schedule.validationError == nil {
                    Text(verbatim: (draft.mechanism == .cron ? draft.schedule.cronExpression : draft.schedule.onCalendar) ?? L10n.t("sched.editor.noTimerExpr"))
                        .font(.system(size: 11, design: .monospaced)).foregroundColor(p.textSecondary)
                }
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading).background(p.card).clipShape(RoundedRectangle(cornerRadius: 8))

            Text(L10n.t("sched.editor.command")).font(.caption).foregroundColor(p.textSecondary)
            TextEditor(text: $draft.command).font(.system(size: 12, design: .monospaced)).frame(height: 90)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(p.border))
            Text(L10n.t("sched.editor.command.hint")).font(.caption2).foregroundColor(p.textSecondary)
            Toggle(L10n.t("sched.editor.enabled"), isOn: $draft.enabled)
            if let e = draft.validationError, !draft.name.isEmpty || !draft.command.isEmpty { Text(e).font(.caption).foregroundColor(p.error) }
            HStack {
                if store.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("sched.editor.save")) { store.save(draft) { ok in if ok { dismiss() } } }
                    .keyboardShortcut(.defaultAction).disabled(draft.validationError != nil || store.busy)
            }
        }
        .padding(20).frame(width: 520)
    }

    private func mechTitle(_ m: TaskMechanism) -> String {
        m.title + (m == store.recommended ? " — " + L10n.t("sched.editor.recommended") : "")
    }

    @ViewBuilder private var scheduleEditor: some View {
        Picker(L10n.t("sched.editor.repeat"), selection: $draft.schedule.kind) {
            ForEach(ScheduleSpec.Kind.allCases, id: \.self) { Text(L10n.t("sched.kind.\($0.rawValue)")).tag($0) }
        }
        switch draft.schedule.kind {
        case .everyMinutes:
            Stepper(value: $draft.schedule.interval, in: 1...59) { Text(L10n.t("sched.editor.every", draft.schedule.interval, RussianPlural.minutes(draft.schedule.interval))) }
        case .hourly:
            Stepper(value: $draft.schedule.minute, in: 0...59) { Text(L10n.t("sched.editor.atMinute", draft.schedule.minute)) }
        case .daily:
            timePicker
        case .weekly:
            HStack(spacing: 6) {
                ForEach(1...7, id: \.self) { d in
                    Toggle(L10n.t("sched.day.short.\(d)"), isOn: Binding(get: { draft.schedule.weekdays.contains(d) },
                                                                          set: { on in if on { draft.schedule.weekdays = Array(Set(draft.schedule.weekdays + [d])).sorted() } else { draft.schedule.weekdays.removeAll { $0 == d } } }))
                        .toggleStyle(.button)
                }
            }
            timePicker
        case .monthly:
            Stepper(value: $draft.schedule.dayOfMonth, in: 1...31) { Text(L10n.t("sched.editor.dayOfMonth", draft.schedule.dayOfMonth)) }
            timePicker
        case .custom:
            TextField("*/15 9-17 * * mon-fri", text: $draft.schedule.custom).textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
            Text(L10n.t("sched.editor.custom.hint")).font(.caption2).foregroundColor(p.textSecondary)
        }
    }

    private var timePicker: some View {
        HStack {
            Text(L10n.t("sched.editor.time"))
            Picker("", selection: $draft.schedule.hour) { ForEach(0..<24, id: \.self) { Text(verbatim: String(format: "%02d", $0)).tag($0) } }.labelsHidden().frame(width: 70)
            Text(verbatim: ":")
            Picker("", selection: $draft.schedule.minute) { ForEach(0..<60, id: \.self) { Text(verbatim: String(format: "%02d", $0)).tag($0) } }.labelsHidden().frame(width: 70)
        }
    }
}
