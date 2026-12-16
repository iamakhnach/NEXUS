package com.nexus.android.terminal

import android.util.Base64
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.nexus.android.core.*
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.util.concurrent.Executors

/** Имя сеанса как в настольной версии: у каждой вкладки свой. */
fun newTmuxName() = "nexus-" + java.util.UUID.randomUUID().toString().take(8)

/** Присоединиться к сеансу вкладки или создать его. Имя проверяется: оно попадает в команду оболочки. */
fun tmuxCommand(name: String): String {
    require(name.matches(Regex("[A-Za-z0-9-]+")))
    return "if command -v tmux >/dev/null 2>&1; then exec tmux new-session -A -s $name; else echo 'tmux не установлен на сервере, открываю обычную оболочку'; exec \"\${SHELL:-/bin/sh}\" -l; fi"
}

/** Вкладка терминала: оболочка на сервере и состояние ввода. Рисует её TerminalCanvasView. */
class TerminalSession(val conn: Connection, val name: String, val tmux: Boolean, private var history: String = "", tmuxName: String = "") {
    val tmuxName = if (!tmux) "" else tmuxName.ifEmpty { newTmuxName() }
    var title by mutableStateOf(name)
    var closed by mutableStateOf(false)
    var failure by mutableStateOf<String?>(null)
    var ctrl by mutableStateOf(false)
    var alt by mutableStateOf(false)
    var shift by mutableStateOf(false)
    /** Закреплённые модификаторы не сбрасываются после нажатия. */
    var ctrlLock by mutableStateOf(false)
    var altLock by mutableStateOf(false)
    var shiftLock by mutableStateOf(false)

    @Volatile var shellId = -1
    @Volatile var appCursor = false
    @Volatile var bracketed = false
    @Volatile var mouse = false
    @Volatile var scrollOffset = 0
    @Volatile var cols = 0
    @Volatile var rows = 0
    private val writer = Executors.newSingleThreadExecutor { Thread(it, "nexus-term-write").apply { isDaemon = true } }

    private val openLock = kotlinx.coroutines.sync.Mutex()

    suspend fun open(cols: Int, rows: Int, cw: Int, ch: Int) = openLock.withLock { withContext(Dispatchers.IO) {
        if (shellId >= 0) return@withContext
        try {
            val a = json("id" to conn.id, "cols" to cols, "rows" to rows, "cellW" to cw, "cellH" to ch)
            if (tmux) a.put("command", tmuxCommand(this@TerminalSession.tmuxName))
            if (!tmux && history.isNotEmpty()) a.put("history", history)
            shellId = NativeCore.obj("shell.open", a).getInt("shell")
            this@TerminalSession.cols = cols; this@TerminalSession.rows = rows
        } catch (e: Exception) { failure = e.message; closed = true }
    } }

    fun markClosed() { closed = true }

    /** История для сохранения. Пока оболочка не открыта (или ядро её уже забыло), остаётся прежняя. */
    fun historyText(): String {
        if (tmux) return ""
        val sid = shellId
        if (sid >= 0) runCatching { NativeCore.obj("shell.history", json("shell" to sid)).optString("text") }.getOrNull()?.takeIf { it.isNotEmpty() }?.let { history = it }
        return history
    }

    suspend fun resize(cols: Int, rows: Int, cw: Int, ch: Int) {
        if (shellId < 0 || (cols == this.cols && rows == this.rows)) return
        this.cols = cols; this.rows = rows
        withContext(Dispatchers.IO) { runCatching { NativeCore.obj("shell.resize", json("shell" to shellId, "cols" to cols, "rows" to rows, "cellW" to cw, "cellH" to ch)) } }
    }

    class Status(val closed: Boolean, val version: Long, val title: String, val bell: Int, val clipboard: String?, val exit: Int)

    fun status(): Status {
        val o = NativeCore.obj("shell.status", json("shell" to shellId))
        appCursor = o.optBoolean("appCursor"); bracketed = o.optBoolean("bracketed"); mouse = o.optBoolean("mouse"); scrollOffset = o.optInt("offset")
        return Status(o.optBoolean("closed"), o.optLong("version"), o.optString("title"), o.optInt("bell"), o.str("clipboard"), o.optInt("exit", -1))
    }

    fun snapshot(): ByteArray = NativeCore.raw("shell.snapshot", json("shell" to shellId))
    fun imagePixels(key: Long): ByteArray = NativeCore.raw("shell.image", json("shell" to shellId, "key" to key))
    fun selectedText(c0: Int, r0: Int, c1: Int, r1: Int): String =
        NativeCore.obj("shell.text", json("shell" to shellId, "c0" to c0, "r0" to r0, "c1" to c1, "r1" to r1)).optString("text")

    fun scroll(delta: Int) { if (shellId >= 0) writer.execute { runCatching { scrollOffset = NativeCore.obj("shell.scroll", json("shell" to shellId, "delta" to delta)).optInt("offset") } } }

    /** Щелчок или колесо мыши в клетке экрана: действует, только когда программа на сервере включила мышь. */
    fun mouseEvent(action: String, col: Int, row: Int) {
        if (shellId < 0 || closed) return
        val sid = shellId
        writer.execute { runCatching { NativeCore.obj("shell.mouse", json("shell" to sid, "action" to action, "col" to col, "row" to row)) } }
    }

    fun send(bytes: ByteArray) {
        if (shellId < 0 || closed || bytes.isEmpty()) return
        val sid = shellId
        val back = scrollOffset > 0
        writer.execute {
            runCatching {
                if (back) { NativeCore.obj("shell.scroll", json("shell" to sid, "bottom" to true)); scrollOffset = 0 }
                NativeCore.obj("shell.write", json("shell" to sid, "data" to Base64.encodeToString(bytes, Base64.NO_WRAP)))
            }
        }
    }

    /** Незакреплённые модификаторы действуют на одно нажатие. */
    private fun releaseModifiers() {
        if (!ctrlLock) ctrl = false
        if (!altLock) alt = false
        if (!shiftLock) shift = false
    }

    /** Текст с клавиатуры. `hwCtrl` и `hwAlt` — удерживаемые клавиши физической клавиатуры. */
    fun sendText(text: String, hwCtrl: Boolean = false, hwAlt: Boolean = false) {
        var out = text.toByteArray(Charsets.UTF_8)
        if ((ctrl || hwCtrl) && text.length == 1) {
            val c = text[0]
            val code = when (c) { in 'a'..'z' -> c - 'a' + 1; in 'A'..'Z' -> c - 'A' + 1; '[' -> 27; '\\' -> 28; ']' -> 29; ' ', '@' -> 0; '^' -> 30; '_', '/' -> 31; else -> -1 }
            if (code >= 0) out = byteArrayOf(code.toByte())
        }
        if (alt || hwAlt) out = byteArrayOf(0x1b) + out
        releaseModifiers()
        send(out)
    }

    /** Ctrl+C, Ctrl+D и подобные одним касанием, независимо от залипших модификаторов. */
    fun sendControl(letter: Char) = send(byteArrayOf((letter.lowercaseChar() - 'a' + 1).toByte()))

    /** Специальные клавиши с модификаторами по правилам xterm: CSI 1;m X и CSI n;m ~. */
    fun sendKey(key: Key, hwShift: Boolean = false, hwCtrl: Boolean = false, hwAlt: Boolean = false) {
        val sh = shift || hwShift
        val al = alt || hwAlt
        val mod = 1 + (if (sh) 1 else 0) + (if (al) 2 else 0) + (if (ctrl || hwCtrl) 4 else 0)
        fun letter(c: Char, ss3: Boolean) = if (mod > 1) "\u001b[1;$mod$c" else if (ss3) "\u001bO$c" else "\u001b[$c"
        fun tilde(n: Int) = if (mod > 1) "\u001b[$n;$mod~" else "\u001b[$n~"
        // У этих клавиш нет своей формы с модификаторами: Alt передаётся префиксом ESC.
        fun plain(x: String) = if (al) "\u001b$x" else x
        val s = when (key) {
            Key.Esc -> plain("\u001b")
            Key.Tab -> plain(if (sh) "\u001b[Z" else "\t")
            Key.ShiftTab -> plain("\u001b[Z")
            Key.Enter -> plain("\r")
            Key.Backspace -> plain(if (ctrl || hwCtrl) "\u0008" else "\u007f")
            Key.Up -> letter('A', appCursor); Key.Down -> letter('B', appCursor)
            Key.Right -> letter('C', appCursor); Key.Left -> letter('D', appCursor)
            Key.Home -> letter('H', appCursor); Key.End -> letter('F', appCursor)
            Key.PgUp -> tilde(5); Key.PgDn -> tilde(6); Key.Del -> tilde(3); Key.Ins -> tilde(2)
            Key.F1 -> letter('P', true); Key.F2 -> letter('Q', true); Key.F3 -> letter('R', true); Key.F4 -> letter('S', true)
            Key.F5 -> tilde(15); Key.F6 -> tilde(17); Key.F7 -> tilde(18); Key.F8 -> tilde(19)
            Key.F9 -> tilde(20); Key.F10 -> tilde(21); Key.F11 -> tilde(23); Key.F12 -> tilde(24)
        }
        releaseModifiers()
        send(s.toByteArray())
    }

    /** Переводы строк приводятся к одному виду, управляющие символы удаляются: иначе вставка могла бы
     *  сама закрыть режим вставки (ESC[201~) и выполнить команды. */
    private fun cleanPaste(text: String) = text.replace("\r\n", "\n").replace('\r', '\n')
        .filter { it == '\n' || it == '\t' || !it.isISOControl() }

    /** Нужно ли подтверждение: без режима вставки каждый перевод строки выполняет команду. */
    fun pasteRunsCommands(text: String) = !bracketed && cleanPaste(text).contains('\n')

    fun paste(text: String) {
        val t = cleanPaste(text).replace('\n', '\r')
        send(if (bracketed) "\u001b[200~$t\u001b[201~".toByteArray() else t.toByteArray())
    }

    fun close() {
        closed = true
        val sid = shellId
        if (sid >= 0) { shellId = -1; Thread { runCatching { NativeCore.obj("shell.close", json("shell" to sid)) } }.start() }
        writer.shutdown()
    }

    enum class Key { Esc, Tab, ShiftTab, Enter, Backspace, Up, Down, Left, Right, Home, End, PgUp, PgDn, Del, Ins, F1, F2, F3, F4, F5, F6, F7, F8, F9, F10, F11, F12 }
}
