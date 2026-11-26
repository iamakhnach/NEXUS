import SwiftUI
import AppKit

// Выделяемый текст сообщений. SwiftUI `Text` не отдаёт выделенный фрагмент, поэтому блоки сообщений показываются через NSTextView:
// это даёт точное выделение, цитирование фрагмента, быстрые действия над выделенным и копирование без потери переносов.

/// Оформление отображаемого текста чата (из настроек внешнего вида и палитры темы).
public struct ChatRenderStyle: Equatable {
    public init() {}
    public var fontSize: CGFloat = 14
    var fontName = ""
    var codeFontName = ""
    var lineSpacing: CGFloat = 3
    public var scale: CGFloat = 1
    var text = NSColor.labelColor
    var secondary = NSColor.secondaryLabelColor
    var accent = NSColor.controlAccentColor
    var codeBackground = NSColor.quaternaryLabelColor
    var success = NSColor.systemGreen
    var warning = NSColor.systemOrange

    func font(_ size: CGFloat? = nil, weight: NSFont.Weight = .regular) -> NSFont {
        let s = (size ?? fontSize) * scale
        if !fontName.isEmpty, let f = NSFont(name: fontName, size: s) { return weight == .regular ? f : NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) }
        return .systemFont(ofSize: s, weight: weight)
    }
    func mono(_ size: CGFloat? = nil) -> NSFont {
        let s = (size ?? fontSize - 1.5) * scale
        if !codeFontName.isEmpty, let f = NSFont(name: codeFontName, size: s) { return f }
        return .monospacedSystemFont(ofSize: s, weight: .regular)
    }

    static func make(_ a: AIChatAppearance, palette p: Palette, scale: CGFloat = 1) -> ChatRenderStyle {
        var s = ChatRenderStyle()
        s.fontSize = CGFloat(a.fontSize); s.fontName = a.fontName; s.codeFontName = a.codeFontName; s.lineSpacing = CGFloat(a.lineSpacing); s.scale = scale
        s.text = NSColor(p.text); s.secondary = NSColor(p.textSecondary); s.accent = NSColor(p.accent); s.codeBackground = NSColor(p.border).withAlphaComponent(0.35)
        s.success = NSColor(p.success); s.warning = NSColor(p.warning)
        return s
    }
}

private struct ChatStyleKey: EnvironmentKey { static let defaultValue = ChatRenderStyle() }
extension EnvironmentValues { var chatStyle: ChatRenderStyle { get { self[ChatStyleKey.self] } set { self[ChatStyleKey.self] = newValue } } }

/// Действия над выделенным фрагментом ответа модели.
public struct ChatTextActions {
    public struct Action { public var title: String; public var run: (String) -> Void; public init(title: String, run: @escaping (String) -> Void) { self.title = title; self.run = run } }
    public var quote: ((String) -> Void)?
    public var quick: [Action] = []
    public init(quote: ((String) -> Void)? = nil, quick: [Action] = []) { self.quote = quote; self.quick = quick }
}

private struct ChatActionsKey: EnvironmentKey { static let defaultValue = ChatTextActions() }
extension EnvironmentValues { var chatTextActions: ChatTextActions { get { self[ChatActionsKey.self] } set { self[ChatActionsKey.self] = newValue } } }

private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(title: String, key: String = "", _ handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}

final class QuoteTextView: NSTextView {
    var actions = ChatTextActions()
    var wraps = true
    var sizeMemo: (stamp: Int, width: CGFloat, size: CGSize)?
    /// Дополнительные пункты меню (например, «Копировать таблицу») и копирование ячейки таблицы под курсором.
    var extraItems: [(String, () -> Void)] = []

    private func cellText(at event: NSEvent) -> String? {
        guard let lm = layoutManager, let c = textContainer else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        let pt = NSPoint(x: p.x - textContainerOrigin.x, y: p.y - textContainerOrigin.y)
        let gi = lm.glyphIndex(for: pt, in: c)
        let ci = lm.characterIndexForGlyph(at: gi)
        guard ci < (string as NSString).length, let ps = textStorage?.attribute(.paragraphStyle, at: ci, effectiveRange: nil) as? NSParagraphStyle, ps.textBlocks.first is NSTextTableBlock else { return nil }
        let para = (string as NSString).paragraphRange(for: NSRange(location: ci, length: 0))
        return (string as NSString).substring(with: para).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let m = super.menu(for: event) ?? NSMenu()
        var pre: [NSMenuItem] = []
        if let cell = cellText(at: event) { pre.append(ClosureMenuItem(title: L10n.t("ai.chat.table.copyCell")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(cell, forType: .string) }) }
        for (t, f) in extraItems { pre.append(ClosureMenuItem(title: t, f)) }
        if !pre.isEmpty { for (i, it) in pre.enumerated() { m.insertItem(it, at: i) }; m.insertItem(.separator(), at: pre.count) }
        let r = selectedRange()
        guard r.length > 0 else { return m }
        let sel = (string as NSString).substring(with: r)
        var items: [NSMenuItem] = []
        if let q = actions.quote { items.append(ClosureMenuItem(title: L10n.t("ai.chat.quote.action")) { q(sel) }) }
        for a in actions.quick { items.append(ClosureMenuItem(title: a.title) { a.run(sel) }) }
        if !items.isEmpty {
            for (i, it) in items.enumerated() { m.insertItem(it, at: i + pre.count + (pre.isEmpty ? 0 : 1)) }
            m.insertItem(.separator(), at: items.count + pre.count + (pre.isEmpty ? 0 : 1))
        }
        return m
    }

    /// Только безопасные схемы ссылок; ссылки из ответа модели не должны открывать произвольные приложения.
    override func clicked(onLink link: Any, at charIndex: Int) {
        guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)), let s = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(s) else { return }
        NSWorkspace.shared.open(url)
    }
}

struct SelectableText: NSViewRepresentable {
    var attributed: NSAttributedString
    var wraps = true
    var actions = ChatTextActions()
    var minWidth: CGFloat = 0
    var extraItems: [(String, () -> Void)] = []

    func makeNSView(context: Context) -> QuoteTextView {
        let tv = QuoteTextView(frame: .zero)
        tv.isEditable = false; tv.isSelectable = true
        tv.drawsBackground = false
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.isVerticallyResizable = false; tv.isHorizontallyResizable = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return tv
    }

    func updateNSView(_ tv: QuoteTextView, context: Context) {
        tv.actions = actions
        tv.extraItems = extraItems
        tv.wraps = wraps
        if !(tv.textStorage?.isEqual(to: attributed) ?? false) {
            let sel = tv.selectedRange()
            tv.textStorage?.setAttributedString(attributed)
            if sel.location + sel.length <= attributed.length { tv.setSelectedRange(sel) }
        }
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.heightTracksTextView = false
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView tv: QuoteTextView, context: Context) -> CGSize? {
        guard let c = tv.textContainer, let lm = tv.layoutManager else { return nil }
        // Раскладка текста дорогая, а при прокрутке размер запрашивается много раз: запоминаем размер для той же ширины и того же текста.
        let w0 = wraps ? max(proposal.width ?? 600, 20) : -1
        let stamp = attributed.length &* 31 &+ attributed.string.hashValue
        if let hit = tv.sizeMemo, hit.stamp == stamp, hit.width == w0 { return hit.size }
        let result = measure(tv, c, lm, proposal)
        if let r = result { tv.sizeMemo = (stamp, w0, r) }
        return result
    }

    private func measure(_ tv: QuoteTextView, _ c: NSTextContainer, _ lm: NSLayoutManager, _ proposal: ProposedViewSize) -> CGSize? {
        if wraps {
            let w = max(proposal.width ?? 600, 20)
            c.containerSize = NSSize(width: w, height: CGFloat.greatestFiniteMagnitude)
            lm.ensureLayout(for: c)
            return CGSize(width: w, height: ceil(lm.usedRect(for: c).height))
        }
        c.containerSize = NSSize(width: 1_000_000, height: CGFloat.greatestFiniteMagnitude)
        lm.ensureLayout(for: c)
        let u = lm.usedRect(for: c)
        return CGSize(width: max(ceil(u.width), minWidth), height: ceil(u.height))
    }
}

// MARK: - Встроенная разметка Markdown → NSAttributedString

final class AttrBox { let value: NSAttributedString; init(_ v: NSAttributedString) { value = v } }
enum AttrCache {
    static let cache: NSCache<NSString, AttrBox> = { let c = NSCache<NSString, AttrBox>(); c.countLimit = 1500; c.totalCostLimit = 40_000_000; return c }()
    static func get(_ key: String, _ make: () -> NSAttributedString) -> NSAttributedString {
        let k = key as NSString
        if let hit = cache.object(forKey: k) { return hit.value }
        let v = make()
        cache.setObject(AttrBox(v), forKey: k, cost: v.length * 8)
        return v
    }
}

extension ChatRenderStyle {
    /// Ключ кэша: всё, что влияет на вид текста.
    var cacheKey: String { "\(fontSize)|\(fontName)|\(codeFontName)|\(lineSpacing)|\(scale)|\(text.hashValue)|\(accent.hashValue)|\(secondary.hashValue)" }
}

public enum InlineMarkdown {
    public static func attributed(_ s: String, style: ChatRenderStyle, font: NSFont? = nil, color: NSColor? = nil, paragraph: Bool = true, convertMath: Bool = true) -> NSAttributedString {
        let key = "i|\(style.cacheKey)|\(font?.fontName ?? "")\(font?.pointSize ?? 0)|\(color?.hashValue ?? 0)|\(paragraph)|\(convertMath)|" + s
        return AttrCache.get(key) { build(s, style: style, font: font, color: color, paragraph: paragraph, convertMath: convertMath) }
    }

    private static func build(_ s: String, style: ChatRenderStyle, font: NSFont?, color: NSColor?, paragraph: Bool, convertMath: Bool) -> NSAttributedString {
        let base = font ?? style.font()
        let fg = color ?? style.text
        let source = convertMath ? ChatMath.convertInline(s) : s
        let parsed = (try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(source)
        let out = NSMutableAttributedString()
        for run in parsed.runs {
            let text = String(parsed[run.range].characters)
            var f = base
            var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: fg]
            if let i = run.inlinePresentationIntent {
                if i.contains(.code) { f = style.mono(base.pointSize / max(style.scale, 0.01) - 1.5); attrs[.backgroundColor] = style.codeBackground }
                if i.contains(.stronglyEmphasized) { f = NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) }
                if i.contains(.emphasized) { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
                if i.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            }
            if let link = run.link { attrs[.link] = link; attrs[.foregroundColor] = style.accent; attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            attrs[.font] = f
            out.append(NSAttributedString(string: text, attributes: attrs))
        }
        if paragraph, out.length > 0 {
            let ps = NSMutableParagraphStyle(); ps.lineSpacing = style.lineSpacing
            out.addAttribute(.paragraphStyle, value: ps, range: NSRange(location: 0, length: out.length))
        }
        return out
    }
}

// MARK: - Подсветка кода (NSAttributedString)

enum CodeHighlightNS {
    /// Те же правила, что у `CodeHighlighter`, но результат — NSAttributedString, пригодный для выделяемого текста.
    static func attributed(_ code: String, style: ChatRenderStyle) -> NSAttributedString {
        AttrCache.get("c|\(style.cacheKey)|" + code) { build(code, style: style) }
    }

    private static func build(_ code: String, style: ChatRenderStyle) -> NSAttributedString {
        let font = style.mono()
        let out = NSMutableAttributedString(string: code, attributes: [.font: font, .foregroundColor: style.text])
        let ns = code as NSString
        guard ns.length > 0, ns.length < 60_000 else { return out }
        var taken: [NSRange] = []
        func apply(_ pattern: String, _ color: NSColor, onlyKeywords: Bool = false) {
            guard let re = try? NSRegularExpression(pattern: pattern) else { return }
            re.enumerateMatches(in: code, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
                guard let m else { return }
                let r = m.range
                if taken.contains(where: { NSIntersectionRange($0, r).length > 0 }) { return }
                if onlyKeywords { guard CodeHighlighter.keywords.contains(ns.substring(with: r)) else { return } }
                out.addAttribute(.foregroundColor, value: color, range: r)
                taken.append(r)
            }
        }
        apply("/\\*[\\s\\S]*?\\*/|//[^\\n]*|(?m)^\\s*#[^\\n]*|(?<=\\s)#[^\\n]*|--[^\\n]*", style.secondary)
        apply("\"(?:\\\\.|[^\"\\\\\\n])*\"|'(?:\\\\.|[^'\\\\\\n])*'|`[^`\\n]*`", style.success)
        apply("\\b\\d+(?:\\.\\d+)?\\b", style.warning)
        apply("\\b[A-Za-z_][A-Za-z_0-9]*\\b", style.accent, onlyKeywords: true)
        return out
    }
}

// MARK: - Формулы

/// Формулы LaTeX не отрисовываются как формулы: простые выражения между $…$ переводятся в Юникод (степени, индексы, греческие буквы,
/// дроби, корни, знаки). Сложные конструкции остаются исходным текстом формулы — приложение не делает вид, что показало их верно.
public enum ChatMath {
    static let symbols: [String: String] = [
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ε", "varepsilon": "ε", "zeta": "ζ", "eta": "η", "theta": "θ", "iota": "ι", "kappa": "κ", "lambda": "λ", "mu": "μ", "nu": "ν",
        "xi": "ξ", "pi": "π", "rho": "ρ", "sigma": "σ", "tau": "τ", "upsilon": "υ", "phi": "φ", "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω", "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ",
        "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ", "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω", "times": "×", "cdot": "·", "pm": "±", "mp": "∓", "leq": "≤", "le": "≤", "geq": "≥", "ge": "≥", "neq": "≠", "ne": "≠",
        "approx": "≈", "equiv": "≡", "infty": "∞", "partial": "∂", "nabla": "∇", "sum": "∑", "prod": "∏", "int": "∫", "to": "→", "rightarrow": "→", "leftarrow": "←", "Rightarrow": "⇒", "Leftarrow": "⇐",
        "leftrightarrow": "↔", "in": "∈", "notin": "∉", "subset": "⊂", "subseteq": "⊆", "cup": "∪", "cap": "∩", "forall": "∀", "exists": "∃", "emptyset": "∅", "ldots": "…", "cdots": "⋯", "degree": "°",
        "sqrt": "√", "angle": "∠", "perp": "⊥", "parallel": "∥", "propto": "∝", "div": "÷", "ll": "≪", "gg": "≫", "land": "∧", "lor": "∨", "neg": "¬", "oplus": "⊕", "otimes": "⊗", "langle": "⟨", "rangle": "⟩",
    ]
    static let sup: [Character: Character] = ["0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹", "+": "⁺", "-": "⁻", "=": "⁼", "(": "⁽", ")": "⁾", "n": "ⁿ", "i": "ⁱ"]
    static let sub: [Character: Character] = ["0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄", "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉", "+": "₊", "-": "₋", "=": "₌", "(": "₍", ")": "₎", "a": "ₐ", "e": "ₑ", "o": "ₒ", "x": "ₓ", "i": "ᵢ", "j": "ⱼ", "n": "ₙ", "m": "ₘ", "k": "ₖ"]

    /// Заменяет `$...$` и `\(...\)` на Юникод-текст, если формула простая; иначе оставляет как есть. Вне формул ничего не меняется.
    public static func convertInline(_ s: String) -> String {
        guard s.contains("$") || s.contains("\\(") else { return s }
        var out = "", i = s.startIndex
        while i < s.endIndex {
            if s[i] == "$", s[s.index(after: i)...].first != " " {
                let from = s.index(after: i)
                if let end = s[from...].firstIndex(of: "$"), end > from, s[s.index(before: end)] != " ", !s[from..<end].contains("\n") {
                    let body = String(s[from..<end])
                    if let c = convert(body) { out += c; i = s.index(after: end); continue }
                }
            }
            out.append(s[i]); i = s.index(after: i)
        }
        return out
    }

    /// nil — формула слишком сложная для честного перевода (оставляем исходный текст).
    public static func convert(_ f: String) -> String? {
        var t = f
        // дроби и корни: \frac{a}{b} → a⁄b, \sqrt{x} → √(x)
        t = replace(t, #"\\frac\{([^{}]*)\}\{([^{}]*)\}"#) { "(\($0[1]))⁄(\($0[2]))" }
        t = replace(t, #"\\sqrt\{([^{}]*)\}"#) { "√(\($0[1]))" }
        t = replace(t, #"\^\{([^{}]*)\}"#) { mapScript($0[1], sup) ?? "^(\($0[1]))" }
        t = replace(t, #"_\{([^{}]*)\}"#) { mapScript($0[1], sub) ?? "_(\($0[1]))" }
        t = replace(t, #"\^([A-Za-z0-9+\-])"#) { mapScript($0[1], sup) ?? "^\($0[1])" }
        t = replace(t, #"_([A-Za-z0-9+\-])"#) { mapScript($0[1], sub) ?? "_\($0[1])" }
        t = replace(t, #"\\([A-Za-z]+)"#) { symbols[$0[1]] ?? "\\\($0[1])" }
        t = t.replacingOccurrences(of: "\\,", with: " ").replacingOccurrences(of: "\\ ", with: " ")
        // остались неразобранные команды или группы — перевод был бы неточным
        if t.contains("\\") || t.contains("{") || t.contains("}") { return nil }
        return t
    }

    private static func mapScript(_ s: String, _ table: [Character: Character]) -> String? {
        var out = ""
        for ch in s { guard let m = table[ch] else { return nil }; out.append(m) }
        return out
    }

    private static func replace(_ s: String, _ pattern: String, _ f: ([String]) -> String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        let ns = s as NSString
        var out = "", last = 0
        re.enumerateMatches(in: s, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let m else { return }
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += f((0..<m.numberOfRanges).map { ns.substring(with: m.range(at: $0)) })
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }
}
