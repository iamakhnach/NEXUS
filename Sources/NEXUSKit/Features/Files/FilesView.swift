import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct FilesRoute: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var manager: ConnectionManager

    var body: some View {
        if let id = app.selectedServerID, let conn = manager.connection(for: id) {
            Content(connection: conn)
        } else {
            EmptyStateView(systemImage: AppSection.files.systemImage,
                           title: L10n.t("placeholder.noServer"), message: L10n.t("placeholder.noServer.hint"))
        }
    }

    private struct Content: View {
        @ObservedObject var connection: ServerConnection
        @EnvironmentObject private var workspace: FilesWorkspace

        var body: some View {
            if connection.state == .connected {
                FilesScreen(store: workspace.store(for: connection)).id(connection.id)
            } else {
                DisconnectedStateView(connection: connection, section: .files)
            }
        }
    }
}

struct FilesScreen: View {
    @ObservedObject var store: FilesStore
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var admin: AdminWorkspace
    @State private var addressText = ""
    @State private var editingAddress = false
    @State private var showNewFolder = false
    @State private var renameTarget: SFTPEntry?
    @State private var nameText = ""
    @State private var dropTargeted = false
    @State private var showTransfers = true
    @State private var searchText = ""

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Rectangle().fill(p.border).frame(height: 1)
            ZStack(alignment: .bottom) {
                content
                if let n = store.notice {
                    HStack(spacing: 8) {
                        Text(n).lineLimit(3)
                        Button { store.notice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.clickingPlain).textSelection(.disabled)
                    }
                    .font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
                    .background(p.warning).foregroundColor(p.background).clipShape(Capsule()).padding(12)
                    .task(id: n) { try? await Task.sleep(nanoseconds: 6_000_000_000); if store.notice == n { store.notice = nil } }
                }
            }
            if !store.queue.items.isEmpty {
                Rectangle().fill(p.border).frame(height: 1)
                TransfersPanel(queue: store.queue, expanded: $showTransfers)
            }
        }
        .background(p.background)
        .task { await store.start() }
        .sheet(isPresented: $showNewFolder) {
            NameSheet(title: L10n.t("files.newFolder.title"), initial: "", action: L10n.t("files.newFolder.create")) { store.createFolder(named: $0) }
        }
        .sheet(item: $renameTarget) { e in
            NameSheet(title: L10n.t("files.rename.title"), initial: e.name, action: L10n.t("files.rename.apply")) { store.rename(e, to: $0) }
        }
        .sheet(item: $store.properties) { e in PropertiesSheet(store: store, entry: e) }
        .sheet(item: $store.editorPath) { t in ConfigEditorSheet(connection: store.connection, bundle: admin.bundle(for: store.connection), path: t.path) }
        .alert(L10n.t("files.conflict.title"), isPresented: Binding(get: { store.conflict != nil }, set: { if !$0 { store.conflict = nil } }), presenting: store.conflict) { c in
            Button(L10n.t("files.conflict.replace")) { c.apply(.overwrite) }
            Button(L10n.t("files.conflict.keepBoth")) { c.apply(.keepBoth) }
            Button(L10n.t("files.conflict.skip")) { c.apply(.skip) }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        } message: { c in
            Text(L10n.t("files.conflict.message", c.names.prefix(5).joined(separator: ", ") + (c.names.count > 5 ? "…" : "")))
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { store.deleteRequest != nil }, set: { if !$0 { store.deleteRequest = nil } }), titleVisibility: .visible, presenting: store.deleteRequest) { list in
            Button(L10n.t("files.delete.confirm"), role: .destructive) { store.confirmDelete(list) }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        } message: { _ in Text(L10n.t("files.delete.message")) }
    }

    private var deleteTitle: String {
        guard let l = store.deleteRequest else { return "" }
        return l.count == 1 ? L10n.t("files.delete.one", l[0].name) : L10n.t("files.delete.many", l.count)
    }

    // MARK: Верхняя панель

    private var toolbar: some View {
        HStack(spacing: 6) {
            tbButton("chevron.left", L10n.t("files.back"), enabled: store.canGoBack) { store.goBack() }.keyboardShortcut("[", modifiers: .command)
            tbButton("chevron.right", L10n.t("files.forward"), enabled: store.canGoForward) { store.goForward() }.keyboardShortcut("]", modifiers: .command)
            tbButton("arrow.up", L10n.t("files.up"), enabled: store.canGoUp) { store.goUp() }.keyboardShortcut(.upArrow, modifiers: .command)
            tbButton("arrow.clockwise", L10n.t("files.refresh"), enabled: true) { store.refresh() }.keyboardShortcut("r", modifiers: .command)
            addressBar
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundColor(p.textSecondary)
                TextField(L10n.t("files.search.placeholder"), text: $searchText, onCommit: { store.search(searchText) })
                    .textFieldStyle(.plain).frame(width: 160)
                    .onChange(of: searchText) { v in store.filter = v; if v.isEmpty { store.clearSearch() } }
                if store.searching { ProgressView().controlSize(.small) }
                if store.searchResults != nil || !searchText.isEmpty {
                    Button { searchText = ""; store.filter = ""; store.clearSearch() } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.clickingPlain).textSelection(.disabled).foregroundColor(p.textSecondary)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(p.card).clipShape(RoundedRectangle(cornerRadius: 6))
            tbButton("folder.badge.plus", L10n.t("files.newFolder"), enabled: store.searchResults == nil) { showNewFolder = true }.keyboardShortcut("n", modifiers: [.command, .shift])
            tbButton("square.and.arrow.up", L10n.t("files.upload"), enabled: store.searchResults == nil) { store.uploadWithPanel() }
            tbButton("square.and.arrow.down", L10n.t("files.download"), enabled: !store.selection.isEmpty) { store.downloadWithPanel(store.selectedEntries) }
            Toggle(isOn: $store.showHidden) { Image(systemName: store.showHidden ? "eye" : "eye.slash") }
                .toggleStyle(.button).help(L10n.t("files.hidden")).buttonStyle(.clickingBorderless).textSelection(.disabled)
            if let b = store.busy { ProgressView().controlSize(.small); Text(b).font(.caption).foregroundColor(p.textSecondary).lineLimit(1) }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(p.backgroundSecondary)
    }

    private func tbButton(_ icon: String, _ help: String, enabled: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 22, height: 22) }
            .buttonStyle(.clickingBorderless).textSelection(.disabled).help(help).disabled(!enabled)
    }

    private var addressBar: some View {
        Group {
            if editingAddress {
                TextField(L10n.t("files.path"), text: $addressText, onCommit: {
                    editingAddress = false
                    store.navigate(to: addressText)
                })
                .textFieldStyle(.roundedBorder)
                .onExitCommand { editingAddress = false }
            } else {
                HStack(spacing: 2) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 2) {
                            let parts = breadcrumbs
                            ForEach(Array(parts.enumerated()), id: \.offset) { i, c in
                                if i > 0 { Image(systemName: "chevron.right").font(.system(size: 9)).foregroundColor(p.textSecondary) }
                                Button(c.name) { store.navigate(to: c.path) }.buttonStyle(.clickingPlain).textSelection(.disabled)
                                    .foregroundColor(i == parts.count - 1 ? p.text : p.accent)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                    Button { addressText = store.path; editingAddress = true } label: { Image(systemName: "pencil") }
                        .buttonStyle(.clickingBorderless).textSelection(.disabled).help(L10n.t("files.path.edit"))
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(p.card).clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
        .frame(minWidth: 220, maxWidth: .infinity)
    }

    private var breadcrumbs: [(name: String, path: String)] {
        var out: [(String, String)] = [("/", "/")]
        var acc = ""
        for c in store.path.split(separator: "/") { acc += "/" + c; out.append((String(c), acc)) }
        return out
    }

    // MARK: Список

    @ViewBuilder private var content: some View {
        if let e = store.error, store.entries.isEmpty {
            VStack(spacing: 12) {
                EmptyStateView(systemImage: "exclamationmark.triangle", title: L10n.t("files.error.title"), message: e, expand: false)
                Button(L10n.t("files.retry")) { store.refresh() }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                if store.searchResults != nil {
                    HStack {
                        Image(systemName: "magnifyingglass")
                        Text(L10n.t("files.search.results", store.visibleEntries.count, store.path))
                        Spacer()
                    }.font(.caption).foregroundColor(p.textSecondary).padding(.horizontal, 12).padding(.vertical, 4).background(p.backgroundSecondary)
                }
                header
                Rectangle().fill(p.border).frame(height: 1)
                list
            }
            .overlay { if dropTargeted { RoundedRectangle(cornerRadius: 6).stroke(p.accent, lineWidth: 2).padding(4) } }
            .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in handleDrop(providers, into: nil) }
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            headerCell(L10n.t("files.col.name"), .name).frame(maxWidth: .infinity, alignment: .leading)
            headerCell(L10n.t("files.col.size"), .size).frame(width: 90, alignment: .trailing)
            headerCell(L10n.t("files.col.modified"), .modified).frame(width: 150, alignment: .leading).padding(.leading, 12)
            headerCell(L10n.t("files.col.permissions"), .permissions).frame(width: 110, alignment: .leading).padding(.leading, 8)
        }
        .font(.caption.weight(.semibold)).foregroundColor(p.textSecondary)
        .padding(.horizontal, 12).padding(.vertical, 5).background(p.backgroundSecondary)
    }

    private func headerCell(_ title: String, _ key: FileSortKey) -> some View {
        Button { store.toggleSort(key) } label: {
            HStack(spacing: 3) {
                Text(title)
                if store.sortKey == key { Image(systemName: store.sortAscending ? "chevron.up" : "chevron.down").font(.system(size: 8)) }
            }
        }.buttonStyle(.clickingPlain).textSelection(.disabled)
    }

    private var list: some View {
        let rows = store.visibleEntries
        return ZStack {
            List(selection: $store.selection) {
                ForEach(rows) { e in
                    FileRow(entry: e, showPath: store.searchResults != nil, p: p)
                        .tag(e.path)
                        .contentShape(Rectangle())
                        .onDrag { store.itemProvider(for: dragSet(for: e)) }
                        .onDrop(of: [.fileURL], isTargeted: nil) { providers in e.isDirectory ? handleDrop(providers, into: e) : false }
                }
            }
            .textSelection(.disabled).listStyle(.plain)
            .onDeleteCommand { store.requestDelete(store.selectedEntries) }
            // Штатный механизм списка: меню по правому щелчку, двойной щелчок и Return открывают элемент.
            .contextMenu(forSelectionType: String.self) { paths in
                menu(forPaths: paths)
            } primaryAction: { paths in
                if let e = store.visibleEntries.first(where: { paths.contains($0.path) }) { store.open(e) }
            }
            if rows.isEmpty && !store.loading {
                Text(store.searching ? L10n.t("files.searching") : L10n.t("files.empty")).foregroundColor(p.textSecondary).allowsHitTesting(false)
            }
        }
    }

    private func dragSet(for e: SFTPEntry) -> [SFTPEntry] {
        store.selection.contains(e.path) ? store.selectedEntries : [e]
    }

    @ViewBuilder private func menu(forPaths paths: Set<String>) -> some View {
        let t = store.visibleEntries.filter { paths.contains($0.path) }
        if let e = t.first { menu(for: e, targets: t) } else { emptyMenu }
    }

    @ViewBuilder private func menu(for e: SFTPEntry, targets t: [SFTPEntry]) -> some View {
        Button(L10n.t("files.menu.open")) { store.open(e) }
        Button(L10n.t("files.menu.openEditor")) { store.editorPath = EditorTarget(path: e.path) }.disabled(e.isDirectory || t.count > 1)
        Divider()
        Button(L10n.t("files.menu.copy")) { store.selection = Set(t.map(\.path)); store.copySelection(cut: false) }
        Button(L10n.t("files.menu.cut")) { store.selection = Set(t.map(\.path)); store.copySelection(cut: true) }
        Button(L10n.t("files.menu.paste")) { store.paste(into: e.isDirectory ? e.path : nil) }.disabled(!store.canPaste)
        Divider()
        Button(L10n.t("files.menu.rename")) { renameTarget = e }.disabled(t.count > 1)
        Button(L10n.t("files.menu.download")) { store.downloadWithPanel(t) }
        Button(L10n.t("files.menu.delete"), role: .destructive) { store.requestDelete(t) }
        Divider()
        Button(L10n.t("files.menu.properties")) { store.showProperties(e) }.disabled(t.count > 1)
        Button(L10n.t("files.menu.copyPath")) { store.copyPath(t) }
        CopyMenuItem(title: L10n.t("copy.name"), value: t.map(\.name).joined(separator: "\n"))
    }

    @ViewBuilder private var emptyMenu: some View {
        Button(L10n.t("files.menu.paste")) { store.paste() }.disabled(!store.canPaste)
        Button(L10n.t("files.newFolder")) { showNewFolder = true }.disabled(store.searchResults != nil)
        Button(L10n.t("files.upload")) { store.uploadWithPanel() }.disabled(store.searchResults != nil)
        Button(L10n.t("files.refresh")) { store.refresh() }
    }

    /// Бросок на список (загрузка в текущую папку) или на папку (загрузка/перемещение туда).
    private func handleDrop(_ providers: [NSItemProvider], into folder: SFTPEntry?) -> Bool {
        if !store.draggingPaths.isEmpty {
            let paths = store.draggingPaths
            store.draggingPaths = []
            if let folder { store.move(paths.filter { $0 != folder.path }, to: folder.path) }
            return folder != nil
        }
        var urls: [URL] = []
        let group = DispatchGroup()
        for pr in providers where pr.canLoadObject(ofClass: URL.self) {
            group.enter()
            _ = pr.loadObject(ofClass: URL.self) { url, _ in
                if let url, url.isFileURL { DispatchQueue.main.async { urls.append(url) } }
                group.leave()
            }
        }
        group.notify(queue: .main) { store.upload(urls, into: folder?.path) }
        return true
    }
}

struct FileRow: View {
    let entry: SFTPEntry
    let showPath: Bool
    let p: Palette

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundColor(entry.isDirectory ? p.accent : p.textSecondary).frame(width: 18)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: entry.name).foregroundColor(entry.isHidden ? p.textSecondary : p.text).lineLimit(1)
                    if showPath { Text(verbatim: SFTPPath.parent(entry.path)).font(.caption2).foregroundColor(p.textSecondary).lineLimit(1) }
                    else if let t = entry.linkTarget { Text(verbatim: "→ " + t).font(.caption2).foregroundColor(p.textSecondary).lineLimit(1) }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: entry.isDirectory ? "—" : Fmt.bytes(entry.attributes.size)).frame(width: 90, alignment: .trailing)
            Text(verbatim: entry.attributes.modifyTime.map(FileFormat.date) ?? "—").frame(width: 150, alignment: .leading).padding(.leading, 12)
            Text(verbatim: FileFormat.permissions(entry.attributes)).font(.system(.caption, design: .monospaced)).frame(width: 110, alignment: .leading).padding(.leading, 8)
        }
        .font(.callout).foregroundColor(p.text)
        .padding(.vertical, 1)
    }

    private var icon: String {
        switch entry.attributes.kind {
        case .directory: return "folder.fill"
        case .symlink: return entry.targetKind == .directory ? "folder.badge.gearshape" : "link"
        case .file: return FileFormat.icon(forName: entry.name)
        case .other: return "doc.questionmark"
        }
    }
}

/// «-rw-r-----» (открыто для проверок).
public func filePermissionString(_ a: SFTPAttributes) -> String { FileFormat.permissions(a) }

enum FileFormat {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMM yyyy, HH:mm"
        return f
    }()

    static func date(_ d: Date) -> String { formatter.string(from: d) }

    /// «drwxr-xr-x»
    static func permissions(_ a: SFTPAttributes) -> String {
        guard let p = a.permissions else { return "—" }
        let t: Character = { switch a.kind { case .directory: return "d"; case .symlink: return "l"; case .file: return "-"; case .other: return "?" } }()
        var s = String(t)
        let bits: [(UInt32, Character)] = [(0o400, "r"), (0o200, "w"), (0o100, "x"), (0o040, "r"), (0o020, "w"), (0o010, "x"), (0o004, "r"), (0o002, "w"), (0o001, "x")]
        for (m, c) in bits { s.append(p & m != 0 ? c : "-") }
        var chars = Array(s)
        if p & 0o4000 != 0 { chars[3] = chars[3] == "x" ? "s" : "S" }
        if p & 0o2000 != 0 { chars[6] = chars[6] == "x" ? "s" : "S" }
        if p & 0o1000 != 0 { chars[9] = chars[9] == "x" ? "t" : "T" }
        return String(chars)
    }

    static func icon(forName name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "gif", "webp", "svg", "bmp", "heic": return "photo"
        case "zip", "gz", "tgz", "tar", "bz2", "xz", "7z", "rar": return "archivebox"
        case "sh", "py", "js", "ts", "go", "rs", "c", "h", "cpp", "swift", "rb", "php", "java": return "chevron.left.forwardslash.chevron.right"
        case "log", "txt", "md", "conf", "cfg", "ini", "yaml", "yml", "json", "xml", "toml", "service": return "doc.text"
        case "mp3", "wav", "flac", "ogg": return "music.note"
        case "mp4", "mkv", "avi", "mov": return "film"
        case "pdf": return "doc.richtext"
        default: return "doc"
        }
    }

    static func eta(_ s: TimeInterval) -> String {
        let t = Int(s.rounded())
        if t >= 3600 { return L10n.t("files.eta.hours", t / 3600, (t % 3600) / 60) }
        if t >= 60 { return L10n.t("files.eta.minutes", t / 60, t % 60) }
        return L10n.t("files.eta.seconds", t)
    }
}

// MARK: - Очередь передач

struct TransfersPanel: View {
    @ObservedObject var queue: TransferQueue
    @Binding var expanded: Bool
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        VStack(spacing: 0) {
            HStack {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 9))
                        Text(L10n.t("files.transfers.title", queue.activeCount)).font(.caption.weight(.semibold))
                    }
                }.buttonStyle(.clickingPlain).textSelection(.disabled)
                Spacer()
                Button(L10n.t("files.transfers.clear")) { queue.clearFinished() }
                    .buttonStyle(.clickingBorderless).textSelection(.disabled).font(.caption)
                    .disabled(!queue.items.contains { $0.state.isFinished })
            }
            .padding(.horizontal, 12).padding(.vertical, 5).background(p.backgroundSecondary)
            if expanded {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(queue.items) { TransferRow(item: $0, queue: queue) }
                    }
                }.frame(maxHeight: 170)
            }
        }
    }
}

struct TransferRow: View {
    @ObservedObject var item: TransferItem
    let queue: TransferQueue
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        HStack(spacing: 10) {
            Image(systemName: item.direction == .upload ? "arrow.up.circle" : item.direction == .download ? "arrow.down.circle" : "doc.on.doc")
                .foregroundColor(p.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.name).font(.callout).lineLimit(1)
                switch item.state {
                case .running:
                    ProgressView(value: item.fraction)
                    Text(verbatim: statusLine).font(.caption2).foregroundColor(p.textSecondary).lineLimit(1)
                case .queued: Text(L10n.t("files.transfers.queued")).font(.caption2).foregroundColor(p.textSecondary)
                case .done: Text(L10n.t("files.transfers.done", Fmt.bytes(item.total))).font(.caption2).foregroundColor(p.success)
                case .cancelled: Text(L10n.t("files.transfers.cancelled")).font(.caption2).foregroundColor(p.textSecondary)
                case .failed(let m): Text(verbatim: m).font(.caption2).foregroundColor(p.error).lineLimit(2)
                }
            }
            Spacer()
            switch item.state {
            case .queued, .running:
                Button { queue.cancel(item) } label: { Image(systemName: "xmark.circle") }.buttonStyle(.clickingBorderless).textSelection(.disabled).help(L10n.t("files.transfers.cancel"))
            case .failed, .cancelled:
                Button { queue.retry(item) } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.clickingBorderless).textSelection(.disabled).help(L10n.t("files.transfers.retry"))
            case .done: EmptyView()
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
    }

    private var statusLine: String {
        var parts = ["\(Fmt.bytes(item.done)) / \(Fmt.bytes(item.total))"]
        if item.speed > 0 { parts.append(Fmt.rate(item.speed)) }
        if let e = item.eta { parts.append(FileFormat.eta(e)) }
        if item.attempt > 0 { parts.append(L10n.t("files.transfers.attempt", item.attempt)) }
        if !item.currentFile.isEmpty { parts.append(item.currentFile) }
        return parts.joined(separator: " · ")
    }
}
