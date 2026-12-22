import SwiftUI
import AppKit

extension AuthMethod {
    public var title: String { L10n.t("auth.\(rawValue)") }
}

extension ColorTag {
    public var title: String { L10n.t("colortag.\(rawValue)") }
}

/// Форма создания и редактирования профиля сервера.
struct ServerEditorView: View {
    enum Mode: Identifiable {
        case new
        case edit(ServerProfile)
        var id: String {
            switch self {
            case .new: return "new"
            case .edit(let p): return p.id.uuidString
            }
        }
    }

    let mode: Mode
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var servers: ServerStore
    @EnvironmentObject private var manager: ConnectionManager

    @State private var name = ""
    @State private var host = ""
    @State private var portText = "22"
    @State private var username = ""
    @State private var auth: AuthMethod = .key
    @State private var keyPath = ""
    @State private var password = ""
    @State private var passphrase = ""
    @State private var removeSavedSecret = false
    @State private var savedPassword = false
    @State private var savedPassphrase = false
    @State private var sudoPassword = ""
    @State private var savedSudo = false
    @State private var removeSudo = false
    @State private var colorTag: ColorTag = .none
    @State private var groupsText = ""
    @State private var favorite = false
    @State private var notes = ""
    @State private var extraOptions = ""
    @State private var errorMessage: String?
    @State private var loaded = false

    private var existing: ServerProfile? {
        if case .edit(let p) = mode { return p }
        return nil
    }

    private var draft: ServerProfile {
        var p = existing ?? ServerProfile(name: "", host: "", username: "")
        p.name = name.trimmingCharacters(in: .whitespaces)
        p.host = host.trimmingCharacters(in: .whitespaces)
        p.port = Int(portText.trimmingCharacters(in: .whitespaces)) ?? 0
        p.username = username.trimmingCharacters(in: .whitespaces)
        p.authMethod = auth
        p.keyPath = auth == .key ? keyPath.trimmingCharacters(in: .whitespaces) : nil
        p.colorTag = colorTag
        p.groups = groupsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        p.isFavorite = favorite
        p.notes = notes
        p.extraOptions = extraOptions
        return p
    }

    var body: some View {
        let p = themes.palette
        let issues = draft.validationIssues()
        VStack(spacing: 0) {
            Text(existing == nil ? L10n.t("editor.title.new") : L10n.t("editor.title.edit"))
                .font(.title3.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)

            Form {
                Section(L10n.t("editor.section.main")) {
                    TextField(L10n.t("editor.name"), text: $name)
                    TextField(L10n.t("editor.host"), text: $host)
                    TextField(L10n.t("editor.port"), text: $portText)
                    TextField(L10n.t("editor.user"), text: $username)
                }
                Section(L10n.t("editor.section.auth")) {
                    Picker(L10n.t("editor.auth"), selection: $auth) {
                        ForEach(AuthMethod.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    if auth == .key {
                        LabeledContent(L10n.t("editor.keyPath")) {
                            HStack {
                                TextField("", text: $keyPath, prompt: Text("~/.ssh/id_ed25519"))
                                    .labelsHidden().multilineTextAlignment(.trailing)
                                Button(L10n.t("editor.keyPath.choose")) { chooseKey() }
                            }
                        }
                        secretField(L10n.t("editor.passphrase"), text: $passphrase, saved: savedPassphrase)
                    }
                    if auth == .password {
                        secretField(L10n.t("editor.password"), text: $password, saved: savedPassword)
                    }
                    if auth == .agent {
                        Text(L10n.t("editor.agent.hint")).font(.callout).foregroundColor(p.textSecondary)
                    }
                    if (auth == .password && savedPassword) || (auth == .key && savedPassphrase) {
                        Toggle(L10n.t("editor.secret.remove"), isOn: $removeSavedSecret)
                    }
                    Text(L10n.t("editor.secret.hint")).font(.caption).foregroundColor(p.textSecondary)
                }
                Section(L10n.t("editor.section.sudo")) {
                    secretField(L10n.t("editor.sudo"), text: $sudoPassword, saved: savedSudo)
                    if savedSudo {
                        Toggle(L10n.t("editor.sudo.remove"), isOn: $removeSudo)
                    }
                    Text(L10n.t("editor.sudo.hint")).font(.caption).foregroundColor(p.textSecondary)
                }
                Section(L10n.t("editor.section.view")) {
                    Picker(L10n.t("editor.color"), selection: $colorTag) {
                        ForEach(ColorTag.allCases, id: \.self) { tag in
                            Label(tag.title, systemImage: "circle.fill")
                                .foregroundColor(p.color(for: tag)).tag(tag)
                        }
                    }
                    TextField(L10n.t("editor.groups"), text: $groupsText)
                    Toggle(L10n.t("editor.favorite"), isOn: $favorite)
                }
                Section(L10n.t("editor.section.advanced")) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.t("editor.extra"))
                        TextEditor(text: $extraOptions)
                            .font(.system(.callout, design: .monospaced))
                            .frame(height: 56)
                        Text(L10n.t("editor.extra.hint")).font(.caption).foregroundColor(p.textSecondary)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.t("editor.notes"))
                        TextEditor(text: $notes).frame(height: 56)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            VStack(alignment: .leading, spacing: 4) {
                // В пустой новой форме замечания не показываются, пока в неё ничего не ввели.
                if loaded && (existing != nil || !(name + host + username).isEmpty) {
                    ForEach(issues.prefix(3), id: \.self) { issue in
                        Label(issue, systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundColor(p.warning)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)

            HStack {
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.t("editor.save")) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!issues.isEmpty)
            }
            .padding(16)
        }
        .frame(width: 540, height: 700)
        .background(p.background)
        .foregroundColor(p.text)
        .onAppear(perform: load)
        .alert(errorMessage ?? "", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
        ) { Button(L10n.t("common.ok"), role: .cancel) {} }
    }

    private func secretField(_ title: String, text: Binding<String>, saved: Bool) -> some View {
        HStack {
            SecureField(saved ? L10n.t("editor.secret.keepSaved") : title, text: text)
            if saved {
                Label(L10n.t("editor.secret.saved"), systemImage: "lock.fill")
                    .font(.caption).foregroundColor(themes.palette.success)
            }
        }
    }

    private func load() {
        guard !loaded else { return }
        if let p = existing {
            name = p.name; host = p.host; portText = String(p.port); username = p.username
            auth = p.authMethod; keyPath = p.keyPath ?? ""; colorTag = p.colorTag
            groupsText = p.groups.joined(separator: ", "); favorite = p.isFavorite
            notes = p.notes; extraOptions = p.extraOptions
            savedPassword = ((try? manager.secretStore.get(account: SecretAccount.password(p.id))) ?? nil) != nil
            savedPassphrase = ((try? manager.secretStore.get(account: SecretAccount.passphrase(p.id))) ?? nil) != nil
            savedSudo = ((try? manager.secretStore.get(account: SecretAccount.sudo(p.id))) ?? nil) != nil
        } else {
            let defaultKey = ["id_ed25519", "id_rsa", "id_ecdsa"]
                .map { NSHomeDirectory() + "/.ssh/" + $0 }
                .first { FileManager.default.fileExists(atPath: $0) }
            keyPath = defaultKey ?? ""
        }
        loaded = true
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory() + "/.ssh")
        panel.showsHiddenFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { keyPath = url.path }
    }

    private func save() {
        let profile = draft
        guard profile.validationIssues().isEmpty else { return }
        let store = manager.secretStore
        do {
            // Секреты — только в Keychain. Лишние (от прежнего способа входа) удаляются.
            switch auth {
            case .password:
                if !password.isEmpty { try store.set(password, account: SecretAccount.password(profile.id)) }
                if removeSavedSecret { try store.delete(account: SecretAccount.password(profile.id)) }
                try store.delete(account: SecretAccount.passphrase(profile.id))
            case .key:
                if !passphrase.isEmpty { try store.set(passphrase, account: SecretAccount.passphrase(profile.id)) }
                if removeSavedSecret { try store.delete(account: SecretAccount.passphrase(profile.id)) }
                try store.delete(account: SecretAccount.password(profile.id))
            case .agent:
                try store.delete(account: SecretAccount.password(profile.id))
                try store.delete(account: SecretAccount.passphrase(profile.id))
            }
            if !sudoPassword.isEmpty { try store.set(sudoPassword, account: SecretAccount.sudo(profile.id)) }
            else if removeSudo { try store.delete(account: SecretAccount.sudo(profile.id)) }
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        if existing == nil { servers.add(profile) } else { servers.update(profile) }
        dismiss()
    }
}
