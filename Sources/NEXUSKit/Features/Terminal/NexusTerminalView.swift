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
