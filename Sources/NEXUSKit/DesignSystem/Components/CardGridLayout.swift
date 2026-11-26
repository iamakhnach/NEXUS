import SwiftUI

/// Сколько колонок занимает карточка (1 или 2).
struct CardSpan: LayoutValueKey {
    static let defaultValue: Int = 1
}

/// Адаптивная сетка: число колонок зависит от ширины окна, карточки не сжимаются
/// до нечитаемого размера, а перестраиваются. Карточки одной строки выравниваются по высоте.
struct CardGridLayout: Layout {
    var minColumnWidth: CGFloat = 340
    var spacing: CGFloat = 14

    struct Placement { var index: Int; var frame: CGRect }

    func columns(for width: CGFloat) -> Int {
        // SwiftUI может предложить бесконечную или нулевую ширину — это не должно ронять приложение.
        guard width.isFinite, width > 0 else { return 1 }
        return max(1, Int((width + spacing) / (minColumnWidth + spacing)))
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (placements: [Placement], height: CGFloat) {
        let width = width.isFinite && width > 0 ? width : minColumnWidth
        let cols = columns(for: width)
        let colW = (width - spacing * CGFloat(cols - 1)) / CGFloat(cols)
        var rows: [[(index: Int, span: Int)]] = [[]]
        var used = 0
        for (i, sv) in subviews.enumerated() {
            let span = min(max(sv[CardSpan.self], 1), cols)
            if used + span > cols { rows.append([]); used = 0 }
            rows[rows.count - 1].append((i, span))
            used += span
        }
        var placements: [Placement] = []
        var y: CGFloat = 0
        for row in rows where !row.isEmpty {
            var x: CGFloat = 0
            var rowHeight: CGFloat = 0
            var items: [(Int, CGFloat, CGFloat)] = []
            for item in row {
                let w = colW * CGFloat(item.span) + spacing * CGFloat(item.span - 1)
                let h = subviews[item.index].sizeThatFits(ProposedViewSize(width: w, height: nil)).height
                rowHeight = max(rowHeight, h)
                items.append((item.index, x, w))
                x += w + spacing
            }
            for (index, ix, w) in items {
                placements.append(Placement(index: index, frame: CGRect(x: ix, y: y, width: w, height: rowHeight)))
            }
            y += rowHeight + spacing
        }
        return (placements, max(0, y - spacing))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = (proposal.width.map { $0.isFinite ? $0 : minColumnWidth }) ?? minColumnWidth
        return CGSize(width: width, height: arrange(width: width, subviews: subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for p in arrange(width: bounds.width, subviews: subviews).placements {
            subviews[p.index].place(
                at: CGPoint(x: bounds.minX + p.frame.minX, y: bounds.minY + p.frame.minY),
                proposal: ProposedViewSize(width: p.frame.width, height: p.frame.height))
        }
    }
}
