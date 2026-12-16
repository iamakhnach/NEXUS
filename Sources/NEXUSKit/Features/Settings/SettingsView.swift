import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct SettingsView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case appearance, interface, notifications, about
        var id: String { rawValue }
        var title: String { L10n.t("settings.tab.\(rawValue)") }
    }

    @EnvironmentObject private var themes: ThemeStore
    @State private var tab: Tab = .appearance

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.t("settings.title")).font(.title2.weight(.bold))
            Picker("", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 560)

            ScrollView {
                Group {
                    switch tab {
                    case .appearance: AppearanceSettings()
                    case .interface: InterfaceSettings()
                    case .notifications: NotificationSettingsView()
                    case .about: AboutSettings()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Оформление

private struct AppearanceSettings: View {
    @EnvironmentObject private var themes: ThemeStore
    @State private var errorMessage: String?
    @State private var confirmDelete = false

    var body: some View {
        let p = themes.palette
        VStack(alignment: .leading, spacing: 18) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                ForEach(themes.all) { theme in ThemeTile(theme: theme) }
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle(L10n.t("settings.matrixRain"), isOn: Binding(get: { themes.matrixRain }, set: { themes.setMatrixRain($0) }))
                    .toggleStyle(.checkbox)
                    .disabled(themes.selectedID != BuiltInThemes.matrix.id)
                Text(L10n.t(themes.selectedID == BuiltInThemes.matrix.id ? "settings.matrixRain.hint" : "settings.matrixRain.hintOther"))
                    .font(.caption).foregroundColor(p.textSecondary)
            }

            HStack(spacing: 8) {
                Button(L10n.t("settings.theme.duplicate")) { themes.duplicate(themes.current) }
                Button(L10n.t("settings.theme.import")) { importTheme() }
                Button(L10n.t("settings.theme.export")) { exportTheme() }
                if !themes.current.isBuiltIn {
                    Button(L10n.t("settings.theme.delete"), role: .destructive) { confirmDelete = true }
                }
            }

            CardView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(L10n.t("settings.theme.editor")).font(.headline)
                    if themes.current.isBuiltIn {
                        Text(L10n.t("settings.theme.editor.builtinHint"))
                            .font(.callout).foregroundColor(p.textSecondary)
                    } else {
                        ThemeEditor()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .confirmationDialog(
            L10n.t("settings.theme.delete.confirm", themes.current.name),
            isPresented: $confirmDelete, titleVisibility: .visible
        ) {
            Button(L10n.t("settings.theme.delete"), role: .destructive) {
                themes.delete(id: themes.current.id)
            }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        }
        .alert(errorMessage ?? "", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
        ) {
            Button(L10n.t("common.ok"), role: .cancel) {}
        }
    }

    private func exportTheme() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "\(themes.current.name).nexus-theme.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try themes.export(id: themes.current.id, to: url) }
        catch { errorMessage = error.localizedDescription }
    }

    private func importTheme() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try themes.importTheme(from: url) }
        catch { errorMessage = error.localizedDescription }
    }
}

private struct ThemeTile: View {
    @EnvironmentObject private var themes: ThemeStore
    let theme: Theme

    var body: some View {
        let selected = themes.selectedID == theme.id
        let tp = theme.palette
        let cur = themes.palette
        Button { themes.select(theme.id) } label: {
            VStack(alignment: .leading, spacing: 8) {
                // Миниатюра темы, нарисованная её собственными цветами.
                HStack(spacing: 0) {
                    tp.backgroundSecondary.frame(width: 28)
                    VStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 3).fill(tp.card).frame(height: 14)
                        HStack(spacing: 4) {
                            ForEach(0..<3, id: \.self) { i in
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(tp.chart[i % tp.chart.count]).frame(height: 8)
                            }
                        }
                    }
                    .padding(6)
                    .background(tp.background)
                }
                .frame(height: 52)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(tp.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 6))

                HStack {
                    Text(theme.name).font(.callout.weight(.medium)).foregroundColor(cur.text)
                    Spacer()
                    if selected { Image(systemName: "checkmark.circle.fill").foregroundColor(cur.accent) }
                }
                Text(theme.isBuiltIn ? L10n.t("settings.theme.builtin") : L10n.t("settings.theme.custom"))
                    .font(.caption).foregroundColor(cur.textSecondary)
            }
            .padding(10)
            .background(cur.card)
            .overlay(RoundedRectangle(cornerRadius: 10)
                .stroke(selected ? cur.accent : cur.border, lineWidth: selected ? 2 : 1))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.clickingPlain).textSelection(.disabled)
    }
}

private struct ThemeEditor: View {
    @EnvironmentObject private var themes: ThemeStore

    private let fields: [(String, WritableKeyPath<Theme, String>)] = [
        ("color.background", \.background), ("color.backgroundSecondary", \.backgroundSecondary),
        ("color.card", \.card), ("color.border", \.border), ("color.text", \.text),
        ("color.textSecondary", \.textSecondary), ("color.accent", \.accent),
        ("color.selection", \.selection), ("color.error", \.error),
        ("color.warning", \.warning), ("color.success", \.success)
    ]

    var body: some View {
        let theme = themes.current
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("settings.theme.name")).frame(width: 170, alignment: .leading)
                TextField("", text: binding(\.name)).frame(maxWidth: 260)
            }
            Toggle(isOn: Binding(get: { theme.isDark }, set: { v in var t = theme; t.isDark = v; themes.update(t) })) {
                Text("Dark")
            }
            ForEach(fields, id: \.0) { title, path in
                HStack {
                    Text(L10n.t(title)).frame(width: 170, alignment: .leading)
                    ColorPicker("", selection: colorBinding(path)).labelsHidden()
                    Text(theme[keyPath: path]).font(.caption.monospaced()).foregroundColor(themes.palette.textSecondary)
                }
            }
            HStack(alignment: .top) {
                Text(L10n.t("color.chart")).frame(width: 170, alignment: .leading)
                HStack {
                    ForEach(theme.chart.indices, id: \.self) { i in
                        ColorPicker("", selection: chartBinding(i)).labelsHidden()
                    }
                }
            }
        }
    }

    private func binding(_ path: WritableKeyPath<Theme, String>) -> Binding<String> {
        Binding(
            get: { themes.current[keyPath: path] },
            set: { v in var t = themes.current; t[keyPath: path] = v; themes.update(t) })
    }

    private func colorBinding(_ path: WritableKeyPath<Theme, String>) -> Binding<Color> {
        Binding(
            get: { Color(hex: themes.current[keyPath: path]) },
            set: { c in var t = themes.current; t[keyPath: path] = c.hexString; themes.update(t) })
    }

    private func chartBinding(_ i: Int) -> Binding<Color> {
        Binding(
            get: { Color(hex: themes.current.chart[i]) },
            set: { c in
                var t = themes.current
                guard t.chart.indices.contains(i) else { return }
                t.chart[i] = c.hexString
                themes.update(t)
            })
    }
}

// MARK: - Интерфейс и «О приложении»

private struct InterfaceSettings: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(L10n.t("settings.interface.sidebarCompact"), isOn: $app.sidebarCollapsed)
            HStack {
                Text(L10n.t("settings.interface.sidebarWidth"))
                Slider(value: $app.sidebarWidth, in: AppState.sidebarWidthRange).frame(maxWidth: 260)
                    .disabled(app.sidebarCollapsed)
                Text(verbatim: "\(Int(app.sidebarWidth))").monospacedDigit()
            }
            Button(L10n.t("settings.interface.resetLayout")) { app.resetLayout() }
        }
    }
}

private struct AboutSettings: View {
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        VStack(alignment: .leading, spacing: 8) {
            row(L10n.t("about.version"), version)
            row(L10n.t("about.stage"), L10n.t("about.stage.value"))
            row(L10n.t("about.dataFolder"), AppPaths.supportDirectory().path)
            UpdateSettings()
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top) {
            Text(k).foregroundColor(themes.palette.textSecondary).frame(width: 170, alignment: .leading)
            Text(v).textSelection(.enabled)
        }
    }
}
