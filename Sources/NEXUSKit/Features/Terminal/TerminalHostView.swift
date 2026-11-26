import SwiftUI
import AppKit
import Combine
import SwiftTerm

/// Встраивает готовый AppKit-терминал панели в SwiftUI. Сам терминал живёт в `TerminalPane`
/// и переживает уход с экрана, поэтому здесь он только временно переносится в контейнер.
struct TerminalHostView: NSViewRepresentable {
    let pane: TerminalPane
    let focused: Bool

    final class Container: NSView {
        var focusObserver: AnyCancellable?
        var observedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            focusObserver = nil
            guard let window else { return }
            observedWindow = window
        }
    }

    func makeNSView(context: Context) -> Container {
        let c = Container()
        c.wantsLayer = true
        attach(pane.view, to: c)
        return c
    }

    private func attach(_ v: NSView, to c: Container) {
        if v.superview !== c {
            v.removeFromSuperview()
            v.frame = c.bounds
            v.autoresizingMask = [.width, .height]
            c.addSubview(v)
        }
    }

    func updateNSView(_ c: Container, context: Context) {
        attach(pane.view, to: c)
        if let window = c.window {
            // Фокус: клик внутри терминала делает панель активной.
            if c.focusObserver == nil {
                let pane = self.pane
                c.focusObserver = window.publisher(for: \.firstResponder).sink { responder in
                    if let r = responder as? NSView, r === pane.view || r.isDescendant(of: pane.view) { pane.onFocus?() }
                }
            }
            if focused, window.firstResponder !== pane.view {
                DispatchQueue.main.async { window.makeFirstResponder(pane.view) }
            }
        }
    }

    static func dismantleNSView(_ c: Container, coordinator: ()) {
        c.focusObserver = nil
        c.subviews.forEach { $0.removeFromSuperview() }
    }
}
