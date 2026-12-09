import SwiftUI
import AppKit

// MARK: - Поле ввода

/// Многострочное поле ввода: Enter отправляет, Shift+Enter — перенос строки (или наоборот — по настройке).
struct ChatInputField: NSViewRepresentable {
    @Binding var text: String
    var enterSends: Bool
    var sendKey = AIHotkeyAction.send.defaultKey
    var newlineKey = AIHotkeyAction.newline.defaultKey
    var textColor: NSColor
    var onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let tv = scroll.documentView as! NSTextView
        tv.delegate = context.coordinator
        tv.isRichText = false
        tv.allowsUndo = true
        tv.drawsBackground = false
        tv.font = .systemFont(ofSize: 14)
        tv.textColor = textColor
        tv.insertionPointColor = textColor
        tv.textContainerInset = NSSize(width: 2, height: 6)
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.string = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = scroll.documentView as? NSTextView else { return }
        if tv.string != text { tv.string = text }
        tv.textColor = textColor
        tv.insertionPointColor = textColor
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatInputField
        init(_ p: ChatInputField) { parent = p }

        func textDidChange(_ n: Notification) {
            guard let tv = n.object as? NSTextView else { return }
            parent.text = tv.string
        }

        func textView(_ tv: NSTextView, doCommandBy sel: Selector) -> Bool {
            guard sel == #selector(NSResponder.insertNewline(_:)), !tv.hasMarkedText() else { return false }
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            let mods = HotkeyEvent.modifiers(flags)
            // Свои сочетания для отправки и переноса строки работают в любом режиме Enter.
            if parent.sendKey.matches(key: "return", modifiers: mods) { parent.onSubmit(); return true }
            if parent.newlineKey.matches(key: "return", modifiers: mods) { tv.insertNewlineIgnoringFieldEditor(nil); return true }
            let modifier = flags.contains(.shift) || flags.contains(.command) || flags.contains(.option)
            if parent.enterSends == !modifier { parent.onSubmit() } else { tv.insertNewlineIgnoringFieldEditor(nil) }
            return true
        }
    }
}


/// Разбор клавиатурных событий в сочетание `AIHotkey` и перехват сочетаний, пока открыт чат.
public enum HotkeyEvent {
    public static func modifiers(_ f: NSEvent.ModifierFlags) -> Set<String> {
        var m = Set<String>()
        if f.contains(.command) { m.insert("command") }
        if f.contains(.shift) { m.insert("shift") }
        if f.contains(.option) { m.insert("option") }
        if f.contains(.control) { m.insert("control") }
        return m
    }

    public static let named: [UInt16: String] = [36: "return", 76: "return", 53: "escape", 48: "tab", 49: "space", 51: "delete", 126: "up", 125: "down", 123: "left", 124: "right",
        122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6", 98: "f7", 100: "f8", 101: "f9", 109: "f10", 103: "f11", 111: "f12"]

    static func describe(_ e: NSEvent) -> (key: String, modifiers: Set<String>)? {
        let key = named[e.keyCode] ?? e.charactersIgnoringModifiers?.lowercased()
        guard let key, !key.isEmpty else { return nil }
        return (key, modifiers(e.modifierFlags))
    }
}

struct HotkeyHost: NSViewRepresentable {
    var hotkeys: [(AIHotkeyAction, AIHotkey)]
    var handler: (AIHotkeyAction) -> Bool

    func makeNSView(context: Context) -> NSView { let v = NSView(); context.coordinator.install(); return v }
    func updateNSView(_ nsView: NSView, context: Context) { context.coordinator.parent = self }
    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) { coordinator.remove() }
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator {
        var parent: HotkeyHost
        private var monitor: Any?
        init(_ p: HotkeyHost) { parent = p }
        func install() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                guard let self, let d = HotkeyEvent.describe(e) else { return e }
                // send и newline обрабатывает поле ввода; остальные действия перехватываются здесь.
                for (a, k) in self.parent.hotkeys where a != .newline && k.matches(key: d.key, modifiers: d.modifiers) {
                    if a == .send, NSApp.keyWindow?.firstResponder is NSTextView, (NSApp.keyWindow?.firstResponder as? NSTextView)?.isEditable == true { return e }
                    if self.parent.handler(a) { return nil }
                }
                return e
            }
        }
        func remove() { if let m = monitor { NSEvent.removeMonitor(m) }; monitor = nil }
        deinit { remove() }
    }
}

/// Кнопка записи сочетания: нажмите и затем нужные клавиши; Esc отменяет запись.
struct HotkeyRecorder: View {
    @Binding var hotkey: AIHotkey
    var action: AIHotkeyAction
    var onError: (String?) -> Void
    var check: (AIHotkey) -> String?
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        Button { recording ? stop() : start() } label: { Text(recording ? L10n.t("ai.chat.hotkey.press") : hotkey.display).font(.system(.callout, design: .monospaced)).frame(minWidth: 130) }
            .buttonStyle(.clickingBordered)
            .onDisappear { stop() }
    }

    private func start() {
        recording = true; onError(nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard let d = HotkeyEvent.describe(e) else { return nil }
            if d.key == "escape" && d.modifiers.isEmpty { stop(); return nil }
            let h = AIHotkey(key: d.key, modifiers: Array(d.modifiers))
            if let p = h.problem(for: action) ?? check(h) { onError(p) } else { hotkey = h; onError(nil) }
            stop()
            return nil
        }
    }

    private func stop() { recording = false; if let m = monitor { NSEvent.removeMonitor(m) }; monitor = nil }
}
