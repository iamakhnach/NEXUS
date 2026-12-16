package com.nexus.android.terminal

import androidx.compose.foundation.verticalScroll
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Bitmap
import android.os.Build
import android.widget.Toast
import com.nexus.android.data.Settings
import android.os.VibrationEffect
import android.os.Vibrator
import android.view.View
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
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
import com.nexus.android.ui.WhileVisible
import com.nexus.android.core.NativeCore
import kotlinx.coroutines.Dispatchers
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
    var selected by remember { mutableStateOf<String?>(null) }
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

    var pending by remember(session) { mutableStateOf<String?>(null) }
    fun paste(text: String) { if (session.pasteRunsCommands(text)) pending = text else session.paste(text) }
    pending?.let { text ->
        AlertDialog(
            onDismissRequest = { pending = null },
            title = { Text("Вставить несколько строк?") },
            text = {
                Column(Modifier.heightIn(max = 260.dp).verticalScroll(rememberScrollState())) {
                    Text("Каждая строка сразу выполнится на сервере.")
                    Text(text.take(2000), Modifier.padding(top = 8.dp), fontFamily = FontFamily.Monospace, fontSize = 12.sp)
                }
            },
            confirmButton = { TextButton(onClick = { session.paste(text); pending = null }) { Text("Вставить") } },
            dismissButton = { TextButton(onClick = { pending = null }) { Text("Отмена") } },
        )
    }

    Column(modifier.fillMaxSize()) {
        Box(Modifier.weight(1f).fillMaxWidth().background(Color(0xFF0B0E14))) {
            AndroidView(
                modifier = Modifier.fillMaxSize().padding(start = 8.dp, end = 4.dp, top = 6.dp, bottom = 4.dp).clipToBounds(),
                factory = { c ->
                    TerminalCanvasView(c).also { tv ->
                        tv.session = session
                        tv.onGeometry = { cols, rows, cw, ch ->
                            scope.launch {
                                if (session.shellId < 0 && !session.closed) session.open(cols, rows, cw, ch) else session.resize(cols, rows, cw, ch)
                            }
                        }
                        tv.onSelection = { selected = it }
                        view = tv
                    }
                },
                update = { it.session = session },
            )
            if (session.closed) {
                Surface(Modifier.align(Alignment.TopCenter).padding(8.dp), shape = RoundedCornerShape(8.dp), color = MaterialTheme.colorScheme.errorContainer) {
                    Text(session.failure ?: "Сеанс завершён", Modifier.padding(horizontal = 12.dp, vertical = 6.dp), color = MaterialTheme.colorScheme.onErrorContainer, fontSize = 13.sp)
                }
            }
            selected?.let { text ->
                Row(
                    Modifier.align(Alignment.TopEnd).padding(8.dp).clip(RoundedCornerShape(10.dp)).background(MaterialTheme.colorScheme.surfaceVariant).padding(4.dp),
                ) {
                    TextButton(onClick = { clipboard.setPrimaryClip(ClipData.newPlainText("terminal", text)); view?.clearSelection() }) { Text("Копировать") }
                    TextButton(onClick = { paste(text); view?.clearSelection() }) { Text("Вставить") }
                    TextButton(onClick = { view?.clearSelection() }) { Text("Отмена") }
                }
            }
        }
        ExtraKeys(session, onKeyboard = { view?.showKeyboard() }, onPaste = {
            val t = clipboard.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(ctx)?.toString()
            if (!t.isNullOrEmpty()) paste(t)
        })
    }
}

@Composable
private fun ExtraKeys(s: TerminalSession, onKeyboard: () -> Unit, onPaste: () -> Unit) {
    var functions by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surface)) {
        if (functions) KeyRow {
            TerminalSession.Key.entries.filter { it.name.matches(Regex("F\\d+")) }.forEach { k -> K(k.name) { s.sendKey(k) } }
            K("Ins") { s.sendKey(TerminalSession.Key.Ins) }
            K("Del") { s.sendKey(TerminalSession.Key.Del) }
        }
        KeyRow {
            K("⌨") { onKeyboard() }
            K("Esc") { s.sendKey(TerminalSession.Key.Esc) }
            K("Tab") { s.sendKey(TerminalSession.Key.Tab) }
            Modifier3("Ctrl", s.ctrl, s.ctrlLock) { on, lock -> s.ctrl = on; s.ctrlLock = lock }
            Modifier3("Alt", s.alt, s.altLock) { on, lock -> s.alt = on; s.altLock = lock }
            Modifier3("Shift", s.shift, s.shiftLock) { on, lock -> s.shift = on; s.shiftLock = lock }
            K("^C") { s.sendControl('c') }
            K("^D") { s.sendControl('d') }
            K("^Z") { s.sendControl('z') }
            K("←") { s.sendKey(TerminalSession.Key.Left) }
            K("↑") { s.sendKey(TerminalSession.Key.Up) }
            K("↓") { s.sendKey(TerminalSession.Key.Down) }
            K("→") { s.sendKey(TerminalSession.Key.Right) }
            K("Fn", on = functions) { functions = !functions }
            K("Home") { s.sendKey(TerminalSession.Key.Home) }
            K("End") { s.sendKey(TerminalSession.Key.End) }
            K("PgUp") { s.sendKey(TerminalSession.Key.PgUp) }
            K("PgDn") { s.sendKey(TerminalSession.Key.PgDn) }
            for (c in listOf("-", "/", "|", "~", "\\", "_", "$", "&", "*", ":", ";", "\"", "'")) K(c) { s.sendText(c) }
            K("Вставить") { onPaste() }
        }
    }
}

@Composable
private fun KeyRow(content: @Composable () -> Unit) {
    Row(
        Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 4.dp, vertical = 3.dp),
        horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) { content() }
}

/** Касания по кругу: на одно нажатие → закреплён (•) → выключен. */
@Composable
private fun Modifier3(label: String, on: Boolean, locked: Boolean, set: (Boolean, Boolean) -> Unit) {
    K(if (locked) "$label •" else label, on = on) {
        when { !on -> set(true, false); !locked -> set(true, true); else -> set(false, false) }
    }
}

@Composable
private fun K(label: String, on: Boolean = false, onClick: () -> Unit) {
    val bg = if (on) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.surfaceVariant
    val fg = if (on) MaterialTheme.colorScheme.onPrimary else MaterialTheme.colorScheme.onSurfaceVariant
    Box(
        Modifier.defaultMinSize(minWidth = 42.dp).height(36.dp).clip(RoundedCornerShape(8.dp)).background(bg).clickable { onClick() }.padding(horizontal = 10.dp),
        contentAlignment = Alignment.Center,
    ) { Text(label, color = fg, fontSize = 14.sp, fontFamily = FontFamily.Monospace) }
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
