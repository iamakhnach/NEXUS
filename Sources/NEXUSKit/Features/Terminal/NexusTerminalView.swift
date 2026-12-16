import AppKit
import OSLog
import SwiftTerm

/// Общий нативный экран для обеих разновидностей PTY.
final class NexusTerminalView: LocalProcessTerminalView {
    static var graphicsOptions: TerminalOptions {
        var options = TerminalOptions.default
        options.enableSixelReported = true
        // Удалённая программа и вложенный SSH не должны читать файлы или shm этого Mac.
        options.kittyGraphics = KittyGraphicsConfiguration(storageLimitBytesPerScreen: 32 * 1024 * 1024)
        options.inlineImages.maximumDecodedBytes = 32 * 1024 * 1024
        options.featureReport = "FT1USx"
        return options
    }

    private var clipboardNotice: NSTextField?

    /// Программа (часто на сервере) меняет буфер обмена Mac без участия пользователя: об этом видно на экране.
    override func clipboardCopy(source: TerminalView, content: Data) {
        super.clipboardCopy(source: source, content: content)
        guard let text = String(data: content, encoding: .utf8) else { return }
        showNotice(String(format: L10n.t("terminal.clipboard.written"), text.count))
    }

    private func showNotice(_ message: String) {
        clipboardNotice?.removeFromSuperview()
        let label = NSTextField(labelWithString: " \(message) ")
        label.wantsLayer = true
        label.drawsBackground = true
        label.backgroundColor = .controlBackgroundColor
        label.layer?.cornerRadius = 6
        label.sizeToFit()
        label.frame.origin = NSPoint(x: max(0, bounds.maxX - label.frame.width - 24), y: isFlipped ? 8 : bounds.maxY - label.frame.height - 8)
        label.autoresizingMask = [.minXMargin, isFlipped ? .maxYMargin : .minYMargin]
        addSubview(label)
        clipboardNotice = label
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak label] in label?.removeFromSuperview() }
    }

    private var prefersMetal = false
    private var triedMetal = false

    func enableHardwareAcceleration() {
        prefersMetal = true
        startMetalIfAttached()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        startMetalIfAttached()
    }

    private func startMetalIfAttached() {
        guard prefersMetal, !triedMetal, window != nil else { return }
        triedMetal = true
        do {
            try setUseMetal(true)
        } catch {
            // SwiftTerm оставляет Core Graphics активным, если инициализация не удалась.
            Log.app.debug("Terminal Metal unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }
}
