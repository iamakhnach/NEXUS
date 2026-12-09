import SwiftUI
import UniformTypeIdentifiers

struct CommandsRoute: View {
    var body: some View { CommandsScreen() }
}

struct CommandsScreen: View {
    @EnvironmentObject private var library: CommandLibrary
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var app: AppState

    enum Filter: Hashable { case all, favorites, category(CommandCategory) }

    @State private var filter: Filter = .all
    @State private var search = ""
    @State private var selection: UUID?
    @State private var editing: SavedCommand?
    @State private var runningCommand: SavedCommand?
    @State private var deleteCommand: SavedCommand?
    @State private var hovered: UUID?
    @EnvironmentObject private var admin: AdminWorkspace
    @EnvironmentObject private var manager: ConnectionManager

    private var p: Palette { themes.palette }

    private var visible: [SavedCommand] {
        library.commands.filter { c in
            switch filter {
            case .all: break
            case .favorites: if !c.favorite { return false }
            case .category(let k): if c.category != k { return false }
            }
            return search.isEmpty || c.name.localizedCaseInsensitiveContains(search) || c.description.localizedCaseInsensitiveContains(search) || c.text.localizedCaseInsensitiveContains(search)
        }.sorted { ($0.favorite ? 0 : 1, $0.name.lowercased()) < ($1.favorite ? 0 : 1, $1.name.lowercased()) }
    }

    var body: some View {
        HSplitView {
            categories.frame(minWidth: 150, idealWidth: 170, maxWidth: 220)
            VStack(spacing: 0) {
                toolbar
                Rectangle().fill(p.border).frame(height: 1)
                HSplitView {
                    list.frame(minWidth: 330)
                    if let c = selection.flatMap({ library.command($0) }) { detail(c).frame(minWidth: 320, idealWidth: 420, maxWidth: 640) }
                }
            }
        }
        .background(p.background)
        .overlay(alignment: .bottom) { NoticeBanner(text: $library.notice, palette: p) }
        .onAppear { if let c = library.pendingRun { runningCommand = c; library.pendingRun = nil } }
        .onChange(of: library.pendingRun) { c in if let c { runningCommand = c; library.pendingRun = nil } }
        .privilegePrompt(sudoExecutor)
        .sheet(item: $editing) { c in CommandEditorSheet(library: library, draft: c) }
        .sheet(item: $runningCommand) { c in RunCommandSheet(library: library, command: c) }
        .confirmationDialog(deleteCommand.map { L10n.t("cmd.delete.title", $0.name) } ?? "", isPresented: Binding(get: { deleteCommand != nil }, set: { if !$0 { deleteCommand = nil } }), titleVisibility: .visible) {
            if let c = deleteCommand {
                Button(L10n.t("cmd.delete.confirm"), role: .destructive) { library.delete(c.id); if selection == c.id { selection = nil }; deleteCommand = nil }
                Button(L10n.t("common.cancel"), role: .cancel) { deleteCommand = nil }
            }
        } message: { Text(L10n.t("cmd.delete.message")) }
    }

    /// Окно пароля sudo для фоновых команд выбранного сервера.
    private var sudoExecutor: PrivilegedExecutor {
        manager.connection(for: app.selectedServerID).map { admin.bundle(for: $0).executor } ?? .idle
    }

    // MARK: Категории

    private var categories: some View {
        List(selection: Binding(get: { Optional(filter) }, set: { if let f = $0 { filter = f } })) {
            Label(L10n.t("cmd.filter.all"), systemImage: "list.bullet").tag(Filter.all)
            Label(L10n.t("cmd.filter.favorites"), systemImage: "star.fill").tag(Filter.favorites)
            Section(L10n.t("cmd.filter.categories")) {
                ForEach(CommandCategory.allCases) { k in
                    Label { Text(k.title) } icon: { Image(systemName: k.systemImage) }
                        .badge(library.commands.filter { $0.category == k }.count).tag(Filter.category(k))
                }
            }
        }
        .textSelection(.disabled).listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(p.backgroundSecondary)
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundColor(p.textSecondary)
                TextField(L10n.t("cmd.search"), text: $search).textFieldStyle(.plain)
            }
            .padding(.horizontal, 8).padding(.vertical, 4).background(p.card).clipShape(RoundedRectangle(cornerRadius: 6))
            Spacer()
            if app.selectedServerID == nil { Label(L10n.t("cmd.noServer"), systemImage: "exclamationmark.circle").font(.caption).foregroundColor(p.warning) }
            Menu {
                Button(L10n.t("cmd.import")) { importFile() }
                Button(L10n.t("cmd.export.all")) { exportFile(nil) }
                Button(L10n.t("cmd.export.selected")) { if let s = selection { exportFile([s]) } }.disabled(selection == nil)
                Divider()
                Button(L10n.t("cmd.restore")) { library.restoreDefaults() }
            } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).frame(width: 34)
            Button { editing = SavedCommand(name: "", text: "") } label: { Label(L10n.t("cmd.new"), systemImage: "plus") }
        }
        .padding(.horizontal, 12).padding(.vertical, 8).background(p.backgroundSecondary)
    }

    // MARK: Список

    private var list: some View {
        List(selection: $selection) {
            ForEach(visible) { c in
                HStack(spacing: 10) {
                    Image(systemName: c.category.systemImage).foregroundColor(p.accent).frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: c.name).font(.callout.weight(.medium)).lineLimit(1)
                            if c.sudo { Image(systemName: "lock.shield").font(.caption).foregroundColor(p.warning).help(L10n.t("cmd.sudo.badge")) }
                            if let h = c.hotkey { Text(verbatim: "⌃⌥\(h.uppercased())").font(.system(size: 10, design: .monospaced)).padding(.horizontal, 4).background(p.border.opacity(0.5)).clipShape(RoundedRectangle(cornerRadius: 3)) }
                        }
                        Text(verbatim: c.description.isEmpty ? c.text.split(separator: "\n").first.map(String.init) ?? "" : c.description)
                            .font(.caption).foregroundColor(p.textSecondary).lineLimit(1)
                    }
                    Spacer()
                    if library.running.contains(where: { id in library.runs.first { $0.id == id }?.commandID == c.id }) { ProgressView().controlSize(.small) }
                    Button { library.toggleFavorite(c.id) } label: { Image(systemName: c.favorite ? "star.fill" : "star").foregroundColor(c.favorite ? p.warning : p.textSecondary) }
                        .buttonStyle(.clickingPlain).textSelection(.disabled).help(L10n.t("cmd.favorite"))
                        .opacity(c.favorite || hovered == c.id || selection == c.id ? 1 : 0)
                    Button { startRun(c) } label: { Image(systemName: "play.fill") }.buttonStyle(.clickingBorderless).textSelection(.disabled)
                        .disabled(app.selectedServerID == nil).help(L10n.t("cmd.run"))
                        .opacity(hovered == c.id || selection == c.id ? 1 : 0)
                }
                .contentShape(Rectangle())
                .onHover { inside in if inside { hovered = c.id } else if hovered == c.id { hovered = nil } }
                .tag(c.id)
                .contextMenu {
                    Button(L10n.t("cmd.run")) { startRun(c) }.disabled(app.selectedServerID == nil)
                    Button(L10n.t("cmd.edit")) { editing = c }
                    CopyMenuItem(title: L10n.t("copy.name"), value: c.name)
                    CopyMenuItem(title: L10n.t("copy.commandText"), value: c.text)
                    Button(L10n.t("cmd.duplicate")) { if let d = library.duplicate(c.id) { selection = d.id } }
                    Button(L10n.t(c.favorite ? "cmd.unfavorite" : "cmd.favorite")) { library.toggleFavorite(c.id) }
                    Divider()
                    Button(L10n.t("cmd.delete"), role: .destructive) { deleteCommand = c }
                }
            }
        }
        .textSelection(.disabled).listStyle(.inset).scrollContentBackground(.hidden).background(p.background)
        .overlay { if visible.isEmpty { Text(L10n.t("cmd.empty")).foregroundColor(p.textSecondary) } }
    }

    private func startRun(_ c: SavedCommand) { runningCommand = c }

    // MARK: Подробности

    private func detail(_ c: SavedCommand) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(verbatim: c.name).font(.title3.weight(.semibold)).lineLimit(2)
                    Spacer()
                    Button { selection = nil } label: { Image(systemName: "xmark") }.buttonStyle(.clickingBorderless).textSelection(.disabled)
                }
                if !c.description.isEmpty { Text(verbatim: c.description).foregroundColor(p.textSecondary) }
                Text(verbatim: c.text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8).background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
                HStack(spacing: 10) {
                    Label(c.category.title, systemImage: c.category.systemImage).font(.caption)
                    Label(c.target.title, systemImage: "play.rectangle").font(.caption)
                    if c.sudo { Label(L10n.t("cmd.sudo.badge"), systemImage: "lock.shield").font(.caption).foregroundColor(p.warning) }
                }.foregroundColor(p.textSecondary)
                HStack {
                    Button { startRun(c) } label: { Label(L10n.t("cmd.run"), systemImage: "play.fill") }.disabled(app.selectedServerID == nil)
                    Button { editing = c } label: { Label(L10n.t("cmd.edit"), systemImage: "pencil") }
                    Button { if let d = library.duplicate(c.id) { selection = d.id } } label: { Label(L10n.t("cmd.duplicate"), systemImage: "doc.on.doc") }
                    Button(role: .destructive) { deleteCommand = c } label: { Label(L10n.t("cmd.delete"), systemImage: "trash") }
                }
                Divider()
                HStack {
                    Text(L10n.t("cmd.history")).font(.headline)
                    Spacer()
                    if !library.runs(for: c.id).isEmpty { Button(L10n.t("cmd.history.clear")) { library.clearRuns(for: c.id) }.buttonStyle(.clickingBorderless).textSelection(.disabled).font(.caption) }
                }
                let runs = library.runs(for: c.id)
                if runs.isEmpty { Text(L10n.t("cmd.history.none")).font(.callout).foregroundColor(p.textSecondary) }
                ForEach(runs.prefix(20)) { r in RunRow(run: r, library: library) }
            }.padding(14)
        }
        .background(p.card)
    }

    // MARK: Импорт и экспорт

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = L10n.t("cmd.import.warning")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let n = try library.importData(try Data(contentsOf: url))
            library.notice = L10n.t("cmd.imported", n)
        } catch { library.notice = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
    }

    private func exportFile(_ ids: Set<UUID>?) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "nexus-commands.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try library.exportData(ids: ids).write(to: url, options: .atomic); library.notice = L10n.t("cmd.exported") }
        catch { library.notice = error.localizedDescription }
    }
}

struct RunRow: View {
    let run: CommandRun
    @ObservedObject var library: CommandLibrary
    @EnvironmentObject private var themes: ThemeStore
    @State private var expanded = false

    var body: some View {
        let p = themes.palette
        VStack(alignment: .leading, spacing: 4) {
            Button { expanded.toggle() } label: {
                HStack {
                    Image(systemName: run.end == nil ? "hourglass" : (run.ok ? "checkmark.circle.fill" : "xmark.octagon.fill"))
                        .foregroundColor(run.end == nil ? p.textSecondary : (run.ok ? p.success : p.error))
                    Text(verbatim: Fmt.dateTime(run.start)).font(.system(size: 12).monospacedDigit())
                    Text(verbatim: run.serverName).font(.caption).foregroundColor(p.textSecondary)
                    Spacer()
                    if let e = run.end { Text(verbatim: Fmt.duration(e.timeIntervalSince(run.start))).font(.caption).foregroundColor(p.textSecondary) }
                    if let c = run.exitCode { Text(L10n.t("sched.exit", c)).font(.caption).foregroundColor(run.ok ? p.textSecondary : p.error) }
                    if run.end == nil { Button { library.cancel(run.id) } label: { Image(systemName: "xmark.circle") }.buttonStyle(.clickingBorderless).textSelection(.disabled) }
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2)
                }
            }.buttonStyle(.clickingPlain).textSelection(.disabled)
            if expanded {
                if let e = run.error { Text(verbatim: e).font(.caption).foregroundColor(p.error) }
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: run.output.isEmpty ? L10n.t("sched.output.none") : run.output).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .topLeading).padding(8)
                }.frame(height: 160).background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Запуск с параметрами и подтверждением

struct RunCommandSheet: View {
    @ObservedObject var library: CommandLibrary
    let command: SavedCommand
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var manager: ConnectionManager
    @EnvironmentObject private var themes: ThemeStore
    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: String] = [:]
    @State private var target: RunTarget = .background
    @State private var confirmed = false
    @State private var error: String?

    private var p: Palette { themes.palette }
    private var preview: String? { try? library.prepared(command, values: values) }

    var body: some View {
        let conn = manager.connection(for: app.selectedServerID)
        let asAdmin = command.runsAsAdmin(target)
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("cmd.run.title", command.name)).font(.headline)
            if let c = conn { Text(L10n.t("cmd.onServer", c.profile.name)).font(.caption).foregroundColor(p.textSecondary) }
            ForEach(command.params) { prm in
                VStack(alignment: .leading, spacing: 2) {
                    Text(prm.label.isEmpty ? prm.name : prm.label).font(.caption).foregroundColor(p.textSecondary)
                    TextField(prm.defaultValue, text: Binding(get: { values[prm.name] ?? prm.defaultValue }, set: { values[prm.name] = $0 })).textFieldStyle(.roundedBorder)
                }
            }
            Picker(L10n.t("cmd.run.target"), selection: $target) { ForEach(RunTarget.allCases) { Text($0.title).tag($0) } }
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.t(asAdmin ? "cmd.run.willRunSudo" : "cmd.run.willRun")).font(.caption).foregroundColor(p.textSecondary)
                Text(verbatim: asAdmin ? CommandLibrary.terminalText(preview ?? command.text, sudo: true) : (preview ?? command.text))
                    .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8).background(p.background).clipShape(RoundedRectangle(cornerRadius: 6))
            }
            if command.needsConfirmation {
                Toggle(isOn: $confirmed) { Text(L10n.t(CommandSafety.isDangerous(command.text) ? "cmd.run.confirmDanger" : "cmd.run.confirm")) }
                    .toggleStyle(.checkbox)
                    .foregroundColor(CommandSafety.isDangerous(command.text) ? p.error : p.text)
            }
            if asAdmin { Text(L10n.t("cmd.run.sudoHint")).font(.caption).foregroundColor(p.textSecondary) }
            if let e = error { Text(e).font(.caption).foregroundColor(p.error) }
            HStack {
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("cmd.run")) { go() }.keyboardShortcut(.defaultAction)
                    .disabled(conn == nil || (command.needsConfirmation && !confirmed))
            }
        }
        .padding(20).frame(width: 520)
        .onAppear { target = command.target }
    }

    private func go() {
        guard let id = app.selectedServerID else { return }
        do {
            let o = try library.run(command, serverID: id, values: values, target: target)
            if case .terminal = o { app.selectedSection = .terminal }
            dismiss()
        } catch { self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
    }
}

// MARK: - Редактор команды

struct CommandEditorSheet: View {
    @ObservedObject var library: CommandLibrary
    @State var draft: SavedCommand
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themes: ThemeStore
    @State private var error: String?

    init(library: CommandLibrary, draft: SavedCommand) {
        self.library = library
        _draft = State(initialValue: draft)
    }

    private var isNew: Bool { library.command(draft.id) == nil }
    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t(isNew ? "cmd.editor.new" : "cmd.editor.edit")).font(.headline)
            TextField(L10n.t("cmd.editor.name"), text: $draft.name).textFieldStyle(.roundedBorder)
            TextField(L10n.t("cmd.editor.description"), text: $draft.description).textFieldStyle(.roundedBorder)
            Picker(L10n.t("cmd.editor.category"), selection: $draft.category) { ForEach(CommandCategory.allCases) { Text($0.title).tag($0) } }
            Text(L10n.t("cmd.editor.text")).font(.caption).foregroundColor(p.textSecondary)
            TextEditor(text: $draft.text).font(.system(size: 12, design: .monospaced)).frame(height: 100)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(p.border))
            Text(L10n.t("cmd.editor.textHint")).font(.caption2).foregroundColor(p.textSecondary)

            HStack {
                Text(L10n.t("cmd.editor.params")).font(.caption).foregroundColor(p.textSecondary)
                Spacer()
                Button { draft.params.append(CommandParam(name: "param\(draft.params.count + 1)")) } label: { Image(systemName: "plus.circle") }.buttonStyle(.clickingBorderless).textSelection(.disabled)
            }
            ForEach($draft.params) { $prm in
                HStack(spacing: 6) {
                    TextField(L10n.t("cmd.editor.param.name"), text: $prm.name).frame(width: 110)
                    TextField(L10n.t("cmd.editor.param.label"), text: $prm.label)
                    TextField(L10n.t("cmd.editor.param.default"), text: $prm.defaultValue)
                    Button { draft.params.removeAll { $0.name == prm.name } } label: { Image(systemName: "minus.circle") }.buttonStyle(.clickingBorderless).textSelection(.disabled)
                }.textFieldStyle(.roundedBorder)
            }
            Picker(L10n.t("cmd.editor.target"), selection: $draft.target) { ForEach(RunTarget.allCases) { Text($0.title).tag($0) } }
            Toggle(L10n.t("cmd.editor.confirm"), isOn: $draft.confirm)
            Toggle(L10n.t("cmd.editor.sudo"), isOn: $draft.sudo)
            if draft.sudo { Text(L10n.t("cmd.editor.sudoHint")).font(.caption).foregroundColor(p.textSecondary) }
            HStack {
                Text(L10n.t("cmd.editor.hotkey")).font(.callout)
                TextField("", text: Binding(get: { draft.hotkey ?? "" }, set: { draft.hotkey = $0.isEmpty ? nil : String($0.suffix(1)).lowercased() })).frame(width: 40).textFieldStyle(.roundedBorder)
                Text(L10n.t("cmd.editor.hotkeyHint")).font(.caption).foregroundColor(p.textSecondary)
            }
            Toggle(L10n.t("cmd.favorite"), isOn: $draft.favorite)
            if let e = error ?? draft.validationError, !draft.name.isEmpty || !draft.text.isEmpty { Text(e).font(.caption).foregroundColor(p.error) }
            HStack {
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("cmd.editor.save")) { if let e = library.save(draft) { error = e } else { dismiss() } }
                    .keyboardShortcut(.defaultAction).disabled(draft.validationError != nil)
            }
        }
        .padding(20).frame(width: 560)
    }
}
