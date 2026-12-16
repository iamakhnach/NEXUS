package com.nexus.android.terminal

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.nexus.android.core.*
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.util.concurrent.Executors

/** Имя сеанса как в настольной версии: у каждой вкладки свой. */
fun newTmuxName() = "nexus-" + java.util.UUID.randomUUID().toString().take(8)

/** Присоединиться к сеансу вкладки или создать его. Имя проверяется: оно попадает в команду оболочки. */
fun tmuxCommand(name: String): String {
    require(name.matches(Regex("[A-Za-z0-9-]+")))
    return "if command -v tmux >/dev/null 2>&1; then exec tmux new-session -A -s $name; else echo 'tmux не установлен на сервере, открываю обычную оболочку'; exec \"\${SHELL:-/bin/sh}\" -l; fi"
}

/** Модификатор: выключен, на одно нажатие, закреплён. */
enum class Modifier3 {
    Off, Once, Locked;
    val on get() = this != Off
    fun next() = when (this) { Off -> Once; Once -> Locked; Locked -> Off }
    fun used() = if (this == Once) Off else this
}

/** Что прокручивает палец: по состоянию терминала, всегда локальную историю или программу на сервере. */
enum class ScrollMode(val title: String) {
    Auto("⇅авто"), History("⇅ист."), App("⇅прогр.");
    fun next() = entries[(ordinal + 1) % entries.size]
}

class PendingPaste(val text: String, val enter: Boolean, val onSent: () -> Unit)

/** Вкладка терминала: оболочка на сервере и состояние ввода. Рисует её TerminalCanvasView. */
class TerminalSession(val conn: Connection, val name: String, val tmux: Boolean, private var history: String = "", tmuxName: String = "") {
    val tmuxName = if (!tmux) "" else tmuxName.ifEmpty { newTmuxName() }
    var title by mutableStateOf(name)
    var closed by mutableStateOf(false)
    var failure by mutableStateOf<String?>(null)
    var ctrl by mutableStateOf(Modifier3.Off)
    var alt by mutableStateOf(Modifier3.Off)
    var shift by mutableStateOf(Modifier3.Off)
    /** Вставка, ожидающая подтверждения пользователя. */
    var pendingPaste by mutableStateOf<PendingPaste?>(null)
    /** Открыт редактор ввода (иначе ввод идёт прямо в терминал). */
    var editorOpen by mutableStateOf(false)
    val draft = Draft()

    @Volatile var shellId = -1
    @Volatile var appCursor = false
    @Volatile var bracketed = false
    @Volatile var mouse = false
    /** На сколько строк экран отмотан от конца истории. */
    var scrollOffset by mutableStateOf(0)
    var scrollMode by mutableStateOf(ScrollMode.Auto)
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
        updateSelection(o)
        appCursor = o.optBoolean("appCursor"); bracketed = o.optBoolean("bracketed"); mouse = o.optBoolean("mouse"); scrollOffset = o.optInt("offset")
        return Status(o.optBoolean("closed"), o.optLong("version"), o.optString("title"), o.optInt("bell"), o.str("clipboard"), o.optInt("exit", -1))
    }

    fun snapshot(): ByteArray = NativeCore.raw("shell.snapshot", json("shell" to shellId))
    fun imagePixels(key: Long): ByteArray = NativeCore.raw("shell.image", json("shell" to shellId, "key" to key))
    /** Есть ли выделение: по нему показываются кнопки копирования. */
    var hasSelection by mutableStateOf(false)
    /** Выделенные участки видимых строк: строка, первый столбец, столбец за последним. */
    var selectionSpans by mutableStateOf<List<IntArray>>(emptyList())
    var searchOpen by mutableStateOf(false)

    fun updateSelection(o: JSONObject) {
        val a = o.optJSONArray("selection")
        hasSelection = a != null
        val next = if (a == null) emptyList() else (0 until a.length()).map { i -> a.getJSONArray(i).let { intArrayOf(it.getInt(0), it.getInt(1), it.getInt(2)) } }
        if (next.size != selectionSpans.size || next.indices.any { !next[it].contentEquals(selectionSpans[it]) }) selectionSpans = next
    }

    private fun command(method: String, args: JSONObject, done: (JSONObject) -> Unit = {}) {
        val sid = shellId
        if (sid >= 0 && !writer.isShutdown) writer.execute { runCatching { done(NativeCore.obj(method, args.put("shell", sid))) } }
    }

    /** Действия: начать 0, продлить 1, снять 2, всё 3. Режим: символы 0, слово 1, строка 2. */
    fun select(action: Int, col: Int = 0, row: Int = 0, mode: Int = 0) =
        command("shell.select", json("action" to action, "col" to col, "row" to row, "mode" to mode))

    fun selectionText(done: (String) -> Unit) = command("shell.selectionText", json()) { done(it.optString("text")) }

    fun find(term: String, forward: Boolean, done: (index: Int, total: Int) -> Unit) =
        command("shell.find", json("term" to term, "forward" to forward)) { done(it.optInt("index"), it.optInt("total")) }

    fun scroll(delta: Int) { if (shellId >= 0) writer.execute { runCatching { scrollOffset = NativeCore.obj("shell.scroll", json("shell" to shellId, "delta" to delta)).optInt("offset") } } }

    fun scrollToBottom() {
        val sid = shellId
        if (sid >= 0) writer.execute { runCatching { NativeCore.obj("shell.scroll", json("shell" to sid, "bottom" to true)); scrollOffset = 0 } }
    }

    /** Щелчок или колесо мыши в клетке экрана: действует, только когда программа на сервере включила мышь. */
    fun mouseEvent(action: String, col: Int, row: Int) {
        if (shellId < 0 || closed) return
        val sid = shellId
        writer.execute { runCatching { NativeCore.obj("shell.mouse", json("shell" to sid, "action" to action, "col" to col, "row" to row)) } }
    }

    /** Все виды ввода идут по одной очереди: иначе клавиши и текст могут поменяться местами. */
    private fun input(method: String, args: JSONObject, done: (JSONObject) -> Unit = {}) {
        if (shellId < 0 || closed) return
        val sid = shellId
        val back = scrollOffset > 0
        writer.execute {
            runCatching {
                if (back) { NativeCore.obj("shell.scroll", json("shell" to sid, "bottom" to true)); scrollOffset = 0 }
                done(NativeCore.obj(method, args.put("shell", sid)))
            }
        }
    }

    private fun modifierBits(): Int = (if (shift.on) 1 else 0) or (if (alt.on) 2 else 0) or (if (ctrl.on) 4 else 0)

    /** Однократные модификаторы действуют на одно нажатие, закреплённые остаются. */
    private fun consumeModifiers(): Int {
        val bits = modifierBits()
        shift = shift.used(); alt = alt.used(); ctrl = ctrl.used()
        return bits
    }

    /** Текст с клавиатуры. Один символ при нажатых модификаторах — это сочетание клавиш. */
    fun sendText(text: String, extra: Int = 0) {
        if (text.isEmpty()) return
        if (text.codePointCount(0, text.length) == 1) {
            var bits = consumeModifiers() or extra
            var char = text
            if (bits and 1 != 0) { char = text.uppercase(); if (bits == 1) bits = 0 }
            if (bits != 0) { input("shell.key", json("name" to char, "mods" to bits)); return }
            input("shell.input", json("text" to char))
        } else input("shell.input", json("text" to text))
    }

    fun sendKey(key: Key, extra: Int = 0) = sendNamed(key.w3c, extra or if (key == Key.ShiftTab) 1 else 0)

    /** Клавиша по имени W3C: `ArrowUp`, `F5`, `Enter`… */
    fun sendNamed(name: String, extra: Int = 0) {
        input("shell.key", json("name" to name, "mods" to (consumeModifiers() or extra)))
    }

    /**
     * Вставка, при `enter` — с нажатием Enter после неё. Опасная вставка (несколько строк без bracketed paste)
     * не уходит без подтверждения.
     */
    fun paste(text: String, force: Boolean = false, enter: Boolean = false, onSent: () -> Unit = {}) {
        if (text.isEmpty()) return
        input("shell.paste", json("text" to text, "force" to force)) {
            if (!it.optBoolean("sent", true)) pendingPaste = PendingPaste(text, enter, onSent)
            else {
                if (enter) NativeCore.obj("shell.key", json("shell" to shellId, "name" to "Enter", "mods" to 0))
                onSent()
            }
        }
    }

    /** Черновик очищается только после того, как текст действительно ушёл. */
    fun sendDraft(enter: Boolean) {
        val text = draft.value.text
        paste(text, enter = enter) { android.os.Handler(android.os.Looper.getMainLooper()).post { if (draft.value.text == text) draft.clear() } }
    }

    fun close() {
        closed = true
        val sid = shellId
        if (sid >= 0) { shellId = -1; Thread { runCatching { NativeCore.obj("shell.close", json("shell" to sid)) } }.start() }
        writer.shutdown()
    }

    enum class Key(val w3c: String) {
        Esc("Escape"), Tab("Tab"), ShiftTab("Tab"), Enter("Enter"), Backspace("Backspace"),
        Up("ArrowUp"), Down("ArrowDown"), Left("ArrowLeft"), Right("ArrowRight"), Home("Home"), End("End"),
        PgUp("PageUp"), PgDn("PageDown"), Del("Delete"), Ins("Insert"),
    }
}
