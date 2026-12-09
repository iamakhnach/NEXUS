import SwiftUI
import AppKit

public enum MarkdownAlign: Equatable, Sendable { case left, center, right }

/// Блоки Markdown, которые показывает чат: заголовки, абзацы, списки, цитаты, таблицы (как текст), код, разделители.
public enum MarkdownBlock: Equatable {
    case heading(Int, String)
    case paragraph(String)
    case list([(marker: String, text: String)])
    case quote(String)
    case code(language: String, text: String)
    case rule
    case table([[String]], [MarkdownAlign])

    public static func == (a: MarkdownBlock, b: MarkdownBlock) -> Bool {
        switch (a, b) {
        case (.heading(let l, let t), .heading(let l2, let t2)): return l == l2 && t == t2
        case (.paragraph(let t), .paragraph(let t2)): return t == t2
        case (.list(let x), .list(let y)): return x.count == y.count && zip(x, y).allSatisfy { $0.marker == $1.marker && $0.text == $1.text }
        case (.quote(let t), .quote(let t2)): return t == t2
        case (.code(let l, let t), .code(let l2, let t2)): return l == l2 && t == t2
        case (.rule, .rule): return true
        case (.table(let x, let a), .table(let y, let b)): return x == y && a == b
        default: return false
        }
    }
}

public enum MarkdownParser {
    private final class Box { let blocks: [MarkdownBlock]; init(_ b: [MarkdownBlock]) { blocks = b } }
    private static let cache: NSCache<NSString, Box> = { let c = NSCache<NSString, Box>(); c.countLimit = 300; return c }()

    /// Разбор с кэшем: готовые сообщения не разбираются заново при каждой перерисовке (прокрутка, смена размера окна).
    /// Во время потока текст меняется, и кэш не мешает; слишком длинный текст в кэш не кладётся.
    public static func cached(_ text: String) -> [MarkdownBlock] {
        let key = text as NSString
        if let hit = cache.object(forKey: key) { return hit.blocks }
        let blocks = parse(text)
        if text.utf8.count < 200_000 { cache.setObject(Box(blocks), forKey: key) }
        return blocks
    }

    /// Разбор по блокам. Незакрытый блок кода (ответ ещё приходит) показывается как код — без «мерцания» разметки при потоковой генерации.
    public static func parse(_ text: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var i = 0
        var para: [String] = []
        func flushPara() { if !para.isEmpty { blocks.append(.paragraph(para.joined(separator: "\n"))); para = [] } }
        while i < lines.count {
            let line = lines[i]
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") || t.hasPrefix("~~~") {
                flushPara()
                let fence = String(t.prefix(3))
                let lang = t.dropFirst(3).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) { code.append(lines[i]); i += 1 }
                blocks.append(.code(language: lang.lowercased(), text: code.joined(separator: "\n")))
                i += 1; continue
            }
            if t.isEmpty { flushPara(); i += 1; continue }
            if let h = heading(t) { flushPara(); blocks.append(.heading(h.0, h.1)); i += 1; continue }
            if t.count >= 3, t.allSatisfy({ "-*_".contains($0) }), Set(t).count == 1 { flushPara(); blocks.append(.rule); i += 1; continue }
            if t.hasPrefix(">") {
                flushPara()
                var q: [String] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    q.append(String(lines[i].trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .init(charactersIn: " ")))
                    i += 1
                }
                blocks.append(.quote(q.joined(separator: "\n"))); continue
            }
            if listItem(line) != nil {
                flushPara()
                var items: [(String, String)] = []
                while i < lines.count, let it = listItem(lines[i]) {
                    var text = it.1
                    i += 1
                    // Продолжение пункта: строки с отступом без маркера.
                    while i < lines.count, listItem(lines[i]) == nil, lines[i].hasPrefix("  "), !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                        text += "\n" + lines[i].trimmingCharacters(in: .whitespaces); i += 1
                    }
                    items.append((it.0, text))
                }
                blocks.append(.list(items.map { (marker: $0.0, text: $0.1) })); continue
            }
            if t.hasPrefix("|"), i + 1 < lines.count, isTableSeparator(lines[i + 1]) {
                flushPara()
                var rows: [[String]] = [cells(t)]
                let aligns = alignments(lines[i + 1], count: rows[0].count)
                i += 2
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("|") { rows.append(cells(lines[i])); i += 1 }
                blocks.append(.table(rows, aligns)); continue
            }
            para.append(line)
            i += 1
        }
        flushPara()
        return blocks
    }

    private static func heading(_ t: String) -> (Int, String)? {
        let hashes = t.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count), t.dropFirst(hashes.count).first == " " else { return nil }
        return (hashes.count, t.dropFirst(hashes.count).trimmingCharacters(in: .whitespaces))
    }

    private static func listItem(_ line: String) -> (String, String)? {
        let t = line.drop { $0 == " " }
        if line.count - t.count > 6 { return nil }
        for m in ["- ", "* ", "+ "] where t.hasPrefix(m) { return ("•", String(t.dropFirst(2))) }
        let digits = t.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count <= 3, t.dropFirst(digits.count).hasPrefix(". ") || t.dropFirst(digits.count).hasPrefix(") ") {
            return ("\(digits).", String(t.dropFirst(digits.count + 2)))
        }
        return nil
    }

    private static func isTableSeparator(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        return t.hasPrefix("|") && t.contains("-") && t.allSatisfy { "|-: ".contains($0) }
    }

    private static func alignments(_ sep: String, count: Int) -> [MarkdownAlign] {
        var out = cells(sep).map { c -> MarkdownAlign in
            let t = c.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix(":"), t.hasSuffix(":"), t.count > 1 { return .center }
            if t.hasSuffix(":") { return .right }
            return .left
        }
        while out.count < count { out.append(.left) }
        return Array(out.prefix(count))
    }

    private static func cells(_ s: String) -> [String] {
        var parts = s.trimmingCharacters(in: .whitespaces).split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.first == "" { parts.removeFirst() }
        if parts.last == "" { parts.removeLast() }
        return parts
    }
}

/// Лёгкая подсветка кода без внешних зависимостей: комментарии, строки, числа и ключевые слова популярных языков.
public enum CodeHighlighter {
    static let keywords: Set<String> = [
        "func", "let", "var", "if", "else", "for", "while", "return", "class", "struct", "enum", "import", "guard", "switch", "case", "break", "continue", "in", "do", "try", "catch", "throw", "async", "await", "public", "private", "static", "final", "protocol", "extension", "self", "nil", "true", "false", "null", "None", "True", "False",
        "def", "lambda", "from", "as", "with", "pass", "yield", "raise", "except", "finally", "not", "and", "or", "is", "global", "elif", "del", "assert",
        "function", "const", "new", "this", "typeof", "export", "default", "interface", "type", "extends", "implements", "package", "void", "int", "float", "double", "char", "bool", "string", "fn", "mut", "impl", "trait", "use", "mod", "pub", "match", "go", "defer", "chan", "map", "range", "select",
        "SELECT", "FROM", "WHERE", "INSERT", "UPDATE", "DELETE", "JOIN", "GROUP", "ORDER", "BY", "LIMIT", "CREATE", "TABLE", "INTO", "VALUES",
        "echo", "fi", "then", "done", "esac", "sudo",
    ]

    public static func highlight(_ code: String, palette: Palette) -> AttributedString {
        var out = AttributedString(code)
        out.foregroundColor = palette.text
        let ns = code as NSString
        guard ns.length > 0, ns.length < 60_000 else { return out }
        func apply(_ pattern: String, _ color: Color, options: NSRegularExpression.Options = [], group: Int = 0, skip: inout [NSRange]) {
            guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return }
            re.enumerateMatches(in: code, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
                guard let m else { return }
                let r = m.range(at: group)
                if r.location == NSNotFound || skip.contains(where: { NSIntersectionRange($0, r).length > 0 }) { return }
                if let sr = Range(r, in: out) { out[sr].foregroundColor = color }
                skip.append(r)
            }
        }
        var taken: [NSRange] = []
        apply("/\\*[\\s\\S]*?\\*/|//[^\\n]*|(?m)^\\s*#[^\\n]*|(?<=\\s)#[^\\n]*|--[^\\n]*", palette.textSecondary, skip: &taken)
        apply("\"(?:\\\\.|[^\"\\\\\\n])*\"|'(?:\\\\.|[^'\\\\\\n])*'|`[^`\\n]*`", palette.success, skip: &taken)
        apply("\\b\\d+(?:\\.\\d+)?\\b", palette.warning, skip: &taken)
        var kwSkip = keywordSkip(taken, ns, code)
        apply("\\b[A-Za-z_][A-Za-z_0-9]*\\b", palette.accent, group: 0, skip: &kwSkip)
        return out
    }

    /// Только ключевые слова: остальные слова пропускаются, подсвечиваются слова из списка.
    private static func keywordSkip(_ taken: [NSRange], _ ns: NSString, _ code: String) -> [NSRange] {
        var skip = taken
        guard let re = try? NSRegularExpression(pattern: "\\b[A-Za-z_][A-Za-z_0-9]*\\b") else { return skip }
        re.enumerateMatches(in: code, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let m else { return }
            if !keywords.contains(ns.substring(with: m.range)) { skip.append(m.range) }
        }
        return skip
    }
}

/// Определение языка блока кода без подсказки в ограждении. Эвристика по характерным признакам; при сомнении язык не называется.
public enum CodeLanguageDetector {
    public static func guess(_ code: String) -> String? {
        let t = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let lower = t.lowercased()
        let first = t.split(separator: "\n").first.map(String.init) ?? t
        if first.hasPrefix("#!") { return first.contains("python") ? "python" : first.contains("node") ? "javascript" : "bash" }
        if (t.hasPrefix("{") && t.hasSuffix("}") || t.hasPrefix("[") && t.hasSuffix("]")), (try? JSONSerialization.jsonObject(with: Data(t.utf8))) != nil { return "json" }
        if lower.hasPrefix("<!doctype html") || lower.hasPrefix("<html") || lower.contains("</div>") || lower.contains("</p>") { return "html" }
        if lower.hasPrefix("<?xml") { return "xml" }
        if t.contains("package main") || t.contains("func main()") && t.contains("fmt.") { return "go" }
        if t.contains("#include <") || t.contains("std::") { return "cpp" }
        if t.contains("fn main()") || t.contains("let mut ") || t.contains("impl ") && t.contains("->") { return "rust" }
        if t.contains("import SwiftUI") || t.contains("import Foundation") || t.contains("guard let ") || (t.contains("func ") && t.contains("let ") && t.contains("->")) { return "swift" }
        if t.contains("def ") && t.contains(":") && !t.contains("{") || t.contains("import numpy") || t.range(of: #"\bprint\s*\("#, options: .regularExpression) != nil && !t.contains(";") && !t.contains("{") { return "python" }
        if t.contains("console.log") || t.contains("=> {") || t.contains("const ") && t.contains(";") || t.contains("function ") && t.contains("{") { return "javascript" }
        if lower.hasPrefix("select ") || lower.hasPrefix("insert into ") || lower.hasPrefix("create table ") || lower.hasPrefix("update ") && lower.contains(" set ") { return "sql" }
        if t.hasPrefix("$ ") || t.contains("\nsudo ") || t.hasPrefix("sudo ") || t.hasPrefix("apt ") || t.hasPrefix("brew ") || t.hasPrefix("cd ") || t.hasPrefix("ls ") || t.hasPrefix("echo ") { return "bash" }
        if t.contains("public static void main") || t.contains("System.out.println") { return "java" }
        return nil
    }
}

/// Markdown сообщения чата. Текст выделяется и копируется, из выделенного фрагмента можно сделать цитату; блоки кода — с подсветкой,
/// номерами строк, свёртыванием и копированием; таблицы — с выравниванием, прокруткой и копированием таблицы или ячейки.
public struct MarkdownView: View {
    let text: String
    var showLineNumbers = true
    var collapseAfter = 40
    @Environment(\.chatStyle) private var style
    @Environment(\.chatTextActions) private var actions

    public init(_ text: String, showLineNumbers: Bool = true, collapseAfter: Int = 40) { self.text = text; self.showLineNumbers = showLineNumbers; self.collapseAfter = collapseAfter }

    public var body: some View {
        let blocks = MarkdownParser.cached(text)
        VStack(alignment: .leading, spacing: 8 * style.scale) {
            ForEach(Array(MarkdownSegment.group(blocks).enumerated()), id: \.offset) { _, seg in
                switch seg {
                case .text(let bs): MarkdownTextSegment(blocks: bs)
                case .other(let b): MarkdownBlockView(block: b, showLineNumbers: showLineNumbers, collapseAfter: collapseAfter)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Подряд идущие текстовые блоки (абзацы, заголовки, списки, цитаты) рисуются одним выделяемым полем: меньше представлений — быстрее прокрутка,
/// а выделение работает через границы абзацев.
enum MarkdownSegment {
    case text([MarkdownBlock])
    case other(MarkdownBlock)

    static func group(_ blocks: [MarkdownBlock]) -> [MarkdownSegment] {
        var out: [MarkdownSegment] = [], cur: [MarkdownBlock] = []
        func flush() { if !cur.isEmpty { out.append(.text(cur)); cur = [] } }
        for b in blocks {
            switch b {
            case .heading, .paragraph, .list, .quote: cur.append(b)
            default: flush(); out.append(.other(b))
            }
        }
        flush()
        return out
    }
}

struct MarkdownTextSegment: View {
    let blocks: [MarkdownBlock]
    @Environment(\.chatStyle) private var style
    @Environment(\.chatTextActions) private var actions

    var body: some View {
        SelectableText(attributed: AttrCache.get("seg|\(style.cacheKey)|" + blocks.map { "\($0)" }.joined(separator: "\u{1}")) { build() }, actions: actions)
    }

    private func para(spacing: CGFloat, before: CGFloat = 0) -> NSMutableParagraphStyle {
        let ps = NSMutableParagraphStyle(); ps.lineSpacing = style.lineSpacing; ps.paragraphSpacing = spacing; ps.paragraphSpacingBefore = before
        return ps
    }

    private func build() -> NSAttributedString {
        let out = NSMutableAttributedString()
        let gap = 8 * style.scale
        for (i, b) in blocks.enumerated() {
            let last = i == blocks.count - 1
            let piece = NSMutableAttributedString()
            switch b {
            case .heading(let l, let t):
                piece.append(InlineMarkdown.attributed(t, style: style, font: style.font([1.6, 1.4, 1.2, 1.1, 1.0, 0.95][min(l, 6) - 1] * style.fontSize, weight: .semibold), paragraph: false))
                piece.addAttribute(.paragraphStyle, value: para(spacing: gap, before: l <= 2 && i > 0 ? 4 : 0), range: NSRange(location: 0, length: piece.length))
            case .paragraph(let t):
                piece.append(InlineMarkdown.attributed(t, style: style, paragraph: false))
                piece.addAttribute(.paragraphStyle, value: para(spacing: gap), range: NSRange(location: 0, length: piece.length))
            case .quote(let t):
                let ps = para(spacing: gap); ps.firstLineHeadIndent = 0; ps.headIndent = 14
                piece.append(NSAttributedString(string: "▎ ", attributes: [.font: style.font(), .foregroundColor: style.accent]))
                piece.append(InlineMarkdown.attributed(t, style: style, color: style.secondary, paragraph: false))
                piece.addAttribute(.paragraphStyle, value: ps, range: NSRange(location: 0, length: piece.length))
            case .list(let items):
                for (k, it) in items.enumerated() {
                    let ps = para(spacing: k == items.count - 1 ? gap : 3)
                    ps.tabStops = [NSTextTab(textAlignment: .left, location: 24)]; ps.defaultTabInterval = 24; ps.headIndent = 24
                    let item = NSMutableAttributedString(string: it.marker + "\t", attributes: [.font: style.font(), .foregroundColor: style.secondary])
                    item.append(InlineMarkdown.attributed(it.text, style: style, paragraph: false))
                    if k < items.count - 1 { item.append(NSAttributedString(string: "\n")) }
                    item.addAttribute(.paragraphStyle, value: ps, range: NSRange(location: 0, length: item.length))
                    piece.append(item)
                }
            default: break
            }
            out.append(piece)
            if !last { out.append(NSAttributedString(string: "\n", attributes: [.font: style.font()])) }
        }
        return out
    }
}

struct MarkdownBlockView: View {
    let block: MarkdownBlock
    let showLineNumbers: Bool
    let collapseAfter: Int
    @Environment(\.chatStyle) private var style
    @Environment(\.chatTextActions) private var actions
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        switch block {
        case .heading(let l, let t):
            SelectableText(attributed: InlineMarkdown.attributed(t, style: style, font: style.font([1.6, 1.4, 1.2, 1.1, 1.0, 0.95][min(l, 6) - 1] * style.fontSize, weight: .semibold)), actions: actions).padding(.top, l <= 2 ? 4 : 0)
        case .paragraph(let t):
            SelectableText(attributed: InlineMarkdown.attributed(t, style: style), actions: actions)
        case .list(let items):
            SelectableText(attributed: listText(items), actions: actions)
        case .quote(let t):
            HStack(spacing: 8) {
                Rectangle().fill(p.accent.opacity(0.6)).frame(width: 3)
                SelectableText(attributed: InlineMarkdown.attributed(t, style: style, color: style.secondary), actions: actions)
            }.fixedSize(horizontal: false, vertical: true)
        case .rule:
            Divider()
        case .table(let rows, let aligns):
            ChatTableView(rows: rows, aligns: aligns, palette: p)
        case .code(let lang, let code):
            ChatCodeBlock(language: lang, code: code, showLineNumbers: showLineNumbers, collapseAfter: collapseAfter, palette: p)
        }
    }

    private func listText(_ items: [(marker: String, text: String)]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for (i, it) in items.enumerated() {
            let ps = NSMutableParagraphStyle()
            ps.lineSpacing = style.lineSpacing; ps.paragraphSpacing = 3
            ps.tabStops = [NSTextTab(textAlignment: .left, location: 24)]; ps.defaultTabInterval = 24
            ps.firstLineHeadIndent = 0; ps.headIndent = 24
            let marker = NSAttributedString(string: it.marker + "\t", attributes: [.font: style.font(), .foregroundColor: style.secondary, .paragraphStyle: ps])
            let body = NSMutableAttributedString(attributedString: InlineMarkdown.attributed(it.text, style: style, paragraph: false))
            body.addAttribute(.paragraphStyle, value: ps, range: NSRange(location: 0, length: body.length))
            out.append(marker); out.append(body)
            if i < items.count - 1 { out.append(NSAttributedString(string: "\n", attributes: [.font: style.font(), .paragraphStyle: ps])) }
        }
        return out
    }
}

struct ChatCodeBlock: View {
    let language: String
    let code: String
    let showLineNumbers: Bool
    let collapseAfter: Int
    let palette: Palette
    @Environment(\.chatStyle) private var style
    @Environment(\.chatTextActions) private var actions
    @State private var expanded = false

    private var lines: [Substring] { code.split(separator: "\n", omittingEmptySubsequences: false) }
    private var detected: String? { language.isEmpty ? CodeLanguageDetector.guess(code) : nil }

    var body: some View {
        let total = lines.count
        let collapsible = collapseAfter > 0 && total > collapseAfter
        let shown = collapsible && !expanded ? lines.prefix(collapseAfter).joined(separator: "\n") : code
        let count = collapsible && !expanded ? collapseAfter : total
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? (detected.map { $0 + " " + L10n.t("ai.chat.code.auto") } ?? L10n.t("ai.chat.code")) : language).font(.caption).foregroundColor(palette.textSecondary)
                Text(L10n.t("ai.chat.code.lines", total)).font(.caption2).foregroundColor(palette.textSecondary)
                Spacer()
                if collapsible { Button(expanded ? L10n.t("ai.chat.code.collapse") : L10n.t("ai.chat.code.expand", total)) { expanded.toggle() }.buttonStyle(.clickingBorderless).textSelection(.disabled).font(.caption) }
                CopyButton(text: code)
            }.padding(.horizontal, 10).padding(.vertical, 5).background(palette.border.opacity(0.35))
            HScrollText(attributed: CodeHighlightNS.attributed(shown, style: style), lines: count, lineNumbers: showLineNumbers, numberColor: NSColor(palette.textSecondary).withAlphaComponent(0.7), numberFont: style.mono(style.fontSize - 3), actions: actions)
            if collapsible && !expanded {
                Button { expanded = true } label: { Text(L10n.t("ai.chat.code.more", total - collapseAfter)).font(.caption).frame(maxWidth: .infinity) }.buttonStyle(.clickingBorderless).textSelection(.disabled).padding(.bottom, 6)
            }
        }
        .background(palette.backgroundSecondary).clipShape(RoundedRectangle(cornerRadius: 8)).overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))
    }
}

struct ChatTableView: View {
    let rows: [[String]]
    let aligns: [MarkdownAlign]
    let palette: Palette
    @Environment(\.chatStyle) private var style

    private func align(_ i: Int) -> Alignment { switch aligns.indices.contains(i) ? aligns[i] : .left { case .left: return .leading; case .center: return .center; case .right: return .trailing } }
    private func tsv() -> String { rows.map { $0.joined(separator: "\t") }.joined(separator: "\n") }
    private func md() -> String {
        guard let head = rows.first else { return "" }
        let sep = aligns.map { a -> String in switch a { case .left: return "---"; case .center: return ":-:"; case .right: return "--:" } }
        return ([head, sep] + rows.dropFirst()).map { "| " + $0.joined(separator: " | ") + " |" }.joined(separator: "\n")
    }

    var body: some View {
        let cols = rows.map(\.count).max() ?? 0
        if cols <= 5 {
            // Обычная таблица — одно текстовое поле (NSTextTable): быстро и с выделением; меню правой кнопки копирует таблицу или ячейку.
            SelectableText(attributed: AttrCache.get("tbl|\(style.cacheKey)|\(aligns.map { "\($0)" }.joined())|" + rows.map { $0.joined(separator: "\u{2}") }.joined(separator: "\u{1}")) {
                ChatTableText.build(rows: rows, aligns: aligns, style: style, border: NSColor(palette.border), headerFill: NSColor(palette.border).withAlphaComponent(0.3))
            }, extraItems: [(L10n.t("ai.chat.table.copyTable"), { copy(tsv()) }), (L10n.t("ai.chat.table.copyMarkdown"), { copy(md()) })])
        } else {
            wide
        }
    }

    /// Широкие таблицы (больше пяти колонок) — с горизонтальной прокруткой.
    private var wide: some View {
        VStack(alignment: .trailing, spacing: 2) {
            ScrollView(.horizontal, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { ri, row in
                        HStack(spacing: 0) {
                            ForEach(Array(row.enumerated()), id: \.offset) { ci, c in
                                Text(AttributedString(InlineMarkdown.attributed(c, style: style, font: style.font(style.fontSize - 1, weight: ri == 0 ? .semibold : .regular), paragraph: false)))
                                    .textSelection(.enabled)
                                    .padding(.horizontal, 8).padding(.vertical, 4).frame(minWidth: 90, maxWidth: 360, alignment: align(ci))
                                    .background(ri == 0 ? palette.border.opacity(0.3) : Color.clear)
                                    .overlay(Rectangle().stroke(palette.border, lineWidth: 0.5))
                            }
                        }
                    }
                }
            }
            Button { copy(tsv()) } label: { Label(L10n.t("ai.chat.table.copyTable"), systemImage: "doc.on.doc").font(.caption) }.buttonStyle(.clickingBorderless).textSelection(.disabled).foregroundColor(palette.textSecondary)
        }
    }

    private func copy(_ s: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string) }
}
