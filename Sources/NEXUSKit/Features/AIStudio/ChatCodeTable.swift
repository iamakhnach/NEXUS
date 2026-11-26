import SwiftUI
import AppKit

// Код и таблицы одним AppKit-представлением вместо десятков SwiftUI-элементов: так сообщения с кодом и таблицами прокручиваются плавнее.

/// Нумерация строк: рисуется линейкой NSScrollView только для видимых строк.
final class ChatLineRuler: NSRulerView {
    var color = NSColor.secondaryLabelColor
    var font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    override init(scrollView: NSScrollView?, orientation: NSRulerView.Orientation) {
        super.init(scrollView: scrollView, orientation: orientation)
        clientView = scrollView?.documentView
    }
    required init(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func update(lines: Int) {
        let digits = max(2, String(lines).count)
        ruleThickness = CGFloat(digits) * (font.maximumAdvancement.width) + 14
        needsDisplay = true
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let tv = clientView as? NSTextView, let lm = tv.layoutManager, let c = tv.textContainer, let sv = scrollView else { return }
        let visible = sv.contentView.bounds
        let glyphs = lm.glyphRange(forBoundingRect: visible, in: c)
        let ns = tv.string as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        var line = 1
        if glyphs.location > 0 { line = ns.substring(to: lm.characterIndexForGlyph(at: glyphs.location)).components(separatedBy: "\n").count }
        var idx = glyphs.location
        while idx < NSMaxRange(glyphs) {
            var lineRange = NSRange()
            let r = lm.lineFragmentRect(forGlyphAt: idx, effectiveRange: &lineRange)
            let charStart = lm.characterIndexForGlyph(at: idx)
            let isLineStart = charStart == 0 || ns.character(at: charStart - 1) == 10
            if isLineStart {
                let s = NSAttributedString(string: String(line), attributes: attrs)
                let y = r.minY - visible.minY + tv.textContainerInset.height
                s.draw(at: NSPoint(x: ruleThickness - 8 - s.size().width, y: y))
                line += 1
            }
            idx = NSMaxRange(lineRange)
        }
    }
}

/// Горизонтально прокручиваемый выделяемый текст (код): один NSScrollView, по вертикали не перехватывает прокрутку списка.
struct HScrollText: NSViewRepresentable {
    var attributed: NSAttributedString
    var lines: Int
    var lineNumbers: Bool
    var numberColor: NSColor
    var numberFont: NSFont
    var actions = ChatTextActions()

    final class Coordinator { var memo: (stamp: Int, size: CGSize)? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let sv = NSScrollView(frame: .zero)
        sv.hasHorizontalScroller = true; sv.hasVerticalScroller = false
        sv.autohidesScrollers = true; sv.scrollerStyle = .overlay
        sv.drawsBackground = false; sv.borderType = .noBorder
        sv.verticalScrollElasticity = .none
        let tv = QuoteTextView(frame: .zero)
        tv.isEditable = false; tv.isSelectable = true; tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 8, height: 8)
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: 1_000_000, height: CGFloat.greatestFiniteMagnitude)
        tv.isHorizontallyResizable = true; tv.isVerticallyResizable = false
        tv.isAutomaticLinkDetectionEnabled = false
        sv.documentView = tv
        if lineNumbers {
            let r = ChatLineRuler(scrollView: sv, orientation: .verticalRuler)
            sv.verticalRulerView = r; sv.hasVerticalRuler = true; sv.rulersVisible = true
        }
        return sv
    }

    func updateNSView(_ sv: NSScrollView, context: Context) {
        guard let tv = sv.documentView as? QuoteTextView else { return }
        tv.actions = actions; tv.wraps = false
        if !(tv.textStorage?.isEqual(to: attributed) ?? false) {
            tv.textStorage?.setAttributedString(attributed)
            context.coordinator.memo = nil
        }
        if let r = sv.verticalRulerView as? ChatLineRuler { r.color = numberColor; r.font = numberFont; r.update(lines: lines) }
        if let lm = tv.layoutManager, let c = tv.textContainer {
            lm.ensureLayout(for: c)
            let u = lm.usedRect(for: c)
            tv.frame = NSRect(x: 0, y: 0, width: max(u.width + 16, sv.contentSize.width), height: u.height + 16)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView sv: NSScrollView, context: Context) -> CGSize? {
        let stamp = attributed.length &* 31 &+ attributed.string.hashValue
        let w = proposal.width ?? 600
        if let m = context.coordinator.memo, m.stamp == stamp { return CGSize(width: w, height: m.size.height) }
        guard let tv = sv.documentView as? QuoteTextView, let lm = tv.layoutManager, let c = tv.textContainer else { return nil }
        lm.ensureLayout(for: c)
        let h = ceil(lm.usedRect(for: c).height) + 16 + 12   // + запас под полосу прокрутки
        context.coordinator.memo = (stamp, CGSize(width: w, height: h))
        return CGSize(width: w, height: h)
    }
}

/// Таблица как NSTextTable в одном текстовом поле: выравнивание колонок, границы, выделение и копирование.
enum ChatTableText {
    static func build(rows: [[String]], aligns: [MarkdownAlign], style: ChatRenderStyle, border: NSColor, headerFill: NSColor) -> NSAttributedString {
        let cols = rows.map(\.count).max() ?? 0
        let table = NSTextTable()
        table.numberOfColumns = cols
        table.layoutAlgorithm = .automaticLayoutAlgorithm
        let out = NSMutableAttributedString()
        for (ri, row) in rows.enumerated() {
            for ci in 0..<cols {
                let text = ci < row.count ? row[ci] : ""
                let block = NSTextTableBlock(table: table, startingRow: ri, rowSpan: 1, startingColumn: ci, columnSpan: 1)
                block.setWidth(0.5, type: .absoluteValueType, for: .border)
                block.setBorderColor(border)
                block.setWidth(5, type: .absoluteValueType, for: .padding)
                if ri == 0 { block.backgroundColor = headerFill }
                let ps = NSMutableParagraphStyle()
                ps.textBlocks = [block]
                let a: MarkdownAlign = ci < aligns.count ? aligns[ci] : .left
                ps.alignment = a == .right ? .right : (a == .center ? .center : .left)
                let font = style.font(style.fontSize - 1, weight: ri == 0 ? .semibold : .regular)
                let cell = NSMutableAttributedString(attributedString: InlineMarkdown.attributed(text, style: style, font: font, paragraph: false))
                cell.append(NSAttributedString(string: "\n", attributes: [.font: font]))
                cell.addAttribute(.paragraphStyle, value: ps, range: NSRange(location: 0, length: cell.length))
                out.append(cell)
            }
        }
        return out
    }
}
