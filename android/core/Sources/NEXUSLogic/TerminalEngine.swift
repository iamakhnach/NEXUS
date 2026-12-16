import Foundation
import SwiftTerm
import CStb

/// Один терминал: эмулятор SwiftTerm без отрисовки. Вывод сервера подаётся в `feed`,
/// ответы терминала (DA, XTSMGRAPHICS, Kitty `a=q`) уходят через `onSend`.
public final class TerminalEngine: TerminalDelegate, @unchecked Sendable {
    public private(set) var terminal: Terminal!
    // Есть только пока есть выделение или идёт поиск: зарегистрированное выделение замедляет разбор вывода в разы.
    private var selection: SelectionService?
    private var search: TerminalTextSearch?
    private let lock = NSLock()
    private var cellW: Int
    private var cellH: Int
    private var nextRasterID: UInt32 = 1
    private var images: [UInt32: TerminalSnapshotCodec.Pixels] = [:]
    private var _version: UInt64 = 1
    private var _title = ""
    private var _bell = 0
    private var _clipboard: [UInt8]?
    public var onSend: (([UInt8]) -> Void)?

    public static var options: TerminalOptions {
        var o = TerminalOptions.default
        o.enableSixelReported = true
        // Удалённая программа не должна читать файлы и shm телефона: только прямая передача.
        o.kittyGraphics = KittyGraphicsConfiguration(storageLimitBytesPerScreen: 32 * 1024 * 1024)
        o.inlineImages.maximumDecodedBytes = 32 * 1024 * 1024
        o.featureReport = "FT1USx"
        o.scrollback = 5000
        return o
    }

    /// Распаковка сжатых картинок Kitty (stb_image): на Android системной библиотеки для этого у SwiftTerm нет.
    public static func inflate(_ data: [UInt8], limit: Int) -> [UInt8]? {
        let capacity = min(limit, 32 * 1024 * 1024)
        guard capacity > 0, !data.isEmpty else { return nil }
        var out = [UInt8](repeating: 0, count: capacity)
        let n = out.withUnsafeMutableBufferPointer { o in data.withUnsafeBufferPointer { cstb_inflate($0.baseAddress, $0.count, o.baseAddress, o.count) } }
        guard n >= 0 else { return nil }
        out.removeSubrange(Int(n)..<out.count)
        return out
    }

    public init(cols: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
        TerminalPortableZlib.inflate = { TerminalEngine.inflate($0, limit: $1) }
        cellW = max(1, cellWidth); cellH = max(1, cellHeight)
        var o = Self.options
        o.cols = max(2, cols); o.rows = max(1, rows)
        terminal = Terminal(delegate: self, options: o)
        terminal.terminalLock.withLock {
            terminal.backgroundColor = Self.color(0x0B0E14)
            terminal.foregroundColor = Self.color(0xD6DCE8)
            terminal.cursorColor = Self.color(0x5EE6C8)
            terminal.installPalette(colors: Self.palette.map(Self.color))
        }
    }

    /// 16 базовых цветов: читаемые на тёмном фоне (синий не проваливается).
    static let palette: [UInt32] = [
        0x2A3140, 0xFF6B6B, 0x4CD08B, 0xF5B942, 0x5B9BFF, 0xC792EA, 0x4FD6E8, 0xC9D1DF,
        0x6B7488, 0xFF8F8F, 0x72E5A6, 0xFFD073, 0x86B6FF, 0xDDB0F7, 0x7FE7F5, 0xFFFFFF,
    ]

    static func color(_ v: UInt32) -> Color {
        Color(red8: UInt16(v >> 16 & 0xFF), green8: UInt16(v >> 8 & 0xFF), blue8: UInt16(v & 0xFF))
    }

    public var version: UInt64 { lock.lock(); defer { lock.unlock() }; return _version }
    public var title: String { lock.lock(); defer { lock.unlock() }; return _title }
    public var bellCount: Int { lock.lock(); defer { lock.unlock() }; return _bell }

    private let selectionLock = NSLock()
    private func withSelectionLock<T>(_ body: () -> T) -> T { selectionLock.lock(); defer { selectionLock.unlock() }; return body() }

    private func activeSelection() -> SelectionService {
        if let selection { return selection }
        let s = SelectionService(terminal: terminal)
        selection = s
        return s
    }

    private func dropSelection() {
        if let selection { terminal.terminalLock.withLock { selection.selectNone() } }
        selection = nil
        search = nil
    }

    private func bump() { lock.lock(); _version &+= 1; lock.unlock() }

    public func feed(_ bytes: [UInt8]) {
        // Выделение снимается, только если выделенный текст изменился.
        withSelectionLock {
            if let selection, selection.active { terminal.feedPreservingSelection(bytes[...], selection: selection) }
            else { terminal.terminalLock.withLock { terminal.feed(buffer: bytes[...]) } }
        }
        bump()
    }

    public func resize(cols: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
        lock.lock(); cellW = max(1, cellWidth); cellH = max(1, cellHeight); lock.unlock()
        withSelectionLock {
            dropSelection()
            terminal.terminalLock.withLock { terminal.resize(cols: max(2, cols), rows: max(1, rows)) }
        }
        bump()
    }

    /// Снимок экрана в бинарном формате `TerminalSnapshotCodec`.
    public func snapshot() -> Data {
        lock.lock(); let (w, h) = (cellW, cellH); lock.unlock()
        let r = TerminalSnapshotCodec.encode(terminal, cellWidth: w, cellHeight: h)
        lock.lock(); images = r.images; lock.unlock()
        return r.data
    }

    /// История обычного экрана простым текстом (без цветов): чтобы вернуть её после перезапуска приложения.
    public func historyText(maxLines: Int = 2000) -> String {
        let data = terminal.terminalLock.withLock { terminal.getBufferAsData(kind: .normal) }
        var lines = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\0", with: " ")
            .split(separator: "\n", omittingEmptySubsequences: false).map { String($0).replacingTrailingSpaces() }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    /// Показывает сохранённую историю перед новым сеансом. Управляющие символы из файла не исполняются.
    public func restoreHistory(_ text: String) {
        let clean = String(text.unicodeScalars.filter { $0 == "\n" || $0.value >= 32 && $0.value != 127 && !(128...159).contains($0.value) })
        guard !clean.isEmpty else { return }
        feed([UInt8]((clean.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n\u{1B}[90m──── прежний сеанс ────\u{1B}[0m\r\n").utf8))
    }

    /// Пиксели изображения из последнего снимка: width u32 | height u32 | RGBA8.
    public func imagePixels(key: UInt32) -> Data? {
        lock.lock(); let p = images[key]; lock.unlock()
        guard let p else { return nil }
        var d = Data(); d.u32(UInt32(p.width)); d.u32(UInt32(p.height)); d.append(contentsOf: p.rgba)
        return d
    }

    /// Выделение по всему буферу: действия начать (0), продлить (1), снять (2), всё (3); строка — видимая.
    /// Режим начала: 0 — символы, 1 — слово, 2 — строка.
    public func select(action: Int, col: Int = 0, row: Int = 0, mode: Int = 0) {
        let c = terminal.terminalLock.withLock { max(0, min(col, terminal.cols - 1)) }
        let r = terminal.terminalLock.withLock { max(0, min(row, terminal.rows - 1)) }
        withSelectionLock {
            if action == 2 { dropSelection() }
            else { _ = terminal.updateSelection(activeSelection(), action: UInt32(action), column: c, row: r, mode: UInt32(mode)) }
        }
        bump()
    }

    /// Выделенные участки видимых строк: (строка, первый столбец, столбец за последним). `nil` — выделения нет.
    public var selectionSpans: [[Int]]? {
        guard let state = withSelectionLock({ selection.map { terminal.selectionState($0) } }), state.active else { return nil }
        return state.spans.map { [$0.row, $0.startColumn, $0.endColumn] }
    }

    /// Текст выделения: мягкие переносы склеены.
    public var selectionText: String {
        withSelectionLock { selection.map { terminal.selectionText($0).replacingOccurrences(of: "\0", with: " ") } ?? "" }
    }

    /// Поиск по истории: найденное выделяется и показывается.
    public func find(_ term: String, forward: Bool) -> (index: Int, total: Int)? {
        let r = withSelectionLock {
            let service = search ?? TerminalTextSearch(terminal: terminal)
            search = service
            return service.find(term, forward: forward, selection: activeSelection())
        }
        bump()
        return r
    }

    /// Прокрутка истории: delta < 0 — вверх. Возвращает, на сколько строк окно отстоит от низа.
    @discardableResult
    public func scroll(by delta: Int) -> Int {
        let r = terminal.terminalLock.withLock { delta == Int.max ? { terminal.scrollViewportToBottom(); return 0 }() : terminal.scrollViewport(by: delta) }
        bump()
        return r
    }

    /// Программа на сервере включила мышь (mc, htop, меню): касания уходят ей как щелчки.
    public var mouseEnabled: Bool { terminal.terminalLock.withLock { terminal.mouseMode != .off } }

    public enum MouseAction: String { case click, wheelUp, wheelDown }

    /// Щелчок или колесо в клетке экрана (отсчёт с нуля). Возвращает false, если программа мышь не просила.
    @discardableResult
    public func mouse(_ action: MouseAction, col: Int, row: Int) -> Bool {
        lock.lock(); let (cw, ch) = (cellW, cellH); lock.unlock()
        return terminal.terminalLock.withLock {
            let mode = terminal.mouseMode
            guard mode != .off else { return false }
            let x = max(0, min(col, terminal.cols - 1)), y = max(0, min(row, terminal.rows - 1))
            func send(_ button: Int, release: Bool) {
                let flags = terminal.encodeButton(button: button, release: release, shift: false, meta: false, control: false)
                terminal.sendEvent(buttonFlags: flags, x: x, y: y, pixelX: x * cw + cw / 2, pixelY: y * ch + ch / 2)
            }
            switch action {
            case .click:
                send(0, release: false)
                if mode.sendButtonRelease() { send(0, release: true) }
            case .wheelUp: send(4, release: false)
            case .wheelDown: send(5, release: false)
            }
            return true
        }
    }

    public var applicationCursor: Bool { terminal.terminalLock.withLock { terminal.applicationCursor } }
    public var bracketedPaste: Bool { terminal.terminalLock.withLock { terminal.bracketedPasteMode } }

    public var scrollOffset: Int { terminal.terminalLock.withLock { terminal.viewportOffsetFromBottom } }

    public func takeClipboard() -> [UInt8]? { lock.lock(); defer { lock.unlock() }; let c = _clipboard; _clipboard = nil; return c }

    // MARK: TerminalDelegate

    public func send(source: Terminal, data: ArraySlice<UInt8>) { onSend?(Array(data)) }

    public func cellSizeInPixels(source: Terminal) -> (width: Int, height: Int)? {
        lock.lock(); defer { lock.unlock() }
        return (cellW, cellH)
    }

    public func setTerminalTitle(source: Terminal, title: String) { lock.lock(); _title = title; lock.unlock() }
    public func bell(source: Terminal) { lock.lock(); _bell += 1; lock.unlock() }
    public func clipboardCopy(source: Terminal, content: TerminalData) { lock.lock(); _clipboard = Array(content); lock.unlock() }

    /// Sixel (и другие растровые источники): пиксели уже декодированы.
    public func createImageFromBitmap(source: Terminal, bytes: inout [UInt8], width: Int, height: Int) {
        insert(rgba: bytes, width: width, height: height, widthRequest: .auto, heightRequest: .auto, preserve: true)
    }

    /// iTerm2 `OSC 1337;File=`: сжатые PNG/JPEG/GIF декодирует stb_image.
    public func createImage(source: Terminal, data: TerminalData, width: ImageSizeRequest, height: ImageSizeRequest, preserveAspectRatio: Bool) {
        let bytes = Array(data)
        var w: Int32 = 0, h: Int32 = 0
        guard let p = bytes.withUnsafeBufferPointer({ cstb_decode($0.baseAddress, $0.count, &w, &h) }) else { return }
        defer { cstb_free(p) }
        guard w > 0, h > 0, Int(w) <= 16384, Int(h) <= 16384, Int(w) * Int(h) <= 8 * 1024 * 1024 else { return }
        let rgba = Array(UnsafeBufferPointer(start: p, count: Int(w) * Int(h) * 4))
        insert(rgba: rgba, width: Int(w), height: Int(h), widthRequest: width, heightRequest: height, preserve: preserveAspectRatio)
    }

    private func insert(rgba: [UInt8], width: Int, height: Int, widthRequest: ImageSizeRequest, heightRequest: ImageSizeRequest, preserve: Bool) {
        lock.lock(); let id = nextRasterID; nextRasterID &+= 1; let (cw, ch) = (cellW, cellH); lock.unlock()
        guard let image = TerminalRasterImage(id: id, width: width, height: height, rgba: rgba) else { return }
        // Вызывается из feed: блокировка терминала уже удерживается.
        terminal.insertRasterImage(image, cellWidth: cw, cellHeight: ch, width: widthRequest, height: heightRequest, preserveAspectRatio: preserve)
    }
}

private extension String {
    func replacingTrailingSpaces() -> String {
        var s = self
        while s.last == " " { s.removeLast() }
        return s
    }
}
