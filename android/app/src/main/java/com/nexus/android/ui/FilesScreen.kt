package com.nexus.android.ui

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.nexus.android.FileTransfer
import com.nexus.android.Transfers
import com.nexus.android.core.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

private class Upload(val source: Uri, val name: String, val size: Long, val exists: Boolean)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun FilesScreen(conn: Connection) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val sftp = remember(conn) { SftpClient(conn) }
    var path by rememberSaveable(conn.id) { mutableStateOf("") }
    var entries by remember { mutableStateOf<List<RemoteFile>>(emptyList()) }
    var loading by remember { mutableStateOf(true) }
    var error by remember { mutableStateOf<String?>(null) }
    var showHidden by rememberSaveable { mutableStateOf(false) }
    var selected by remember { mutableStateOf<RemoteFile?>(null) }
    var dialog by remember { mutableStateOf<(@Composable () -> Unit)?>(null) }
    var reload by remember { mutableIntStateOf(0) }
    var pendingDownload by remember { mutableStateOf<RemoteFile?>(null) }
    var viewer by remember { mutableStateOf<Pair<String, String>?>(null) }

    LaunchedEffect(conn, path, reload, Transfers.completed) {
        loading = true
        try {
            if (path.isEmpty()) { path = sftp.realpath("."); return@LaunchedEffect }
            entries = sftp.list(path).sortedWith(compareByDescending<RemoteFile> { it.isDir }.thenBy { it.name.lowercase() })
            error = null
        } catch (e: CancellationException) { throw e } catch (e: Exception) { error = e.message }
        loading = false
    }

    fun run(block: suspend () -> Unit) { scope.launch { try { block(); reload++ } catch (e: CancellationException) { throw e } catch (e: Exception) { error = e.message } } }

    val saver = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/octet-stream")) { uri ->
        val f = pendingDownload; pendingDownload = null
        if (uri != null && f != null) Transfers.download(conn.serverId, sftp, ctx.applicationContext.contentResolver, f.path(path), f.name, uri)
    }
    fun send(uploads: List<Upload>, dir: String, overwrite: Boolean) {
        for (u in uploads) {
            val remote = if (dir.endsWith("/")) dir + u.name else "$dir/${u.name}"
            Transfers.upload(conn.serverId, sftp, ctx.applicationContext.contentResolver, u.source, u.name, remote, u.size, overwrite && u.exists)
        }
    }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        if (uris.isEmpty()) return@rememberLauncherForActivityResult
        val dir = path
        scope.launch {
            // Список на экране мог устареть, поэтому занятые имена проверяются на сервере.
            val uploads = uris.map { u ->
                val (name, size) = queryName(ctx, u)
                val exists = try { sftp.stat(if (dir.endsWith("/")) dir + name else "$dir/$name"); true }
                    catch (e: CancellationException) { throw e } catch (e: Exception) { false }
                Upload(u, name, size, exists)
            }
            val (taken, free) = uploads.partition { it.exists }
            send(free, dir, false)
            if (taken.isNotEmpty()) {
                dialog = { ConfirmDialog("Заменить файлы на сервере?", "Уже существуют: " + taken.joinToString { it.name }) { ok ->
                    dialog = null; if (ok) send(taken, dir, true) } }
            }
        }
    }

    Scaffold(
        floatingActionButton = {
            Column(horizontalAlignment = Alignment.End, verticalArrangement = Arrangement.spacedBy(8.dp)) {
                SmallFloatingActionButton(onClick = {
                    dialog = { TextDialog("Новая папка", "Имя", "", onDone = { n -> dialog = null; if (!n.isNullOrBlank()) run { sftp.mkdir(if (path.endsWith("/")) path + n else "$path/$n") } }) }
                }) { Icon(Icons.Default.CreateNewFolder, "Новая папка") }
                FloatingActionButton(onClick = { picker.launch(arrayOf("*/*")) }) { Icon(Icons.Default.Upload, "Загрузить на сервер") }
            }
        },
        containerColor = MaterialTheme.colorScheme.background,
    ) { pad ->
        Column(Modifier.padding(pad).fillMaxSize()) {
            // Путь
            Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                TextButton(onClick = { path = "/" }) { Text("/") }
                val parts = path.split("/").filter { it.isNotEmpty() }
                parts.forEachIndexed { i, p ->
                    Text("›")
                    TextButton(onClick = { path = "/" + parts.take(i + 1).joinToString("/") }) { Text(p) }
                }
                Spacer(Modifier.width(8.dp))
                FilterChip(showHidden, { showHidden = !showHidden }, { Text("скрытые") })
                IconButton(onClick = { reload++ }) { Icon(Icons.Default.Refresh, "Обновить") }
            }
            if (loading) LinearProgressIndicator(Modifier.fillMaxWidth())
            error?.let { Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.padding(12.dp)) }
            for (t in Transfers.list.filter { it.serverId == conn.serverId }) TransferRow(t) { Transfers.list.remove(t) }
            LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(8.dp, 0.dp, 8.dp, 140.dp)) {
                if (path != "/" && path.isNotEmpty()) item {
                    FileRow(Icons.Default.ArrowUpward, "..", "На уровень выше") { path = path.trimEnd('/').substringBeforeLast('/', "/").ifEmpty { "/" } }
                }
                items(entries.filter { showHidden || !it.name.startsWith(".") }, key = { it.name }) { f ->
                    val sub = (if (f.isDir) "" else fmtBytes(f.size) + " · ") + dateOf(f.mtime) + " · " + modeStr(f)
                    FileRow(if (f.isDir) Icons.Default.Folder else if (f.isLink) Icons.Default.Link else Icons.Default.Description, f.name, sub,
                        onLong = { selected = f }) {
                        if (f.isDir) path = f.path(path) else selected = f
                    }
                }
            }
        }
    }

    selected?.let { f ->
        ModalBottomSheet(onDismissRequest = { selected = null }) {
            Column(Modifier.padding(horizontal = 16.dp).padding(bottom = 24.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(f.name, style = MaterialTheme.typography.titleMedium)
                Text(f.path(path), style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace)
                if (!f.isDir) {
                    Action("Скачать на устройство") { selected = null; pendingDownload = f; saver.launch(f.name) }
                    Action("Просмотреть как текст") {
                        selected = null
                        scope.launch {
                            try { val t = sftp.readText(f.path(path)); viewer = f.name to (if (t.binary) "Бинарный файл: просмотр как текст недоступен" else t.text + if (t.truncated) "\n\n… показано первые 512 КБ" else "") }
                            catch (e: CancellationException) { throw e } catch (e: Exception) { error = e.message }
                        }
                    }
                }
                Action("Переименовать") {
                    selected = null
                    dialog = { TextDialog("Переименовать", "Новое имя", f.name, onDone = { n -> dialog = null; if (!n.isNullOrBlank() && n != f.name) run { sftp.rename(f.path(path), (if (path.endsWith("/")) path else "$path/") + n) } }) }
                }
                Action("Права доступа") {
                    selected = null
                    dialog = { TextDialog("Права (восьмеричные)", "например 644", "%o".format(f.mode), onDone = { n -> dialog = null; n?.toIntOrNull(8)?.let { m -> run { sftp.chmod(f.path(path), m) } } }) }
                }
                Action("Удалить", danger = true) {
                    selected = null
                    dialog = { ConfirmDialog("Удалить «${f.name}»?", if (f.isDir) "Папка и всё внутри неё будут удалены без возможности восстановления." else "Файл будет удалён без возможности восстановления.") { ok ->
                        dialog = null; if (ok) run { sftp.delete(f.path(path), recursive = true) } } }
                }
            }
        }
    }
    dialog?.invoke()
    viewer?.let { (name, text) ->
        AlertDialog(onDismissRequest = { viewer = null }, title = { Text(name) },
            text = { Text(text, fontFamily = FontFamily.Monospace, fontSize = 11.sp, modifier = Modifier.verticalScroll(rememberScrollState())) },
            confirmButton = { TextButton(onClick = { viewer = null }) { Text("Закрыть") } })
    }
}

@Composable
private fun FileRow(icon: androidx.compose.ui.graphics.vector.ImageVector, name: String, sub: String, onLong: (() -> Unit)? = null, onClick: () -> Unit) {
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp)).clickable { onClick() }.padding(horizontal = 8.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(icon, null, tint = MaterialTheme.colorScheme.primary)
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Text(name, maxLines = 1)
            Text(sub, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
        }
        if (onLong != null) IconButton(onClick = onLong) { Icon(Icons.Default.MoreVert, "Действия") }
    }
}

@Composable
private fun Action(text: String, danger: Boolean = false, onClick: () -> Unit) {
    TextButton(onClick = onClick, modifier = Modifier.fillMaxWidth()) {
        Text(text, color = if (danger) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface, modifier = Modifier.fillMaxWidth())
    }
}

@Composable
private fun TransferRow(t: FileTransfer, onDismiss: () -> Unit) {
    Column(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp).clip(RoundedCornerShape(8.dp)).background(MaterialTheme.colorScheme.surfaceVariant).padding(10.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(t.title, Modifier.weight(1f), maxLines = 1)
            if (t.finished) TextButton(onClick = onDismiss) { Text("Скрыть") } else TextButton(onClick = { t.job?.cancel() }) { Text("Отмена") }
        }
        if (t.error != null) Text(t.error!!, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
        else if (t.finished) Text("Готово", color = Good, style = MaterialTheme.typography.bodySmall)
        else {
            if (t.total > 0) LinearProgressIndicator(progress = { (t.done.toFloat() / t.total).coerceIn(0f, 1f) }, modifier = Modifier.fillMaxWidth()) else LinearProgressIndicator(Modifier.fillMaxWidth())
            Text("${fmtBytes(t.done)}" + if (t.total > 0) " из ${fmtBytes(t.total)}" else "", style = MaterialTheme.typography.bodySmall)
        }
    }
}

@Composable
fun TextDialog(title: String, label: String, initial: String, onDone: (String?) -> Unit) {
    var v by remember { mutableStateOf(initial) }
    AlertDialog(onDismissRequest = { onDone(null) }, title = { Text(title) },
        text = { OutlinedTextField(v, { v = it }, label = { Text(label) }, singleLine = true) },
        confirmButton = { TextButton(onClick = { onDone(v) }) { Text("ОК") } },
        dismissButton = { TextButton(onClick = { onDone(null) }) { Text("Отмена") } })
}

@Composable
fun ConfirmDialog(title: String, text: String, onDone: (Boolean) -> Unit) {
    AlertDialog(onDismissRequest = { onDone(false) }, title = { Text(title) }, text = { Text(text) },
        confirmButton = { TextButton(onClick = { onDone(true) }) { Text("Да", color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton(onClick = { onDone(false) }) { Text("Отмена") } })
}

private fun queryName(ctx: Context, uri: Uri): Pair<String, Long> {
    ctx.contentResolver.query(uri, null, null, null, null)?.use { c ->
        if (c.moveToFirst()) {
            val n = c.getColumnIndex(OpenableColumns.DISPLAY_NAME); val s = c.getColumnIndex(OpenableColumns.SIZE)
            return (if (n >= 0) c.getString(n) else "file") to (if (s >= 0) c.getLong(s) else 0L)
        }
    }
    return "file" to 0L
}

private fun dateOf(sec: Long) = if (sec <= 0) "" else SimpleDateFormat("dd.MM.yy HH:mm", Locale.getDefault()).format(Date(sec * 1000))

private fun modeStr(f: RemoteFile): String {
    val m = f.mode
    fun tri(x: Int) = (if (x and 4 != 0) "r" else "-") + (if (x and 2 != 0) "w" else "-") + (if (x and 1 != 0) "x" else "-")
    return (if (f.isDir) "d" else if (f.isLink) "l" else "-") + tri(m shr 6 and 7) + tri(m shr 3 and 7) + tri(m and 7)
}
