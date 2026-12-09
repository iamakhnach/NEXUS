import SwiftUI

/// Список сообщений. Сравнивается по значениям (`.equatable()`): набор текста в поле ввода, проверка соединения и прочие обновления
/// хранилища не заставляют заново строить все сообщения — это главный источник лагов при прокрутке.
struct ChatMessagesList: View, Equatable {
    let vis: [AIChatMessage]
    let variants: [String: Int]
    let groups: [String: [AIChatMessage]]
    let generating: Set<String>
    let busy: Bool
    let g: AIChatGlobalSettings
    let style: ChatRenderStyle
    let choices: [AIModelRef]
    let convModel: String
    let selectedID: String?
    let scrollTarget: String?
    unowned let chat: AIChatStore
    @EnvironmentObject private var themes: ThemeStore
    @State private var followTail = true
    @State private var collapsedCompare: Set<String> = []

    static func == (a: ChatMessagesList, b: ChatMessagesList) -> Bool {
        a.vis == b.vis && a.variants == b.variants && a.groups == b.groups && a.generating == b.generating && a.busy == b.busy && a.g == b.g && a.style == b.style
            && a.choices == b.choices && a.convModel == b.convModel && a.selectedID == b.selectedID && a.scrollTarget == b.scrollTarget
    }

    private var p: Palette { themes.palette }

    var body: some View {
        let a = g.appearance
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: a.compact ? 10 : 18) { rows(a) }
                .padding(.horizontal, 24).padding(.vertical, 16)
                .frame(maxWidth: CGFloat(a.maxWidth)).frame(maxWidth: .infinity)
                .environment(\.chatStyle, style)
            }
            .onChange(of: vis.count) { _ in if g.autoScroll { proxy.scrollTo("bottom", anchor: .bottom) } }
            .onChange(of: vis.last?.content) { _ in if followTail && g.autoScroll { proxy.scrollTo("bottom", anchor: .bottom) } }
            .onAppear { scrollDown(proxy) }
            .onChange(of: selectedID) { _ in scrollDown(proxy) }
            .onChange(of: scrollTarget) { id in if let id { withAnimation { proxy.scrollTo(id, anchor: .center) }; chat.scrollTarget = nil } }
            .overlay(alignment: .bottomTrailing) {
                if !followTail {
                    Button { proxy.scrollTo("bottom", anchor: .bottom) } label: { Image(systemName: "arrow.down.circle.fill").font(.system(size: 24)) }
                        .buttonStyle(.clickingPlain).textSelection(.disabled).foregroundColor(p.accent).padding(14).help(L10n.t("ai.chat.toBottom"))
                }
            }
        }
        .overlay { if vis.isEmpty { Text(L10n.t("ai.chat.startHint")).font(.callout).foregroundColor(p.textSecondary) } }
    }


    @ViewBuilder private func rows(_ a: AIChatAppearance) -> some View {
        ForEach(vis) { m in
            if let gid = m.meta?.compareGroup, !collapsedCompare.contains(gid), let group = groups[m.id], group.count > 1 {
                ChatCompareView(group: group, activeID: m.id, busy: busy, chat: chat, onChoose: { collapsedCompare.insert(gid) }).id(m.id)
            } else {
                ChatMessageRow(message: m, variant: (variants[m.id].map { $0 / 1000 } ?? 1, variants[m.id].map { $0 % 1000 } ?? 1), isLast: m.id == vis.last?.id, busy: busy,
                               streaming: generating.contains(m.id), g: g, modelChoices: choices, sourceModel: convModel, chat: chat)
                    .environment(\.chatTextActions, actions(for: m))
            }
        }
        Color.clear.frame(height: 1).id("bottom")
            .onAppear { followTail = true }
            .onDisappear { followTail = false }
    }

    /// Переход к концу переписки после смены диалога: несколько попыток, пока блоки не измерены.
    private func scrollDown(_ proxy: ScrollViewProxy) {
        for delay in [0.0, 0.2] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { proxy.scrollTo("bottom", anchor: .bottom) } }
    }

    private func actions(for m: AIChatMessage) -> ChatTextActions {
        guard m.role == .assistant else { return ChatTextActions() }
        return ChatTextActions(quote: { chat.addQuote($0, from: m.id) },
                               quick: AIQuickAction.allCases.map { qa in ChatTextActions.Action(title: qa.title) { chat.quickAction(qa, selection: $0, from: m.id) } })
    }
}
