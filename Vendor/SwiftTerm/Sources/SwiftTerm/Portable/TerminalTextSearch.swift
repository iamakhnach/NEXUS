// NEXUS: поиск по буферу для хостов без Apple-представления (Android).
// Обёртка над SearchService, тем же поиском, что у видов AppKit и UIKit.

#if !SWIFTTERM_EMBEDDED
import Foundation

public final class TerminalTextSearch {
    private let terminal: Terminal
    private let service: SearchService

    public init(terminal: Terminal) {
        self.terminal = terminal
        service = SearchService(terminal: terminal)
    }

    /// Выделяет следующее или предыдущее совпадение в `selection` и показывает его строку.
    /// Возвращает номер совпадения (с 1) и их число, `nil` — ничего не найдено.
    public func find(_ term: String, forward: Bool, selection: SelectionService) -> (index: Int, total: Int)? {
        // Прокрутка сама берёт блокировку терминала (она не рекурсивная), поэтому идёт после поиска.
        let result: (row: Int, index: Int, total: Int)? = terminal.terminalLock.withLock {
            if selection.active {
                let (a, b) = (selection.start, selection.end)
                let ordered = Position.compare(a, b) != .after
                service.updateLastSelection(SearchSelection(start: ordered ? a : b, end: ordered ? b : a))
            } else {
                service.updateLastSelection(nil)
            }
            let options = SearchOptions()
            let found = forward
                ? service.findNext(term: term, options: options, highlights: nil)
                : service.findPrevious(term: term, options: options, highlights: nil)
            guard let found else { selection.selectNone(); return nil }
            let range = service.selectionRange(for: found)
            selection.setSelection(start: range.start, end: range.end)
            let summary = service.matchSummary(term: term, options: options, limit: 1000, current: range.start)
            return (found.row, summary.index, summary.total)
        }
        guard let result else { return nil }
        let visible = terminal.viewportState()
        if result.row < visible.topRow || result.row >= visible.topRow + terminal.rows {
            terminal.scrollViewport(result.row - terminal.rows / 2, absolute: true)
        }
        return (result.index, result.total)
    }
}
#endif
