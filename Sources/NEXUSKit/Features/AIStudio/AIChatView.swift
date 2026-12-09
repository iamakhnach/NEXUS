import SwiftUI
import AppKit

/// Чат: слева диалоги, сверху меню модели (с сервером и endpoint), профиль и рассуждение, по центру сообщения, внизу ввод.
/// Это обычный чат с языковой моделью: без инструментов, терминала, файлов и агентных функций.
public struct AIChatView: View {
    @ObservedObject var hub: AIStudioHub
    @ObservedObject var chat: AIChatStore
    @ObservedObject var settings: AIStudioSettingsStore
    @EnvironmentObject private var themes: ThemeStore
    @State private var models: [String] = []
    @State private var modelsStatus: ModelsStatus = .idle
    @State private var renaming: String?
    @State private var renameText = ""
    @State private var deleting: String?
    @State private var showSettings = false
    @State private var showGlobal = false
    @State private var showPreview = false
    @State private var showLibrary = false
    @State private var showExport = false
    @State private var showCompare = false
    @State private var sidebarTab = 0
    @State private var showBranches = false
    @State private var searchFocus = 0
    @State private var typingModel = false
    @State private var typedModel = ""

    enum ModelsStatus: Equatable { case idle, loading, ok, failed(String) }

    public init(hub: AIStudioHub) {
        self.hub = hub
        chat = hub.chat
        settings = hub.settings
    }

    private var p: Palette { themes.palette }
    private var conv: AIConversation? { chat.selected }
    private var g: AIChatGlobalSettings { settings.settings.chat }

    public var body: some View {
        mainLayout
            .modifier(ChatDialogs(chat: chat, renaming: $renaming, renameText: $renameText, deleting: $deleting, palette: p))
            .modifier(ChatSheets(hub: hub, chat: chat, settings: settings, showSettings: $showSettings, showGlobal: $showGlobal, showLibrary: $showLibrary, showCompare: $showCompare, showExport: $showExport, showPreview: $showPreview))
            .task(id: conv?.endpointID ?? "") {
                await loadModels(); await chat.refreshCapabilities()
                while !Task.isCancelled { await chat.probeConnection(); try? await Task.sleep(nanoseconds: 30_000_000_000) }
            }
            .background(HotkeyHost(hotkeys: AIHotkeyAction.allCases.map { ($0, g.hotkey($0)) }, handler: { handleHotkey($0) }))
            .onDisappear { chat.flushDraft() }
    }

    private var mainLayout: some View {
        HStack(spacing: 0) {
            ChatSidebar(hub: hub, chat: chat, renaming: $renaming, renameText: $renameText, deleting: $deleting, onExport: { showExport = true }, onImport: { ChatImportDialog.run(chat: chat) }, tab: $sidebarTab, focusToken: searchFocus)
            Rectangle().fill(p.border).frame(width: 1)
            VStack(spacing: 0) {
                if conv != nil {
                    topBar
                    Rectangle().fill(p.border).frame(height: 1)
                    messagesArea
                    ChatInputArea(hub: hub, chat: chat, settings: settings, showPreview: $showPreview, showCompare: $showCompare)
                } else {
                    emptyState
                }
            }
            .background(p.background)
        }
        .background(p.background)
        .overlay(alignment: .bottom) { NoticeBanner(text: $chat.notice, palette: p) }
    }

    /// Действия по горячим клавишам. Возвращает true, если сочетание обработано (событие дальше не идёт).
    private func handleHotkey(_ a: AIHotkeyAction) -> Bool {
        guard NSApp.keyWindow != nil else { return false }
        switch a {
        case .send: if chat.isSearching || (conv.map { chat.isGenerating($0.id) } ?? true) { return true }; chat.sendDraft(); return true
        case .newline: return false
        case .stop: chat.stop(); return true
        case .search: sidebarTab = 1; searchFocus += 1; return true
        case .quote:
            guard let tv = NSApp.keyWindow?.firstResponder as? QuoteTextView, tv.selectedRange().length > 0, let q = tv.actions.quote else { return false }
            q((tv.string as NSString).substring(with: tv.selectedRange())); return true
        case .modelNext, .modelPrevious:
            guard let c = conv, !models.isEmpty else { return false }
            let i = models.firstIndex(of: c.model) ?? -1
            let n = a == .modelNext ? (i + 1) % models.count : (i - 1 + models.count) % models.count
            var x = c; x.model = models[n]; chat.update(x); return true
        case .newChat: newConversation(); return true
        }
    }

    private func newConversation() {
        let last = conv ?? chat.conversations.first
        let sid = last?.serverID ?? hub.serverProfiles.first?.id
        let eps = hub.endpoints(for: sid)
        let ep = last?.endpointID.flatMap { id in eps.first { $0.endpoint.id == id }?.endpoint.id } ?? eps.first?.endpoint.id
        let model = (last?.endpointID == ep ? last?.model : nil) ?? eps.first { $0.endpoint.id == ep }?.endpoint.cachedModels.first ?? ""
        chat.newConversation(serverID: sid, endpointID: ep, model: model)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 34)).foregroundColor(p.textSecondary)
            Text(L10n.t("ai.chat.empty.title")).font(.headline)
            Text(hub.endpoints().isEmpty ? L10n.t("ai.chat.empty.noEndpoints") : L10n.t("ai.chat.empty.hint")).font(.callout).foregroundColor(p.textSecondary).multilineTextAlignment(.center).frame(maxWidth: 380)
            Button { newConversation() } label: { Label(L10n.t("ai.chat.new"), systemImage: "square.and.pencil") }.buttonStyle(.clickingProminent)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Верхняя панель

    private var topBar: some View {
        let c = conv!
        _ = chat.capabilityRevision
        return HStack(spacing: 10) {
            modelMenu(c)
            statusView
            Spacer(minLength: 8)
            profileMenu(c)
            reasoningMenu(c)
            if chat.branchLeaves().count > 1 {
                Button { showBranches = true } label: { Image(systemName: "arrow.triangle.branch") }.buttonStyle(.clickingBorderless).textSelection(.disabled).help(L10n.t("ai.chat.branches.help"))
                    .popover(isPresented: $showBranches) { BranchesView(chat: chat).environmentObject(themes) }
            }
            Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }.buttonStyle(.clickingBorderless).textSelection(.disabled).help(L10n.t("ai.chat.params"))
            Menu {
                Button(L10n.t("ai.chat.preview.button")) { showPreview = true }
                Toggle(L10n.t("ai.chat.global.autoScroll"), isOn: Binding(get: { g.autoScroll }, set: { settings.settings.chat.autoScroll = $0 }))
                Button(L10n.t("ai.chat.global.help")) { showGlobal = true }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(L10n.t("ai.chat.more"))
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .alert(L10n.t("ai.chat.model.type"), isPresented: $typingModel) {
            TextField(L10n.t("ai.chat.model"), text: $typedModel)
            Button(L10n.t("common.save")) { if var n = conv { n.model = typedModel.trimmingCharacters(in: .whitespacesAndNewlines); chat.update(n) } }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        }
    }

    /// Одна кнопка вместо трёх полей: модель на виду, сервер и подключение — внутри меню.
    private func modelMenu(_ c: AIConversation) -> some View {
        let servers = hub.serverProfiles
        let eps = hub.endpoints(for: c.serverID)
        let server = servers.first { $0.id == c.serverID }?.name
        let endpoint = eps.first { $0.endpoint.id == c.endpointID }?.endpoint.name
        let title = !c.model.isEmpty ? ChatModelName.short(c.model) : (c.endpointID == nil ? L10n.t("ai.chat.pickEndpoint") : L10n.t("ai.chat.model"))
        return Menu {
            ForEach(models, id: \.self) { m in Button((m == c.model ? "✓ " : "") + ChatModelName.short(m)) { var n = c; n.model = m; chat.update(n) } }
            if models.isEmpty { Text(L10n.t("ai.chat.noModelList")) }
            Button(L10n.t("ai.chat.model.type")) { typedModel = c.model; typingModel = true }
            Button(L10n.t("ai.chat.reloadModels")) { Task { await loadModels(); await chat.refreshCapabilities(force: true) } }
            Divider()
            Menu(L10n.t("ai.chat.server") + ": " + (server ?? "—")) {
                ForEach(servers) { s in
                    Button((s.id == c.serverID ? "✓ " : "") + s.name) {
                        var n = c; n.serverID = s.id
                        let first = hub.endpoints(for: s.id).first
                        n.endpointID = first?.endpoint.id; n.model = first?.endpoint.cachedModels.first ?? ""
                        chat.update(n)
                    }
                }
            }
            Menu(L10n.t("ai.chat.endpoint") + ": " + (endpoint ?? "—")) {
                ForEach(eps) { e in
                    Button((e.endpoint.id == c.endpointID ? "✓ " : "") + e.endpoint.name) {
                        var n = c; n.endpointID = e.endpoint.id; n.model = e.endpoint.cachedModels.first ?? ""
                        chat.update(n)
                    }
                }
            }
        } label: { Text(verbatim: title).font(.system(size: 13, weight: .medium)) }
            .menuStyle(.borderlessButton).fixedSize()
            .help([c.model, server, endpoint].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"))
    }

    private func profileMenu(_ c: AIConversation) -> some View {
        let current = chat.profiles.first { $0.id == c.profileID }
        return Menu {
            Button(L10n.t("ai.chat.profile.none")) { chat.requestProfileSwitch(to: nil) }
            Divider()
            ForEach(chat.profiles) { pr in Button((pr.id == c.profileID ? "✓ " : "") + pr.name) { chat.requestProfileSwitch(to: pr.id) } }
            Divider()
            Button(L10n.t("ai.chat.library.open")) { showLibrary = true }
        } label: {
            Image(systemName: "person.crop.rectangle").foregroundColor(current == nil ? p.textSecondary : p.accent)
        }
            .menuStyle(.borderlessButton).fixedSize().help(L10n.t("ai.chat.profile.help") + "\n" + (current?.name ?? L10n.t("ai.chat.profile.none")))
    }

    /// Показываются только уровни, которые модель объявляет. Если управления рассуждением нет — пункт неактивен с пояснением.
    private func reasoningMenu(_ c: AIConversation) -> some View {
        let caps = chat.selectedCapabilities
        let cap = caps?.reasoning ?? .unsupported
        let r = chat.resolvedSettings(for: c).reasoning
        return Menu {
            if !cap.isSupported {
                Text(L10n.t("ai.chat.reasoning.unsupported"))
            } else {
                Button((c.overrides.reasoning == nil ? "✓ " : "") + L10n.t("ai.chat.reasoning.default")) { var n = c; n.overrides.reasoning = nil; chat.update(n) }
                Divider()
                ForEach(cap.levels) { l in Button((c.overrides.reasoning == l ? "✓ " : "") + ChatLevel.title(l, cap.style)) { var n = c; n.overrides.reasoning = l; chat.update(n) } }
                Divider()
                Text(cap.basis.title)
            }
        } label: {
            Image(systemName: "brain").foregroundColor(cap.isSupported ? p.text : p.textSecondary)
        }
        .menuStyle(.borderlessButton).fixedSize().help(label(r, cap) + "\n" + (cap.isSupported ? L10n.t("ai.chat.reasoning.help", cap.basis.title) : L10n.t("ai.chat.reasoning.unsupported")))
    }

    private func label(_ r: AIApplied<AIReasoningLevel?>, _ cap: AIReasoningCapability) -> String {
        guard cap.isSupported else { return L10n.t("ai.chat.reasoning.na") }
        guard let l = r.value, cap.levels.contains(l) else { return L10n.t("ai.chat.reasoning.default") }
        return ChatLevel.title(l, cap.style)
    }

    private var statusView: some View {
        let cn = chat.connection
        return Button { Task { await chat.probeConnection() } } label: {
            HStack(spacing: 5) {
                if modelsStatus == .loading { ProgressView().controlSize(.mini) } else { Circle().fill(ChatConnectionBadge.color(cn.state, p)).frame(width: 8, height: 8) }
                // Подпись нужна только когда что-то не так; иначе хватает точки.
                if cn.state == .unauthorized || cn.state == .unreachable { Text(ChatConnectionBadge.title(cn)).font(.caption).foregroundColor(p.textSecondary).lineLimit(1) }
            }
        }
        .buttonStyle(.clickingPlain).textSelection(.disabled)
        .help([ChatConnectionBadge.title(cn), cn.detail, cn.checkedAt.map { L10n.t("ai.chat.connection.last", Fmt.dateTime($0)) }, cn.modelCount.map { L10n.t("ai.chat.connection.models", $0) }, L10n.t("ai.chat.connection.check")].compactMap { $0 }.joined(separator: "\n"))
    }

    private func loadModels() async {
        guard let c = conv, let eid = c.endpointID, let ref = hub.endpoints(for: c.serverID).first(where: { $0.endpoint.id == eid }) else { models = []; modelsStatus = .idle; return }
        models = ref.endpoint.cachedModels
        modelsStatus = .loading
        switch await hub.loadModels(ref) {
        case .success(let list):
            models = list; modelsStatus = .ok
            if var n = conv, n.model.isEmpty, let first = list.first { n.model = first; chat.update(n) }
        case .failure(let e): modelsStatus = .failed(e.errorDescription ?? "")
        }
    }

    // MARK: Сообщения

    private var messagesArea: some View {
        let t = chat.tree
        let vis = t.path(to: conv?.activeLeafID)
        var variants: [String: Int] = [:], groups: [String: [AIChatMessage]] = [:]
        for m in vis {
            let v = t.variantPosition(of: m); variants[m.id] = v.index * 1000 + v.count
            if m.meta?.compareGroup != nil { groups[m.id] = chat.compareGroup(of: m) }
        }
        let choices = models.map { AIModelRef(serverID: conv?.serverID, endpointID: conv?.endpointID ?? "", model: $0) }
        return ChatMessagesList(vis: vis, variants: variants, groups: groups, generating: Set(chat.generatingMessages.keys), busy: conv.map { chat.isGenerating($0.id) } ?? false, g: g,
                                style: ChatRenderStyle.make(g.appearance, palette: p), choices: choices, convModel: conv?.model ?? "", selectedID: chat.selectedID, scrollTarget: chat.scrollTarget, chat: chat)
            .equatable()
    }
}

enum ChatModelName {
    /// Имя модели без каталогов и расширения: полный путь показывается только в подсказке.
    static func short(_ model: String) -> String {
        var name = model.split(separator: "/").last.map(String.init) ?? model
        if name.lowercased().hasSuffix(".gguf") { name.removeLast(5) }
        return name
    }
}

enum ChatLevel {
    /// Для модели, где рассуждение только включается и выключается, уровни называются «Включено/Выключено».
    static func title(_ l: AIReasoningLevel, _ style: AIReasoningStyle) -> String {
        if style == .enableThinking { return l == .off ? L10n.t("ai.chat.reasoning.off") : L10n.t("ai.chat.reasoning.on") }
        return l.title
    }
}

/// Диалоги подтверждения и переименования чата.
private struct ChatDialogs: ViewModifier {
    @ObservedObject var chat: AIChatStore
    @Binding var renaming: String?
    @Binding var renameText: String
    @Binding var deleting: String?
    let palette: Palette

    func body(content: Content) -> some View {
        content
            .alert(L10n.t("ai.chat.rename"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField(L10n.t("ai.chat.title"), text: $renameText)
                Button(L10n.t("common.save")) { if let id = renaming { chat.rename(id, to: renameText) }; renaming = nil }
                Button(L10n.t("common.cancel"), role: .cancel) { renaming = nil }
            }
            .confirmationDialog(L10n.t("ai.chat.deleteConfirm"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                Button(L10n.t("ai.chat.delete"), role: .destructive) { if let id = deleting { chat.delete(id) }; deleting = nil }
                Button(L10n.t("common.cancel"), role: .cancel) { deleting = nil }
            } message: { Text(L10n.t("ai.chat.deleteMessage")) }
            .confirmationDialog(L10n.t("ai.chat.profileSwitch.title"), isPresented: Binding(get: { chat.pendingProfileSwitch != nil }, set: { if !$0 { chat.resolveProfileSwitch(keep: nil) } }), titleVisibility: .visible) {
                Button(L10n.t("ai.chat.profileSwitch.keep")) { chat.resolveProfileSwitch(keep: true) }
                Button(L10n.t("ai.chat.profileSwitch.drop")) { chat.resolveProfileSwitch(keep: false) }
                Button(L10n.t("common.cancel"), role: .cancel) { chat.resolveProfileSwitch(keep: nil) }
            } message: { Text(L10n.t("ai.chat.profileSwitch.message", chat.pendingProfileSwitch?.lost.map(\.title).joined(separator: ", ") ?? "")) }
    }
}

/// Все окна-листы чата.
private struct ChatSheets: ViewModifier {
    @ObservedObject var hub: AIStudioHub
    @ObservedObject var chat: AIChatStore
    @ObservedObject var settings: AIStudioSettingsStore
    @Binding var showSettings: Bool
    @Binding var showGlobal: Bool
    @Binding var showLibrary: Bool
    @Binding var showCompare: Bool
    @Binding var showExport: Bool
    @Binding var showPreview: Bool
    @EnvironmentObject private var themes: ThemeStore

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { chat.confirmation != nil }, set: { if !$0 { chat.cancelPending() } })) {
                if let c = chat.confirmation { SendConfirmationSheet(chat: chat, confirmation: c).environmentObject(themes) }
            }
            .sheet(isPresented: Binding(get: { chat.searchConfirmation != nil }, set: { if !$0 { chat.cancelSearchConfirmation() } })) {
                if let c = chat.searchConfirmation { SearchConfirmationSheet(chat: chat, confirmation: c).environmentObject(themes) }
            }
            .sheet(isPresented: $showSettings) { ChatSettingsSheet(hub: hub, chat: chat, settings: settings, openLibrary: { showSettings = false; showLibrary = true }).environmentObject(themes) }
            .sheet(isPresented: $showGlobal) { ChatGlobalSettingsView(hub: hub, chat: chat, settings: settings).environmentObject(themes) }
            .sheet(isPresented: $showLibrary) { ChatLibrarySheet(chat: chat, settings: settings).environmentObject(themes) }
            .sheet(isPresented: $showCompare) { CompareSheet(hub: hub, chat: chat).environmentObject(themes) }
            .sheet(isPresented: $showExport) { ChatExportSheet(chat: chat).environmentObject(themes) }
            .sheet(isPresented: $showPreview) { RequestPreviewSheet(chat: chat).environmentObject(themes) }
    }
}
