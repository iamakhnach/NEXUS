package com.nexus.android.terminal

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Bitmap
import android.os.Build
import android.widget.Toast
import com.nexus.android.data.Settings
import com.nexus.android.ui.WhileVisible
import android.os.VibrationEffect
import android.os.Vibrator
import android.view.View
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import com.nexus.android.core.NativeCore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.nio.ByteBuffer
import java.nio.ByteOrder

@Composable
fun TerminalScreen(session: TerminalSession, modifier: Modifier = Modifier) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    var view by remember { mutableStateOf<TerminalCanvasView?>(null) }
    val clipboard = remember { ctx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager }

    // Опрос ядра: обновляем экран только когда изменилась версия.
    WhileVisible(session, view) {
        val v = view ?: return@WhileVisible
        var lastVersion = -1L
        var lastBell = 0
        while (true) {
            if (session.shellId < 0) { delay(100); if (session.closed) break else continue }
            val result = withContext(Dispatchers.IO) {
                runCatching {
                    val st = session.status()
                    var snap: Snapshot? = null
                    if (st.version != lastVersion || lastVersion < 0) {
                        snap = Snapshot.parse(session.snapshot())
                        snap?.images?.forEach { p ->
                            val key = "${p.key}:${p.gen}"
                            if (!v.hasBitmap(key)) decodePixels(session.imagePixels(p.key))?.let { v.putBitmap(key, it) }
                        }
                    }
                    st to snap
                }
            }.getOrNull()
            if (result != null) {
                val (st, snap) = result
                if (snap != null) { v.setSnapshot(snap); lastVersion = st.version }
                if (st.title.isNotEmpty() && st.title != session.title) session.title = st.title
                if (st.bell != lastBell) { if (lastBell != 0) vibrate(ctx); lastBell = st.bell }
                st.clipboard?.let {
                    if (Settings(ctx).clipboardWrite) {
                        clipboard.setPrimaryClip(ClipData.newPlainText("terminal", it))
                        // С Android 13 о записи в буфер сообщает сама система.
                        if (Build.VERSION.SDK_INT < 33) Toast.makeText(ctx, "Сервер скопировал текст в буфер обмена", Toast.LENGTH_SHORT).show()
                    }
                }
                if (st.closed && !session.closed) { session.markClosed() }
            }
            delay(if (session.closed) 400 else 40)
        }
    }

    session.pendingPaste?.let { p ->
        val lines = p.text.count { it == '\n' } + 1
        AlertDialog(
            onDismissRequest = { session.pendingPaste = null },
            title = { Text(if (lines > 1) "Вставить $lines строк?" else "Вставить текст с управляющими кодами?") },
            text = { Text("Строки могут выполниться как команды сразу после вставки.\n\n" + p.text.take(400), fontFamily = FontFamily.Monospace, fontSize = 12.sp) },
            confirmButton = { TextButton(onClick = { session.pendingPaste = null; session.paste(p.text, force = true, enter = p.enter, onSent = p.onSent) }) { Text("Вставить") } },
            dismissButton = { TextButton(onClick = { session.pendingPaste = null }) { Text("Отмена") } },
        )
    }

    Column(modifier.fillMaxSize()) {
        Box(Modifier.weight(1f).fillMaxWidth().background(Color(0xFF0B0E14))) {
            AndroidView(
                modifier = Modifier.fillMaxSize().padding(start = 8.dp, end = 4.dp, top = 6.dp, bottom = 4.dp).clipToBounds(),
                factory = { c ->
                    TerminalCanvasView(c).also { tv ->
                        tv.session = session
                        var resizing: Job? = null
                        tv.onGeometry = { cols, rows, cw, ch ->
                            // Клавиатура и редактор меняют высоту плавно: на сервер уходит только последний размер.
                            resizing?.cancel()
                            resizing = scope.launch {
                                if (session.shellId >= 0) delay(150)
                                // Отменить можно только ожидание: начатое открытие и изменение размера доводятся до конца.
                                scope.launch {
                                    if (session.shellId < 0 && !session.closed) session.open(cols, rows, cw, ch)
                                    session.resize(cols, rows, cw, ch)
                                }
                            }
                        }
                        view = tv
                    }
                },
                update = { it.session = session; it.setSelection(session.selectionSpans) },
            )
            if (session.closed) {
                Surface(Modifier.align(Alignment.TopCenter).padding(8.dp), shape = RoundedCornerShape(8.dp), color = MaterialTheme.colorScheme.errorContainer) {
                    Text(session.failure ?: "Сеанс завершён", Modifier.padding(horizontal = 12.dp, vertical = 6.dp), color = MaterialTheme.colorScheme.onErrorContainer, fontSize = 13.sp)
                }
            }
            if (session.scrollOffset > 0) {
                SmallFloatingActionButton(
                    onClick = { session.scrollToBottom() },
                    modifier = Modifier.align(Alignment.BottomEnd).padding(10.dp),
                ) { Text("↓ ${session.scrollOffset}", Modifier.padding(horizontal = 8.dp), fontSize = 12.sp) }
            }
            fun withSelection(use: (String) -> Unit) = session.selectionText { text ->
                view?.post { if (text.isNotEmpty()) use(text); view?.clearSelection() }
            }
            if (session.hasSelection && !session.searchOpen) {
                Row(
                    Modifier.align(Alignment.TopEnd).padding(8.dp).clip(RoundedCornerShape(10.dp)).background(MaterialTheme.colorScheme.surfaceVariant).padding(4.dp),
                ) {
                    TextButton(onClick = { withSelection { clipboard.setPrimaryClip(ClipData.newPlainText("terminal", it)) } }) { Text("Копировать") }
                    TextButton(onClick = { withSelection { session.paste(it) } }) { Text("Вставить") }
                    TextButton(onClick = { session.select(3) }) { Text("Всё") }
                    TextButton(onClick = { view?.clearSelection() }) { Text("Отмена") }
                }
            }
            if (session.searchOpen) SearchBar(session, Modifier.align(Alignment.TopCenter)) { session.searchOpen = false; view?.clearSelection() }
        }
        if (session.editorOpen) InputEditor(session)
        KeyPanel(session, onKeyboard = { view?.showKeyboard() }, onPaste = {
            val t = clipboard.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(ctx)?.toString()
            if (!t.isNullOrEmpty()) session.paste(t)
        })
    }
}

@Composable
private fun SearchBar(session: TerminalSession, modifier: Modifier, onClose: () -> Unit) {
    var term by remember { mutableStateOf("") }
    var found by remember { mutableStateOf<String?>(null) }
    fun find(forward: Boolean) {
        if (term.isNotEmpty()) session.find(term, forward) { i, total -> found = if (total == 0) "нет" else "$i/$total" }
    }
    Row(
        modifier.fillMaxWidth().padding(8.dp).clip(RoundedCornerShape(10.dp)).background(MaterialTheme.colorScheme.surfaceVariant).padding(horizontal = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        OutlinedTextField(
            term, { term = it; found = null }, Modifier.weight(1f), singleLine = true,
            placeholder = { Text("Поиск по истории", fontSize = 13.sp) },
            // Сначала ищем вверх: в терминале нужное обычно выше.
            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search), keyboardActions = KeyboardActions(onSearch = { find(false) }),
        )
        Text(found ?: "", Modifier.padding(horizontal = 6.dp), fontSize = 12.sp)
        TextButton(onClick = { find(false) }) { Text("↑") }
        TextButton(onClick = { find(true) }) { Text("↓") }
        TextButton(onClick = onClose) { Text("✕") }
    }
}

private fun vibrate(ctx: Context) {
    val v = ctx.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator ?: return
    if (Build.VERSION.SDK_INT >= 26) v.vibrate(VibrationEffect.createOneShot(40, VibrationEffect.DEFAULT_AMPLITUDE)) else @Suppress("DEPRECATION") v.vibrate(40)
}

/** Пиксели от ядра: w u32 | h u32 | RGBA. */
private fun decodePixels(b: ByteArray): Bitmap? {
    if (b.size < 8) return null
    val bb = ByteBuffer.wrap(b).order(ByteOrder.LITTLE_ENDIAN)
    val w = bb.int; val h = bb.int
    if (w <= 0 || h <= 0 || w.toLong() * h > 64_000_000L || b.size < 8 + w * h * 4) return null
    val px = IntArray(w * h)
    var o = 8
    for (i in px.indices) {
        val r = b[o].toInt() and 0xFF; val g = b[o + 1].toInt() and 0xFF; val bl = b[o + 2].toInt() and 0xFF; val a = b[o + 3].toInt() and 0xFF
        px[i] = (a shl 24) or (r shl 16) or (g shl 8) or bl
        o += 4
    }
    return Bitmap.createBitmap(px, w, h, Bitmap.Config.ARGB_8888)
}
