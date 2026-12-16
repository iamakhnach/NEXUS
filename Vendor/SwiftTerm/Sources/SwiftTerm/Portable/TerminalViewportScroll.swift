#if !SWIFTTERM_EMBEDDED
import Foundation

// Добавлено NEXUS: прокрутка истории для хостов без собственного вида (Android). Не меняет поведение Apple-видов.
extension Terminal {
    /// Сдвигает окно просмотра по истории. `delta` < 0 — к более старым строкам. Вызывать под terminalLock.
    @discardableResult
    public func scrollViewport(by delta: Int) -> Int {
        let b = displayBuffer
        let maxBack = max(0, b.yBase)
        let target = max(0, min(maxBack, b.yDisp + delta))
        userScrolling = target < maxBack
        b.yDisp = target
        updateFullScreen()
        return maxBack - target
    }

    /// Сколько строк окно просмотра отстоит от низа. Вызывать под terminalLock.
    public var viewportOffsetFromBottom: Int {
        let b = displayBuffer
        return max(0, b.yBase - b.yDisp)
    }

    /// Возвращает окно просмотра к активной области. Вызывать под terminalLock.
    public func scrollViewportToBottom() {
        let b = displayBuffer
        userScrolling = false
        b.yDisp = b.yBase
        updateFullScreen()
    }
}
#endif
