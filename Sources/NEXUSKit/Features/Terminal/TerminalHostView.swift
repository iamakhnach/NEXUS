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
        private var focusObserver: AnyCancellable?
        private weak var pane: TerminalPane?
        private var focused = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            focusObserver = nil
            bindFocus()
        }

        func updateFocus(pane: TerminalPane, focused: Bool) {
            if self.pane !== pane { focusObserver = nil }
            self.pane = pane
            self.focused = focused
            bindFocus()
        }

        private func bindFocus() {
            guard let window, let pane else { return }
            if focusObserver == nil {
                focusObserver = window.publisher(for: \.firstResponder).sink { [weak pane] responder in
                    guard let pane, let view = responder as? NSView else { return }
                    if view === pane.view || view.isDescendant(of: pane.view) { pane.onFocus?() }
                }
            }
            if focused, window.firstResponder !== pane.view {
                DispatchQueue.main.async { [weak self, weak window, weak pane] in
                    guard let self, let window, let pane, self.window === window,
                          self.pane === pane, self.focused else { return }
                    window.makeFirstResponder(pane.view)
                }
            }
        }

        func detach() {
            focusObserver = nil
            pane = nil
            subviews.forEach { $0.removeFromSuperview() }
        }
    }

    func makeNSView(context: Context) -> Container {
        let c = Container()
        c.wantsLayer = true
        attach(pane.view, to: c)
        c.updateFocus(pane: pane, focused: focused)
        return c
    }

    private func attach(_ v: NSView, to c: Container) {
        if v.superview !== c {
            v.removeFromSuperview()
            v.frame = c.bounds
            v.autoresizingMask = [.width, .height]
            c.addSubview(v)
            pane.enableHardwareAcceleration()
        }
    }

    func updateNSView(_ c: Container, context: Context) {
        attach(pane.view, to: c)
        c.updateFocus(pane: pane, focused: focused)
    }

    static func dismantleNSView(_ c: Container, coordinator: ()) {
        c.detach()
    }
}
