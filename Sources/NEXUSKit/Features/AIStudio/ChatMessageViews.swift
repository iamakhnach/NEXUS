import SwiftUI
import AppKit

/// Строка сообщения: пользователь или модель. Не наблюдает хранилище целиком — перерисовывается только при изменении своего сообщения.
struct ChatMessageRow: View {
    let message: AIChatMessage
    let variant: (index: Int, count: Int)
    let isLast: Bool
    let busy: Bool
    let streaming: Bool
    let g: AIChatGlobalSettings
    let modelChoices: [AIModelRef]
    let sourceModel: String
    unowned let chat: AIChatStore
    @EnvironmentObject private var themes: ThemeStore
    @Environment(\.chatStyle) private var style
    @State private var editing = false
    @State private var editText = ""
    @State private var showReasoning: Bool?
    @State private var hovering = false
    @State private var showTech = false

    private var p: Palette { themes.palette }
    private var a: AIChatAppearance { g.appearance }

    var body: some View {
        Group { if message.role == .user { userRow } else { assistantRow } }
            .opacity(message.excluded ? 0.55 : 1)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .id(message.id)
    }

    // MARK: Общие элементы

    private var timeText: String? {
        guard g.showMessageTimes else { return nil }
        let t = message.role == .user ? (message.sentAt ?? message.createdAt) : (message.genStartedAt ?? message.createdAt)
        return g.dateFormat.format(t)
    }

    @ViewBuilder private var variantNav: some View {
        if variant.count > 1 {
            HStack(spacing: 2) {
                Button { chat.stepVariant(of: message, by: -1) } label: { Image(systemName: "chevron.left") }.buttonStyle(.clickingBorderless).textSelection(.disabled).disabled(variant.index <= 1 || busy)
                Text(verbatim: "\(variant.index)/\(variant.count)").font(.caption.monospacedDigit()).foregroundColor(p.textSecondary)
                Button { chat.stepVariant(of: message, by: 1) } label: { Image(systemName: "chevron.right") }.buttonStyle(.clickingBorderless).textSelection(.disabled).disabled(variant.index >= variant.count || busy)
            }.help(L10n.t("ai.chat.variants.help"))
        }
    }

    private func iconButton(_ system: String, _ help: String, disabled: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: system) }.buttonStyle(.clickingBorderless).textSelection(.disabled).help(help).disabled(disabled)
    }

    private var flags: some View {
        HStack(spacing: 4) {
            if message.pinned { Image(systemName: "pin.fill").foregroundColor(p.accent).help(L10n.t("ai.chat.pinned")) }
            if message.excluded { Image(systemName: "eye.slash").foregroundColor(p.textSecondary).help(L10n.t("ai.chat.excluded")) }
        }.font(.caption)
    }

    // MARK: Пользователь

    private var userRow: some View {
        HStack {
            Spacer(minLength: 80)
            VStack(alignment: .trailing, spacing: 4) {
                if editing { editor } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(message.quotes) { q in quoteChip(q) }
                        if !message.attachmentIDs.isEmpty { attachmentChips }
                        if !message.content.isEmpty {
                            Text(verbatim: message.content).font(Font(style.font(style.fontSize * CGFloat(a.userFontScale)))).lineSpacing(style.lineSpacing).textSelection(.enabled)
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, a.compact ? 6 : 9)
                    .background(a.userBubble ? p.accent.opacity(0.18) : Color.clear).clipShape(RoundedRectangle(cornerRadius: 14))
                }
                HStack(spacing: 8) {
                    flags
                    if let t = timeText { Text(verbatim: t).font(.system(size: 10.5)).foregroundColor(p.textSecondary).help(L10n.t("ai.chat.time.sent")).opacity(hovering ? 1 : 0) }
                    variantNav
                    HStack(spacing: 8) {
                        CopyButton(text: message.content)
                        iconButton("pencil", L10n.t("ai.chat.edit"), disabled: busy) { editText = message.content; editing = true }
                        Menu {
                            Button(L10n.t("ai.chat.branch")) { chat.branch(from: message.id) }.disabled(busy)
                            Button(message.pinned ? L10n.t("ai.chat.unpin") : L10n.t("ai.chat.pin")) { chat.setPinned(message.id, !message.pinned) }
                            Button(message.excluded ? L10n.t("ai.chat.include") : L10n.t("ai.chat.exclude")) { chat.setExcluded(message.id, !message.excluded) }
                            Divider()
                            Button(L10n.t("ai.chat.deleteMessage.help"), role: .destructive) { chat.deleteMessage(message.id) }.disabled(busy)
                        } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).fixedSize().help(L10n.t("ai.chat.more"))
                    }.opacity(hovering ? 1 : 0)
                }.frame(minHeight: 20)
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .trailing, spacing: 6) {
            TextEditor(text: $editText).font(.system(size: 14)).frame(minHeight: 70, maxHeight: 200).padding(4)
                .background(p.card).clipShape(RoundedRectangle(cornerRadius: 8)).overlay(RoundedRectangle(cornerRadius: 8).stroke(p.border))
            Text(L10n.t("ai.chat.edit.hint")).font(.caption).foregroundColor(p.textSecondary)
            HStack {
                Button(L10n.t("common.cancel")) { editing = false }
                Button(L10n.t("ai.chat.edit.resend")) { editing = false; chat.editAndResend(message.id, newText: editText) }
                    .buttonStyle(.clickingProminent).disabled(busy || (editText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && message.quotes.isEmpty))
            }
        }.frame(width: 460)
    }

    private func quoteChip(_ q: AIQuote) -> some View {
        Button { chat.reveal(q.messageID) } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Image(systemName: "quote.opening").font(.caption2)
                    Text(verbatim: q.text).font(.system(size: 12)).lineLimit(3).multilineTextAlignment(.leading)
                }
                if !q.comment.isEmpty { Text(verbatim: q.comment).font(.system(size: 11)).foregroundColor(p.textSecondary).lineLimit(2) }
            }
            .padding(6).frame(maxWidth: .infinity, alignment: .leading)
            .background(p.card.opacity(0.7)).clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay(alignment: .leading) { Rectangle().fill(p.accent).frame(width: 3).clipShape(RoundedRectangle(cornerRadius: 2)) }
        }.buttonStyle(.clickingPlain).textSelection(.disabled).help(L10n.t("ai.chat.quote.jump"))
    }

    @ViewBuilder private var attachmentChips: some View {
        let list = message.attachmentIDs.compactMap { id in chat.attachments.first { $0.id == id } }
        HStack(spacing: 6) {
            ForEach(list) { att in
                Label(att.name, systemImage: att.text == nil ? "paperclip.badge.ellipsis" : "paperclip").font(.caption).padding(.horizontal, 6).padding(.vertical, 3)
                    .background(p.card).clipShape(Capsule()).help(att.unsupportedReason ?? att.name)
            }
            if list.count < message.attachmentIDs.count { Label(L10n.t("ai.chat.attach.removed", message.attachmentIDs.count - list.count), systemImage: "paperclip").font(.caption).foregroundColor(p.textSecondary) }
        }
    }

    // MARK: Модель

    private var assistantRow: some View {
        VStack(alignment: .leading, spacing: a.compact ? 3 : 6) {
            HStack(spacing: 8) {
                if let m = message.model, !m.isEmpty { Text(verbatim: ChatModelName.short(m)).font(.system(size: 11, weight: .medium)).foregroundColor(p.textSecondary).help(m) }
                if message.meta?.compareGroup != nil { Text(L10n.t("ai.chat.compare.badge")).font(.caption2).padding(.horizontal, 5).padding(.vertical, 1).background(p.accent.opacity(0.2)).clipShape(Capsule()) }
                flags
                if let t = timeText { Text(verbatim: t).font(.system(size: 10.5)).foregroundColor(p.textSecondary).help(L10n.t("ai.chat.time.started")).opacity(hovering ? 1 : 0) }
                variantNav
            }
            reasoningBlock
            if message.content.isEmpty && message.status == .streaming {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text(message.reasoning.isEmpty ? L10n.t("ai.chat.waiting") : L10n.t("ai.chat.thinking")).font(.callout).foregroundColor(p.textSecondary) }
            } else if !message.content.isEmpty {
                MarkdownView(AISearchCitations.linkify(message.content, sources: message.meta?.sources ?? []), showLineNumbers: a.showLineNumbers, collapseAfter: a.collapseCodeAfterLines)
            }
            if let e = message.error {
                Label(e, systemImage: message.status == .partial ? "exclamationmark.triangle.fill" : "xmark.octagon.fill")
                    .font(.callout).foregroundColor(message.status == .partial ? p.warning : p.error).textSelection(.enabled)
            }
            if message.status == .cancelled { Label(message.status.title, systemImage: "stop.circle").font(.caption).foregroundColor(p.textSecondary) }
            if message.status == .partial && message.error == nil { Label(message.status.title, systemImage: "exclamationmark.triangle").font(.caption).foregroundColor(p.warning) }
            if let src = message.meta?.sources, !src.isEmpty { ChatSourcesView(sources: src, answer: message.content) }
            if let n = message.meta?.searchNote, message.meta?.sources.isEmpty != false { Label(n, systemImage: "magnifyingglass").font(.caption).foregroundColor(p.warning) }
            actionBar
            if showTech && message.status != .streaming { ChatTechnicalPanel(message: message, g: g) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Рассуждение показывается отдельно от ответа и только то, что модель прислала в отдельном поле. Из обычного текста оно не извлекается.
    @ViewBuilder private var reasoningBlock: some View {
        if !message.reasoning.isEmpty {
            // Раскрыто, только пока модель думает; после ответа сворачивается.
            let visible = showReasoning ?? (g.showReasoning && message.status == .streaming && message.content.isEmpty)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Button { showReasoning = !visible } label: {
                        Label(visible ? L10n.t("ai.chat.reasoning.hide") : L10n.t("ai.chat.reasoning.show"), systemImage: visible ? "chevron.down" : "chevron.right").font(.caption)
                    }.buttonStyle(.clickingPlain).textSelection(.disabled).foregroundColor(p.textSecondary)
                    // Копируется рассуждение целиком, даже когда блок свёрнут.
                    CopyButton(text: message.reasoning).font(.caption).foregroundColor(p.textSecondary).help(L10n.t("ai.chat.reasoning.copy")).opacity(hovering || visible ? 1 : 0)
                }
                if visible {
                    SelectableText(attributed: AttrCache.get("r|\(style.cacheKey)|" + message.reasoning) {
                        let ps = NSMutableParagraphStyle(); ps.lineSpacing = 2
                        return NSAttributedString(string: message.reasoning, attributes: [.font: style.font(12), .foregroundColor: style.secondary, .paragraphStyle: ps])
                    })
                        .padding(8).background(p.card.opacity(0.6)).clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    private var finishedByLength: Bool { message.stats?.finishReason == "length" }

    @ViewBuilder private var actionBar: some View {
        if message.status != .streaming {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    if !message.content.isEmpty { CopyButton(text: message.content) }
                    iconButton("quote.opening", L10n.t("ai.chat.quote.whole"), disabled: message.content.isEmpty) { chat.addQuote(message.content, from: message.id) }
                    if !message.content.isEmpty && (message.status != .complete || finishedByLength) {
                        Button { chat.continueGeneration(message.id) } label: { Label(L10n.t("ai.chat.continue"), systemImage: "forward.end").font(.caption) }.buttonStyle(.clickingBorderless).textSelection(.disabled).disabled(busy).help(L10n.t("ai.chat.continue.help"))
                    }
                    Menu {
                        Button(L10n.t("ai.chat.regenerate.same")) { chat.regenerate(message.id) }.disabled(busy)
                        if !modelChoices.isEmpty {
                            Menu(L10n.t("ai.chat.regenerate.other")) { ForEach(modelChoices, id: \.self) { r in Button(ChatModelName.short(r.model)) { chat.regenerate(message.id, model: r) } } }.disabled(busy)
                        }
                        if !message.content.isEmpty && (message.status != .complete || finishedByLength) { Button(L10n.t("ai.chat.continue")) { chat.continueGeneration(message.id) }.disabled(busy) }
                        Divider()
                        Button(message.rating == 1 ? L10n.t("ai.chat.rate.up") + " ✓" : L10n.t("ai.chat.rate.up")) { chat.setRating(message.id, message.rating == 1 ? 0 : 1) }
                        Button(message.rating == -1 ? L10n.t("ai.chat.rate.down") + " ✓" : L10n.t("ai.chat.rate.down")) { chat.setRating(message.id, message.rating == -1 ? 0 : -1) }
                        Divider()
                        Button(L10n.t("ai.chat.export.message")) { exportMessage() }.disabled(message.content.isEmpty)
                        Button(L10n.t("ai.chat.branch")) { chat.branch(from: message.id) }.disabled(busy)
                        Button(message.pinned ? L10n.t("ai.chat.unpin") : L10n.t("ai.chat.pin")) { chat.setPinned(message.id, !message.pinned) }
                        Button(message.excluded ? L10n.t("ai.chat.include") : L10n.t("ai.chat.exclude")) { chat.setExcluded(message.id, !message.excluded) }
                        Divider()
                        Button(L10n.t("ai.chat.deleteMessage.help"), role: .destructive) { chat.deleteMessage(message.id) }.disabled(busy)
                    } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).fixedSize().help(L10n.t("ai.chat.more"))
                    iconButton(showTech ? "info.circle.fill" : "info.circle", L10n.t("ai.chat.tech.title")) { showTech.toggle() }
                }.opacity(hovering || isLast || showTech ? 1 : 0)
                if let s = statsText { Text(verbatim: s).font(.system(size: 11)).foregroundColor(p.textSecondary).help(L10n.t("ai.chat.stats.help")).opacity(hovering ? 1 : 0) }
                // Обрыв по длине виден всегда: это не служебная цифра.
                if finishedByLength && !hovering { Text(L10n.t("ai.chat.finish.length")).font(.system(size: 11)).foregroundColor(p.warning) }
            }.frame(minHeight: 24)
        }
    }

    private func exportMessage() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "answer.md"
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try Data(message.content.utf8).write(to: url, options: .atomic) } catch { chat.notice = error.localizedDescription }
    }

    /// Только то, что прислал сервер: ничего не оценивается приложением.
    private var statsText: String? {
        guard let s = message.stats, message.status != .streaming else { return nil }
        var parts: [String] = []
        if s.promptTokens != nil || s.completionTokens != nil { parts.append("\(s.promptTokens.map(String.init) ?? L10n.t("ai.metric.na")) → \(s.completionTokens.map(String.init) ?? L10n.t("ai.metric.na")) \(L10n.t("ai.chat.tokens"))") }
        if let gps = s.generationPerSecond { parts.append(Fmt.decimal(gps, decimals: 1) + " " + L10n.t("ai.chat.tps")) }
        if let pp = s.promptPerSecond { parts.append(L10n.t("ai.chat.promptSpeed", Fmt.decimal(pp, decimals: 0))) }
        if let t = s.seconds { parts.append(Fmt.decimal(t, decimals: 1) + " " + L10n.t("unit.sec")) }
        if s.finishReason == "length" { parts.append(L10n.t("ai.chat.finish.length")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
