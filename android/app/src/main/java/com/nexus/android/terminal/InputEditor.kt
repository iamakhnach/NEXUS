package com.nexus.android.terminal

import android.content.ClipboardManager
import android.content.Context
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/** Черновик редактора ввода с отменой и повтором. Живёт во вкладке, поэтому переживает смену режима и вкладки. */
class Draft {
    var value by mutableStateOf(TextFieldValue(""))
        private set
    private val past = ArrayDeque<TextFieldValue>()
    private val future = ArrayDeque<TextFieldValue>()
    var canUndo by mutableStateOf(false); private set
    var canRedo by mutableStateOf(false); private set
    private var lastPush = 0L

    fun edit(next: TextFieldValue) {
        if (next.text != value.text) {
            // Шаг отмены — слово, вставка или пауза, а не каждая буква.
            val now = System.currentTimeMillis()
            val big = kotlin.math.abs(next.text.length - value.text.length) > 1
            val wordEnd = next.text.lastOrNull()?.isWhitespace() == true
            if (past.isEmpty() || big || wordEnd || now - lastPush > 1000) push(value)
            lastPush = now
            future.clear()
        }
        value = next
        refresh()
    }

    fun append(text: String) {
        val v = value
        val t = v.text.replaceRange(v.selection.min, v.selection.max, text)
        edit(TextFieldValue(t, TextRange(v.selection.min + text.length)))
    }

    fun clear() { if (value.text.isNotEmpty()) edit(TextFieldValue("")) }
    fun undo() { past.removeLastOrNull()?.let { future.addLast(value); value = it; refresh() } }
    fun redo() { future.removeLastOrNull()?.let { past.addLast(value); value = it; refresh() } }

    private fun push(v: TextFieldValue) { past.addLast(v); if (past.size > 100) past.removeFirst() }
    private fun refresh() { canUndo = past.isNotEmpty(); canRedo = future.isNotEmpty() }
}

/** Редактор ввода: текст готовится целиком и уходит одной вставкой. Клавиатура обычная, с автокоррекцией и голосом. */
@Composable
fun InputEditor(session: TerminalSession) {
    val ctx = LocalContext.current
    val focus = remember { FocusRequester() }
    val draft = session.draft
    LaunchedEffect(session) { focus.requestFocus() }
    Column(Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surface).padding(horizontal = 6.dp, vertical = 4.dp)) {
        OutlinedTextField(
            value = draft.value,
            onValueChange = { draft.edit(it) },
            modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp, max = 180.dp).focusRequester(focus),
            placeholder = { Text("Команда или запрос агенту", fontSize = 13.sp) },
            textStyle = LocalTextStyle.current.copy(fontFamily = FontFamily.Monospace, fontSize = 14.sp),
            keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = true),
        )
        Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState())) {
            TextButton(onClick = { draft.undo() }, enabled = draft.canUndo) { Text("Отменить") }
            TextButton(onClick = { draft.redo() }, enabled = draft.canRedo) { Text("Повторить") }
            TextButton(onClick = {
                val cm = ctx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                val t = cm.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(ctx)?.toString()
                if (!t.isNullOrEmpty()) draft.append(t)
            }) { Text("Из буфера") }
            TextButton(onClick = { draft.clear() }, enabled = draft.value.text.isNotEmpty()) { Text("Очистить") }
            val ready = draft.value.text.isNotEmpty() && !session.closed
            TextButton(onClick = { session.sendDraft(enter = false) }, enabled = ready) { Text("Без Enter") }
            Button(onClick = { session.sendDraft(enter = true) }, enabled = ready) { Text("Отправить") }
        }
    }
}
