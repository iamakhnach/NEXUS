import SwiftUI
import AppKit

struct ChatExportSheet: View {
    @ObservedObject var chat: AIChatStore
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themes: ThemeStore
    @State private var format = 0
    @State private var all = false
    @State private var reasoning = false
    @State private var stats = false
    @State private var info = false
    @State private var error: String?

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("ai.chat.export.title")).font(.headline)
            Picker(L10n.t("ai.chat.export.format"), selection: $format) {
                Text(L10n.t("ai.chat.export.fmt.md")).tag(0); Text(L10n.t("ai.chat.export.fmt.json")).tag(1)
                Text(L10n.t("ai.chat.export.fmt.csv")).tag(2); Text(L10n.t("ai.chat.export.fmt.statsjson")).tag(3)
            }.pickerStyle(.radioGroup)
            if format < 2 {
                Toggle(L10n.t("ai.chat.export.allBranches"), isOn: $all).toggleStyle(.checkbox).disabled(format == 1)
                Toggle(L10n.t("ai.chat.export.reasoning"), isOn: $reasoning).toggleStyle(.checkbox)
                Toggle(L10n.t("ai.chat.export.stats"), isOn: $stats).toggleStyle(.checkbox)
                Toggle(L10n.t("ai.chat.export.requestInfo"), isOn: $info).toggleStyle(.checkbox)
            }
            Text(L10n.t("ai.chat.export.hint")).font(.caption).foregroundColor(p.textSecondary)
            if let e = error { Text(e).font(.caption).foregroundColor(p.error) }
            HStack {
                Button(L10n.t("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(L10n.t("ai.chat.export.save")) { save() }.keyboardShortcut(.defaultAction).buttonStyle(.clickingProminent)
            }
        }.padding(18).frame(width: 440)
    }

    private func save() {
        let o = AIChatExport.Options(allBranches: all, includeReasoning: reasoning, includeStats: stats, includeRequestInfo: info)
        let name = (chat.selected.map { chat.displayTitle($0) } ?? "chat").replacingOccurrences(of: "/", with: "-")
        let panel = NSSavePanel()
        let data: Data?
        switch format {
        case 0: panel.nameFieldStringValue = name + ".md"; data = chat.exportMarkdown(options: o).map { Data($0.utf8) }
        case 1: panel.nameFieldStringValue = name + ".json"; data = chat.exportJSON(options: o)
        case 2: panel.nameFieldStringValue = name + "-stats.csv"; data = chat.exportStatsCSV().map { Data($0.utf8) }
        default: panel.nameFieldStringValue = name + "-stats.json"; data = chat.exportStatsJSON()
        }
        guard let data else { error = L10n.t("ai.chat.import.corrupt"); return }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try data.write(to: url, options: .atomic); dismiss() } catch { self.error = error.localizedDescription }
    }
}

enum ChatImportDialog {
    @MainActor static func run(chat: AIChatStore) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json, .init(filenameExtension: "md") ?? .plainText, .plainText]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        var errors: [String] = []
        for u in panel.urls { if let e = chat.importFile(u) { errors.append("\(u.lastPathComponent): \(e)") } }
        if !errors.isEmpty { chat.notice = errors.joined(separator: "\n") }
    }
}
