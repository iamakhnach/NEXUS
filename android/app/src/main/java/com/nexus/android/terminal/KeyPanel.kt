package com.nexus.android.terminal

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.widget.Toast
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject

/** Пользовательская команда на панели. */
data class Macro(val label: String, val text: String, val enter: Boolean)

/** Настройки панели: свои команды, вибрация, скрытие. */
class PanelPrefs(context: Context) {
    private val store = context.getSharedPreferences("terminal-panel", Context.MODE_PRIVATE)
    var macros by mutableStateOf(decode(store.getString("macros", null)) ?: emptyList())
        private set
    var haptics by mutableStateOf(store.getBoolean("haptics", true))
        private set
    var hidden by mutableStateOf(store.getBoolean("hidden", false))
        private set
    var page = store.getInt("page", 0)
        set(v) { field = v; store.edit().putInt("page", v).apply() }

    fun save(list: List<Macro>) { macros = list; store.edit().putString("macros", encode(list)).apply() }
    fun toggleHaptics() { haptics = !haptics; store.edit().putBoolean("haptics", haptics).apply() }
    fun toggleHidden() { hidden = !hidden; store.edit().putBoolean("hidden", hidden).apply() }

    companion object {
        fun encode(list: List<Macro>): String = JSONArray().apply {
            list.forEach { put(JSONObject().put("label", it.label).put("text", it.text).put("enter", it.enter)) }
        }.toString()

        /** null — это не список команд. Длина и число записей ограничены: файл может быть чужим. */
        fun decode(json: String?): List<Macro>? = runCatching {
            val a = JSONArray(json!!)
            (0 until minOf(a.length(), 60)).map { i ->
                val o = a.getJSONObject(i)
                Macro(o.getString("label").take(16), o.getString("text").take(4000), o.optBoolean("enter"))
            }
        }.getOrNull()
    }
}

/** Клавиша панели. `repeat` — повторять, пока держат; `hold` — отдельное действие на долгое нажатие. */
private class PanelKey(val label: String, val on: Boolean = false, val repeat: Boolean = false, val hold: (() -> Unit)? = null, val tap: () -> Unit)

private const val PAGES = 6

@Composable
fun KeyPanel(s: TerminalSession, onKeyboard: () -> Unit, onPaste: () -> Unit) {
    val ctx = LocalContext.current
    val prefs = remember { PanelPrefs(ctx.applicationContext) }
    var editing by remember { mutableStateOf<Int?>(null) }

    if (prefs.hidden) {
        Row(Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surface), horizontalArrangement = Arrangement.End) {
            TextButton(onClick = { onKeyboard() }) { Text("⌨") }
            TextButton(onClick = { prefs.toggleHidden() }) { Text("Клавиши ▲") }
        }
        return
    }

    fun key(label: String, k: TerminalSession.Key, repeat: Boolean = false) = PanelKey(label, repeat = repeat) { s.sendKey(k) }
    fun char(c: String) = PanelKey(c, repeat = true) { s.sendText(c) }
    fun ctrl(c: String) = PanelKey("^${c.uppercase()}") { s.sendText(c, extra = 4) }
    fun mod(name: String, state: Modifier3, set: (Modifier3) -> Unit) =
        PanelKey(if (state == Modifier3.Locked) "$name•" else name, on = state.on) { set(state.next()) }

    fun rows(page: Int): List<List<PanelKey>> = when (page) {
        0 -> listOf(
            listOf(key("Esc", TerminalSession.Key.Esc), key("Tab", TerminalSession.Key.Tab, true), mod("Ctrl", s.ctrl) { s.ctrl = it },
                mod("Alt", s.alt) { s.alt = it }, key("Home", TerminalSession.Key.Home), key("↑", TerminalSession.Key.Up, true),
                key("End", TerminalSession.Key.End), key("PgUp", TerminalSession.Key.PgUp, true), key("Del", TerminalSession.Key.Del, true), ctrl("c")),
            listOf(PanelKey("⌨") { s.editorOpen = false; onKeyboard() },
                PanelKey("✎", on = s.editorOpen) { s.editorOpen = !s.editorOpen; if (!s.editorOpen) onKeyboard() },
                mod("Shift", s.shift) { s.shift = it }, key("←", TerminalSession.Key.Left, true), key("↓", TerminalSession.Key.Down, true),
                key("→", TerminalSession.Key.Right, true), key("Ins", TerminalSession.Key.Ins), key("PgDn", TerminalSession.Key.PgDn, true),
                PanelKey("⌄") { prefs.toggleHidden() }, ctrl("d")),
        )
        1 -> listOf(listOf("-", "/", "|", "~", "\\", "_", "$", "&").map(::char), listOf("*", ":", ";", "\"", "'", "`", "#", "!").map(::char))
        2 -> listOf(listOf("{", "}", "[", "]", "(", ")", "<", ">").map(::char), listOf("=", "+", "%", "^", "?", "@", ",", ".").map(::char))
        3 -> (1..12).map { n -> PanelKey("F$n") { s.sendNamed("F$n") } }.chunked(6)
        4 -> listOf(
            listOf(ctrl("c"), ctrl("d"), ctrl("z"), ctrl("l"), ctrl("r"), ctrl("a"), ctrl("e"), PanelKey("⇧Tab") { s.sendKey(TerminalSession.Key.ShiftTab) }),
            listOf(ctrl("w"), ctrl("u"), ctrl("k"), ctrl("b"), ctrl("x"), ctrl("o"), PanelKey("Найти", on = s.searchOpen) { s.searchOpen = !s.searchOpen }, PanelKey("Вставить") { onPaste() }),
        )
        else -> {
            val mine = prefs.macros.mapIndexed { i, m ->
                PanelKey(m.label, hold = { editing = i }) { if (m.enter) s.paste(m.text, enter = true) else s.paste(m.text) }
            }
            val tools = listOf(PanelKey("+") { editing = -1 },
                PanelKey(s.scrollMode.title) { s.scrollMode = s.scrollMode.next() },
                PanelKey("Экспорт") { copyMacros(ctx, prefs) },
                PanelKey("Импорт") { importMacros(ctx, prefs) },
                PanelKey(if (prefs.haptics) "Вибро✓" else "Вибро") { prefs.toggleHaptics() })
            listOf(mine.take(6).ifEmpty { listOf(PanelKey("Добавить команду") { editing = -1 }) }, mine.drop(6).take(2) + tools)
        }
    }

    val pager = rememberPagerState(initialPage = prefs.page.coerceIn(0, PAGES - 1)) { PAGES }
    LaunchedEffect(pager.currentPage) { prefs.page = pager.currentPage }

    Column(Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surface).padding(vertical = 3.dp)) {
        HorizontalPager(pager, Modifier.fillMaxWidth()) { page ->
            Column(Modifier.fillMaxWidth().padding(horizontal = 3.dp), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                rows(page).forEach { row ->
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(3.dp)) {
                        row.forEach { KeyCap(it, prefs.haptics, Modifier.weight(1f)) }
                    }
                }
            }
        }
        Row(Modifier.align(Alignment.CenterHorizontally).padding(top = 3.dp), horizontalArrangement = Arrangement.spacedBy(5.dp)) {
            repeat(PAGES) { i ->
                Box(Modifier.size(5.dp).clip(CircleShape).background(
                    if (i == pager.currentPage) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.surfaceVariant))
            }
        }
    }

    editing?.let { index ->
        MacroDialog(prefs.macros.getOrNull(index), onDismiss = { editing = null },
            onSave = { m -> prefs.save(if (index < 0) prefs.macros + m else prefs.macros.mapIndexed { i, old -> if (i == index) m else old }); editing = null },
            onDelete = if (index < 0) null else ({ prefs.save(prefs.macros.filterIndexed { i, _ -> i != index }); editing = null }))
    }
}

/** Нажатие срабатывает при отпускании: свайп между страницами ничего не вводит. */
@Composable
private fun KeyCap(k: PanelKey, haptics: Boolean, modifier: Modifier) {
    val haptic = LocalHapticFeedback.current
    val current by rememberUpdatedState(k)
    val buzz by rememberUpdatedState(haptics)
    val bg = if (k.on) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.surfaceVariant
    val fg = if (k.on) MaterialTheme.colorScheme.onPrimary else MaterialTheme.colorScheme.onSurfaceVariant
    fun press() { if (buzz) haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove); current.tap() }
    Box(
        modifier.height(40.dp).clip(RoundedCornerShape(7.dp)).background(bg)
            .semantics { contentDescription = k.label; onClick { current.tap(); true } }
            .pointerInput(Unit) {
                coroutineScope {
                    detectTapGestures(onPress = {
                        var held = false
                        val timer = launch {
                            delay(400)
                            held = true
                            val hold = current.hold
                            if (hold != null) { haptic.performHapticFeedback(HapticFeedbackType.LongPress); hold() }
                            else if (current.repeat) while (true) { press(); delay(60) }
                        }
                        val released = tryAwaitRelease()
                        timer.cancel()
                        // Долгое нажатие на обычную клавишу без особого действия остаётся нажатием.
                        if (released && (!held || (current.hold == null && !current.repeat))) press()
                    })
                }
            },
        contentAlignment = Alignment.Center,
    ) { Text(k.label, color = fg, fontSize = if (k.label.length > 4) 10.sp else 13.sp, fontFamily = FontFamily.Monospace, maxLines = 1, overflow = TextOverflow.Ellipsis) }
}

@Composable
private fun MacroDialog(macro: Macro?, onDismiss: () -> Unit, onSave: (Macro) -> Unit, onDelete: (() -> Unit)?) {
    var label by remember { mutableStateOf(macro?.label ?: "") }
    var text by remember { mutableStateOf(macro?.text ?: "") }
    var enter by remember { mutableStateOf(macro?.enter ?: false) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(if (macro == null) "Новая команда" else "Команда") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(label, { label = it.take(16) }, label = { Text("Название на кнопке") }, singleLine = true)
                OutlinedTextField(text, { text = it }, label = { Text("Текст") }, maxLines = 5)
                Row(verticalAlignment = Alignment.CenterVertically) { Checkbox(enter, { enter = it }); Text("Нажать Enter после вставки") }
                Text("Пароли и ключи сюда не записывайте: команды хранятся открытым текстом.", fontSize = 12.sp)
            }
        },
        confirmButton = { TextButton(onClick = { onSave(Macro(label.trim(), text, enter)) }, enabled = label.isNotBlank() && text.isNotEmpty()) { Text("Сохранить") } },
        dismissButton = {
            Row {
                if (onDelete != null) TextButton(onClick = onDelete) { Text("Удалить") }
                TextButton(onClick = onDismiss) { Text("Отмена") }
            }
        },
    )
}

private fun copyMacros(ctx: Context, prefs: PanelPrefs) {
    val cm = ctx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
    cm.setPrimaryClip(ClipData.newPlainText("nexus-macros", PanelPrefs.encode(prefs.macros)))
    Toast.makeText(ctx, "Команды скопированы в буфер", Toast.LENGTH_SHORT).show()
}

/** Импорт добавляет команды из буфера к своим; чужие команды ничего не запускают сами. */
private fun importMacros(ctx: Context, prefs: PanelPrefs) {
    val cm = ctx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
    val list = PanelPrefs.decode(cm.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(ctx)?.toString())
    if (list != null) prefs.save((prefs.macros + list).distinct().take(60))
    Toast.makeText(ctx, if (list != null) "Добавлено команд: ${list.size}" else "В буфере нет списка команд", Toast.LENGTH_SHORT).show()
}
