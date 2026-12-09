import SwiftUI

/// Список диалогов слева. Поиск по названиям и тексту сообщений; расширенный поиск и избранное — в `ChatSearchPanel`.
struct ChatSidebar: View {
    @ObservedObject var hub: AIStudioHub
    @ObservedObject var chat: AIChatStore
    @Binding var renaming: String?
    @Binding var renameText: String
    @Binding var deleting: String?
    var onExport: () -> Void = {}
    var onImport: () -> Void = {}
    @EnvironmentObject private var themes: ThemeStore
    @Binding var tab: Int
    var focusToken: Int = 0
    @FocusState private var findFocused: Bool
    @State private var filter = AIChatSearchFilter()
    @State private var useFrom = false
    @State private var useTo = false
    @State private var from = Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    @State private var to = Date()
    @State private var hits: [AIChatSearchHit] = []

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                Text(L10n.t("ai.chat.side.dialogs")).tag(0); Text(L10n.t("ai.chat.side.find")).tag(1); Text(L10n.t("ai.chat.side.favorites")).tag(2)
            }.pickerStyle(.segmented).labelsHidden().controlSize(.small).padding(.horizontal, 8).padding(.top, 8)
            if tab == 0 { dialogs } else if tab == 1 { findPanel } else { favoritesPanel }
        }
        .frame(width: 262)
        .background(p.backgroundSecondary)
        .onChange(of: focusToken) { _ in DispatchQueue.main.async { findFocused = true } }
    }

    private var dialogs: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundColor(p.textSecondary).font(.system(size: 11))
                    TextField(L10n.t("ai.chat.search"), text: $chat.searchText).textFieldStyle(.plain).font(.callout)
                    if !chat.searchText.isEmpty { Button { chat.searchText = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.clickingPlain).textSelection(.disabled).foregroundColor(p.textSecondary) }
                }
                .padding(.horizontal, 8).padding(.vertical, 5).background(p.card).clipShape(RoundedRectangle(cornerRadius: 7))
                Button { newConversation() } label: { Image(systemName: "square.and.pencil") }.buttonStyle(.clickingBorderless).textSelection(.disabled).help(L10n.t("ai.chat.new"))
                Menu {
                    Button(L10n.t("ai.chat.export.button"), action: onExport).disabled(chat.selected == nil)
                    Button(L10n.t("ai.chat.import.button"), action: onImport)
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
            }
            .padding(10)
            if let e = chat.storageError { Text(e).font(.caption).foregroundColor(p.error).padding(.horizontal, 10) }
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(chat.conversations) { c in row(c) }
                    if chat.conversations.isEmpty {
                        Text(chat.searchText.isEmpty ? L10n.t("ai.chat.noConversations") : L10n.t("ai.chat.nothingFound")).font(.caption).foregroundColor(p.textSecondary).padding(16)
                    }
                }.padding(.horizontal, 6)
            }
        }
    }

    // MARK: Поиск по сообщениям

    private var findPanel: some View {
        VStack(spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").foregroundColor(p.textSecondary).font(.system(size: 11))
                TextField(L10n.t("ai.chat.find.field"), text: $filter.text).textFieldStyle(.plain).font(.callout).focused($findFocused).onSubmit { runFind() }
            }.padding(.horizontal, 8).padding(.vertical, 5).background(p.card).clipShape(RoundedRectangle(cornerRadius: 7))
            DisclosureGroup(L10n.t("ai.chat.find.filters")) {
                VStack(alignment: .leading, spacing: 6) {
                    Picker(L10n.t("ai.chat.confirm.model"), selection: $filter.model) { Text(L10n.t("ai.chat.find.any")).tag(String?.none); ForEach(chat.knownModels(), id: \.self) { Text($0).tag(Optional($0)) } }
                    Picker(L10n.t("ai.chat.find.status"), selection: $filter.status) {
                        Text(L10n.t("ai.chat.find.any")).tag(AIChatMessageStatus?.none)
                        ForEach([AIChatMessageStatus.complete, .partial, .failed, .cancelled], id: \.self) { Text($0.title).tag(Optional($0)) }
                    }
                    Toggle(L10n.t("ai.chat.find.from"), isOn: $useFrom).toggleStyle(.checkbox)
                    if useFrom { DatePicker("", selection: $from, displayedComponents: .date).labelsHidden() }
                    Toggle(L10n.t("ai.chat.find.to"), isOn: $useTo).toggleStyle(.checkbox)
                    if useTo { DatePicker("", selection: $to, displayedComponents: .date).labelsHidden() }
                    Toggle(L10n.t("ai.chat.find.pinned"), isOn: $filter.pinnedOnly).toggleStyle(.checkbox)
                }.font(.caption).padding(.top, 4)
            }.font(.caption)
            Button(L10n.t("ai.chat.find.run")) { runFind() }.frame(maxWidth: .infinity)
            hitsList(hits, empty: L10n.t("ai.chat.find.empty"))
        }.padding(10)
    }

    private func runFind() {
        var f = filter
        f.from = useFrom ? Calendar.current.startOfDay(for: from) : nil
        f.to = useTo ? (Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: to)) ?? to) : nil
        hits = chat.findMessages(f)
    }

    private var favoritesPanel: some View {
        VStack(spacing: 6) {
            hitsList(chat.favorites(), empty: L10n.t("ai.chat.favorites.empty"), unpin: true).padding(10)
        }
    }

    private func hitsList(_ list: [AIChatSearchHit], empty: String, unpin: Bool = false) -> some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                if list.isEmpty { Text(empty).font(.caption).foregroundColor(p.textSecondary).padding(12) }
                ForEach(list) { h in
                    Button { chat.reveal(h.message.id) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                Image(systemName: h.message.role == .user ? "person" : "cpu").font(.system(size: 9)).foregroundColor(p.textSecondary)
                                Text(verbatim: h.conversationTitle).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                                Spacer()
                                if unpin { Button { chat.setPinned(h.message.id, false); hits = hits } label: { Image(systemName: "pin.slash") }.buttonStyle(.clickingBorderless).textSelection(.disabled) }
                            }
                            Text(verbatim: h.snippet).font(.system(size: 11)).foregroundColor(p.textSecondary).lineLimit(3).multilineTextAlignment(.leading)
                            Text(verbatim: [h.message.model.map(ChatModelName.short), Fmt.dateTime(h.message.createdAt)].compactMap { $0 }.joined(separator: " · ")).font(.system(size: 9.5)).foregroundColor(p.textSecondary)
                        }
                        .padding(7).frame(maxWidth: .infinity, alignment: .leading).background(p.card.opacity(0.7)).clipShape(RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
                    }.buttonStyle(.clickingPlain).textSelection(.disabled)
                }
            }
        }
    }

    private func row(_ c: AIConversation) -> some View {
        let selected = chat.selectedID == c.id
        return Button { chat.selectedID = c.id } label: {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: chat.displayTitle(c)).font(.system(size: 13, weight: selected ? .semibold : .regular)).lineLimit(1)
                    Text(verbatim: ChatModelName.short(c.model)).font(.system(size: 10.5)).foregroundColor(p.textSecondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if chat.isGenerating(c.id) { ProgressView().controlSize(.mini) }
            }
            .padding(.horizontal, 8).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? p.selection : Color.clear).clipShape(RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
        }
        .buttonStyle(.clickingPlain).textSelection(.disabled)
        .help([c.model, Fmt.dateTime(c.updatedAt)].filter { !$0.isEmpty }.joined(separator: "\n"))
        .contextMenu {
            Button(L10n.t("ai.chat.rename")) { renameText = chat.displayTitle(c); renaming = c.id }
            CopyMenuItem(title: L10n.t("copy.chatTitle"), value: chat.displayTitle(c))
            Button(L10n.t("ai.chat.export.button")) { chat.selectedID = c.id; onExport() }
            Button(L10n.t("ai.chat.delete"), role: .destructive) { deleting = c.id }
        }
    }

    private func newConversation() {
        let last = chat.selected ?? chat.conversations.first
        let sid = last?.serverID ?? hub.serverProfiles.first?.id
        let eps = hub.endpoints(for: sid)
        let ep = last?.endpointID.flatMap { id in eps.first { $0.endpoint.id == id }?.endpoint.id } ?? eps.first?.endpoint.id
        let model = (last?.endpointID == ep ? last?.model : nil) ?? eps.first { $0.endpoint.id == ep }?.endpoint.cachedModels.first ?? ""
        chat.newConversation(serverID: sid, endpointID: ep, model: model)
    }
}
