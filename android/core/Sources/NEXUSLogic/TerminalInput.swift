import Foundation
import SwiftTerm

/// Ввод пользователя. Кодирование целиком делает SwiftTerm: он знает режимы, включённые программой
/// на сервере (application cursor/keypad, клавиатурный протокол Kitty, bracketed paste).
/// Байты уходят через `onSend`, той же очередью, что и ответы терминала, поэтому порядок сохраняется.
public extension TerminalEngine {
    /// Биты модификаторов (как в протоколе Kitty).
    enum Modifier {
        public static let shift = 1
        public static let alt = 2
        public static let control = 4
    }

    /// Клавиша по имени W3C (`ArrowUp`, `Enter`, `F5`…) или один печатный символ.
    /// Возвращает false, если имя неизвестно.
    @discardableResult
    func sendKey(_ name: String, modifiers: Int = 0) -> Bool {
        let single = name.unicodeScalars.count == 1
        let result = terminal.terminalLock.withLock {
            terminal.sendHostKey(key: name, code: single ? "" : name, modifiers: UInt32(modifiers),
                                 eventType: 1,
                                 // Текст при Ctrl/Alt не передаётся: иначе кодировщик отправит букву вместо сочетания.
                                 text: single && modifiers & (Modifier.alt | Modifier.control) == 0 ? name : nil)
        }
        if result == 1 { return true }
        // Обычный символ без Ctrl и Alt — это набор текста.
        if single && modifiers & (Modifier.alt | Modifier.control) == 0 { sendText(name); return true }
        return false
    }

    /// Набранный текст (экранная клавиатура, IME).
    func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        _ = terminal.terminalLock.withLock { terminal.sendHostText(text) }
    }

    /// Вставка. false — текст опасен (несколько строк без bracketed paste или конец режима вставки
    /// внутри текста) и ничего не отправлено: нужно подтверждение и `allowUnsafe`.
    @discardableResult
    func paste(_ text: String, allowUnsafe: Bool = false) -> Bool {
        guard !text.isEmpty else { return true }
        let clean = text.replacingOccurrences(of: "\r\n", with: "\n")
        return terminal.terminalLock.withLock { terminal.sendHostTextPaste(clean, allowUnsafe: allowUnsafe) }
    }
}
