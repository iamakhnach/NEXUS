import Foundation
import CSSH2
import NEXUSLogic

/// Интерактивная оболочка с PTY: канал SSH + эмулятор терминала.
final class ShellSession: @unchecked Sendable {
    let id: Int
    let conn: SSHConn
    let channel: SSHChannel
    let engine: TerminalEngine
    private let lock = NSLock()
    /// Ответы терминала отправляются не из потока-насоса: он должен продолжать читать.
    private let replies = DispatchQueue(label: "nexus.shell.replies")
    private var _closed = false
    private var _exit: Int32 = -1

    var closed: Bool { lock.lock(); defer { lock.unlock() }; return _closed || channel.closed || channel.eof }
    var exitCode: Int32 { channel.exitCode }

    init(id: Int, conn: SSHConn, cols: Int, rows: Int, cellW: Int, cellH: Int, command: String?, history: String? = nil) throws {
        self.id = id; self.conn = conn
        engine = TerminalEngine(cols: cols, rows: rows, cellWidth: cellW, cellHeight: cellH)
        channel = try conn.openChannel()
        let ch = channel
        let rc = try conn.retry(ch, deadline: Date().addingTimeInterval(20)) {
            nx_pty($0, "xterm-256color", Int32(cols), Int32(rows), Int32(cols * cellW), Int32(rows * cellH))
        }
        guard rc == 0 else { conn.closeChannel(ch); throw SSHFail(code: "pty", message: "Сервер не выделил терминал (\(rc))") }
        if let history { engine.restoreHistory(history) }
        let eng = engine
        ch.onData = { eng.feed($0) }
        engine.onSend = { [weak self] bytes in
            self?.replies.async { [weak self] in
                guard let self, !self.closed else { return }
                try? self.conn.write(self.channel, bytes)
            }
        }
        let start: Int32
        if let command, !command.isEmpty {
            start = try conn.retry(ch, deadline: Date().addingTimeInterval(20)) { p in command.withCString { nx_channel_exec(p, $0) } }
        } else {
            start = try conn.retry(ch, deadline: Date().addingTimeInterval(20)) { nx_channel_shell($0) }
        }
        guard start == 0 else { conn.closeChannel(ch); throw SSHFail(code: "shell", message: "Не удалось запустить оболочку (\(start))") }
    }

    func write(_ bytes: [UInt8]) throws {
        guard !closed else { throw SSHFail(code: "closed", message: "Сеанс завершён") }
        try conn.write(channel, bytes)
    }

    func resize(cols: Int, rows: Int, cellW: Int, cellH: Int) {
        engine.resize(cols: cols, rows: rows, cellWidth: cellW, cellHeight: cellH)
        let ch = channel
        _ = try? conn.retry(ch, deadline: Date().addingTimeInterval(5)) { nx_pty_size($0, Int32(cols), Int32(rows), Int32(cols * cellW), Int32(rows * cellH)) }
    }

    func close() {
        lock.lock(); let was = _closed; _closed = true; lock.unlock()
        if was { return }
        channel.onData = nil
        conn.closeChannel(channel)
    }
}
