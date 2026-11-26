import SwiftUI

struct NameSheet: View {
    let title: String
    let initial: String
    let action: String
    let onDone: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            TextField(L10n.t("files.name"), text: $text, onCommit: submit).textFieldStyle(.roundedBorder).frame(width: 320)
            if !text.isEmpty && !SFTPPath.validName(text) {
                Text(L10n.t("files.error.badName")).font(.caption).foregroundColor(.red)
            }
            HStack {
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action, action: submit).keyboardShortcut(.defaultAction).disabled(!SFTPPath.validName(text))
            }
        }
        .padding(20)
        .onAppear { text = initial }
    }

    private func submit() {
        guard SFTPPath.validName(text) else { return }
        onDone(text)
        dismiss()
    }
}

extension SFTPEntry: Hashable {
    public func hash(into h: inout Hasher) { h.combine(path) }
}

struct PropertiesSheet: View {
    @ObservedObject var store: FilesStore
    let entry: SFTPEntry
    @Environment(\.dismiss) private var dismiss
    @State private var attrs: SFTPAttributes?
    @State private var mode: UInt32 = 0
    @State private var folder: (bytes: UInt64, files: Int)?
    @State private var computing = false

    var body: some View {
        let a = attrs ?? entry.attributes
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: entry.isDirectory ? "folder.fill" : "doc").font(.title2)
                Text(verbatim: entry.name).font(.headline).lineLimit(2)
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                row(L10n.t("files.prop.path"), entry.path)
                row(L10n.t("files.prop.kind"), kindText(a))
                if let t = entry.linkTarget { row(L10n.t("files.prop.target"), t) }
                row(L10n.t("files.prop.size"), entry.isDirectory ? folderText : sizeText(a))
                row(L10n.t("files.prop.modified"), a.modifyTime.map(FileFormat.date) ?? "—")
                row(L10n.t("files.prop.accessed"), a.accessTime.map(FileFormat.date) ?? "—")
                row(L10n.t("files.prop.owner"), "uid \(a.uid.map(String.init) ?? "—"), gid \(a.gid.map(String.init) ?? "—")")
                row(L10n.t("files.prop.permissions"), FileFormat.permissions(a) + "  " + String(mode, radix: 8))
            }
            permissionEditor
            HStack {
                if entry.isDirectory {
                    Button(L10n.t("files.prop.computeSize")) {
                        computing = true
                        Task { folder = await store.folderSize(entry); computing = false }
                    }.disabled(computing)
                    if computing { ProgressView().controlSize(.small) }
                }
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("files.prop.apply")) { store.applyPermissions(entry, mode: mode); dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(mode == (a.permissions ?? 0) & 0o7777)
            }
        }
        .padding(20).frame(width: 460)
        .task {
            attrs = await store.stat(entry)
            mode = (attrs ?? entry.attributes).permissions.map { $0 & 0o7777 } ?? 0
        }
    }

    private var folderText: String {
        if let f = folder { return L10n.t("files.prop.folderSize", Fmt.bytes(f.bytes), f.files) }
        return "—"
    }

    private func sizeText(_ a: SFTPAttributes) -> String {
        guard let s = a.size else { return "—" }
        return "\(Fmt.bytes(s)) (\(s) Б)"
    }

    private func kindText(_ a: SFTPAttributes) -> String {
        switch a.kind {
        case .directory: return L10n.t("files.kind.folder")
        case .symlink: return L10n.t("files.kind.link")
        case .file: return L10n.t("files.kind.file")
        case .other: return L10n.t("files.kind.other")
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundColor(.secondary).gridColumnAlignment(.trailing)
            Text(verbatim: v).textSelection(.enabled).lineLimit(3)
        }
    }

    private var permissionEditor: some View {
        Grid(horizontalSpacing: 18, verticalSpacing: 4) {
            GridRow {
                Text("")
                Text(L10n.t("files.perm.read")); Text(L10n.t("files.perm.write")); Text(L10n.t("files.perm.exec"))
            }.font(.caption).foregroundColor(.secondary)
            permRow(L10n.t("files.perm.owner"), 0o400)
            permRow(L10n.t("files.perm.group"), 0o040)
            permRow(L10n.t("files.perm.others"), 0o004)
        }
    }

    private func permRow(_ title: String, _ base: UInt32) -> some View {
        GridRow {
            Text(title).gridColumnAlignment(.leading)
            ForEach([0, 1, 2], id: \.self) { i in
                let bit = base >> UInt32(i)
                Toggle("", isOn: Binding(get: { mode & bit != 0 }, set: { on in if on { mode |= bit } else { mode &= ~bit } }))
                    .labelsHidden()
            }
        }
    }
}
