import SwiftUI

/// Быстрый переход (⌘K): разделы, серверы и темы.
struct CommandPaletteView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var servers: ServerStore

    @State private var query = ""
    @State private var selection = 0
    @FocusState private var focused: Bool

    struct Item: Identifiable {
        let id: String
        let title: String
        let kind: String
        let systemImage: String
        let action: () -> Void
    }

    private var items: [Item] {
        var all: [Item] = AppSection.allCases.map { section in
            Item(id: "section.\(section.rawValue)", title: section.title,
                 kind: L10n.t("palette.kind.section"), systemImage: section.systemImage) {
                app.selectedSection = section
            }
        }
        all += servers.servers.map { s in
            Item(id: "server.\(s.id)", title: s.name, kind: L10n.t("palette.kind.server"),
                 systemImage: "server.rack") {
                app.selectedServerID = s.id
            }
        }
        all += themes.all.map { t in
            Item(id: "theme.\(t.id)", title: t.name, kind: L10n.t("palette.kind.theme"),
                 systemImage: "paintpalette") {
                themes.select(t.id)
            }
        }
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return all }
        return all.filter {
            $0.title.localizedCaseInsensitiveContains(q) || $0.kind.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        let p = themes.palette
        let results = items
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundColor(p.textSecondary)
                TextField(L10n.t("palette.placeholder"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit { run(results) }
            }
            .padding(14)

            Rectangle().fill(p.border).frame(height: 1)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        if results.isEmpty {
                            Text(L10n.t("palette.empty"))
                                .foregroundColor(p.textSecondary).padding(20)
                        }
                        ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                            HStack(spacing: 10) {
                                Image(systemName: item.systemImage).frame(width: 20)
                                    .foregroundColor(p.accent)
                                Text(item.title)
                                Spacer()
                                Text(item.kind).font(.caption).foregroundColor(p.textSecondary)
                            }
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(index == selection ? p.selection : Color.clear)
                            .contentShape(Rectangle())
                            .onTapGesture { selection = index; run(results) }
                            .id(item.id)
                        }
                    }
                }
                .frame(maxHeight: 340)
                .onChange(of: selection) { newValue in
                    if results.indices.contains(newValue) { proxy.scrollTo(results[newValue].id) }
                }
            }
        }
        .foregroundColor(p.text)
        .background(p.card)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(p.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .shadow(radius: 24)
        .onAppear { focused = true; query = ""; selection = 0 }
        .onChange(of: query) { _ in selection = 0 }
        .onMoveCommand { direction in
            switch direction {
            case .down: selection = min(selection + 1, max(results.count - 1, 0))
            case .up: selection = max(selection - 1, 0)
            default: break
            }
        }
        .onExitCommand { app.isPaletteVisible = false }
    }

    private func run(_ results: [Item]) {
        guard results.indices.contains(selection) else { return }
        results[selection].action()
        app.isPaletteVisible = false
    }
}
