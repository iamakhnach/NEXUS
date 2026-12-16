package com.nexus.android.ui

import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.nexus.android.AppModel
import com.nexus.android.core.*
import com.nexus.android.data.DataDir
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

class ChatMessage(val role: String, val text: String, val reasoning: String = "", val note: String = "", val failed: Boolean = false)

/** Переписка с одной моделью. Живёт, пока открыто приложение; запрос не прерывается при смене вкладки. */
class ChatState {
    val messages = mutableStateListOf<ChatMessage>()
    var waiting by mutableStateOf(false)
    var draft by mutableStateOf("")
}

private class ModelInfo(val id: String, val name: String, val port: Int, val file: String, val config: String, val problem: String?)
private class ModelStatus(val running: Boolean, val external: Boolean, val ready: Boolean, val loading: Boolean, val log: String)

private suspend fun script(conn: Connection, registry: String, instance: String, action: String): Pair<ExecResult, JSONObject> {
    val o = NativeCore.objIO("ai.script", json("registry" to registry, "instance" to instance, "action" to action))
    return conn.exec(o.getString("command"), 60.0) to o
}

/** Раздел «ИИ»: модели из настроек настольного NEXUS, запуск и остановка, небольшой чат. */
@Composable
fun AIScreen(m: AppModel, conn: Connection) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val serverId = m.openServer?.id ?: return
    val file = remember(serverId) { File(DataDir.root(ctx), "ai-$serverId.json") }
    var registry by remember(serverId) { mutableStateOf<String?>(null) }
    var models by remember { mutableStateOf<List<ModelInfo>>(emptyList()) }
    val status = remember(conn) { mutableStateMapOf<String, ModelStatus>() }
    val busy = remember(conn) { mutableStateMapOf<String, String>() }
    var error by remember { mutableStateOf<String?>(null) }
    var chat by remember { mutableStateOf<ModelInfo?>(null) }
    var confirm by remember { mutableStateOf<Triple<String, String, () -> Unit>?>(null) }

    suspend fun load(text: String) {
        val list = NativeCore.arrIO("ai.models", json("registry" to text)).objects().map {
            ModelInfo(it.getString("id"), it.optString("name"), it.optInt("port"), it.optString("file"), it.optString("config"), it.str("problem"))
        }
        if (list.isEmpty()) throw CoreException("ai", "В настройках нет ни одной модели")
        models = list; registry = text; error = null
    }

    var updated by remember(serverId) { mutableStateOf<Long?>(null) }
    var syncing by remember { mutableStateOf(false) }
    var noCopy by remember(serverId) { mutableStateOf(false) }

    /** Копия настроек, которую настольный NEXUS кладёт на сервер. Пока её нет, остаётся то, что было на телефоне. */
    suspend fun sync() {
        syncing = true
        try {
            val cmd = NativeCore.objIO("ai.registryScript", json()).getString("command")
            val out = conn.exec(cmd, 30.0).stdout
            noCopy = out.startsWith("NONE")
            if (out.startsWith("MTIME|")) {
                val text = out.substringAfter('\n')
                load(text)
                updated = out.substringBefore('\n').substringAfter('|').trim().toLongOrNull()
                withContext(Dispatchers.IO) { file.writeText(text) }
            }
        } catch (e: CancellationException) { throw e } catch (e: Exception) { error = "Не удалось обновить настройки: ${e.message}" }
        finally { syncing = false }
    }

    LaunchedEffect(serverId, conn) {
        if (file.exists()) try { load(file.readText()) } catch (e: CancellationException) { throw e } catch (e: Exception) { error = e.message }
        sync()
    }

    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null) scope.launch {
            try {
                val text = withContext(Dispatchers.IO) { ctx.contentResolver.openInputStream(uri)!!.use { it.readBytes().toString(Charsets.UTF_8) } }
                load(text)
                withContext(Dispatchers.IO) { file.writeText(text) }
            } catch (e: CancellationException) { throw e } catch (e: Exception) { error = "Не удалось прочитать настройки: ${e.message}" }
        }
    }

    suspend fun refresh(model: ModelInfo) {
        val reg = registry ?: return
        if (model.problem != null) return
        val (r, _) = script(conn, reg, model.id, "status")
        val s = NativeCore.objIO("ai.parseStatus", json("output" to r.stdout))
        status[model.id] = ModelStatus(s.optBoolean("running"), s.optBoolean("external"), s.optBoolean("ready"), s.optBoolean("loading"), s.optString("log"))
    }

    LaunchedEffect(conn, registry) {
        while (registry != null) {
            for (model in models) {
                try { refresh(model) } catch (e: CancellationException) { throw e } catch (e: Exception) { error = e.message }
            }
            delay(5000)
        }
    }

    fun start(model: ModelInfo) {
        scope.launch {
            busy[model.id] = "Запуск…"; error = null
            try {
                val (r, _) = script(conn, registry!!, model.id, "start")
                NativeCore.objIO("ai.parseStart", json("output" to r.stdout, "exitCode" to r.exitCode))
                refresh(model)
            } catch (e: CancellationException) { throw e } catch (e: Exception) { error = "${model.name}: ${e.message}" }
            busy.remove(model.id)
        }
    }

    fun stop(model: ModelInfo, force: Boolean) {
        scope.launch {
            busy[model.id] = "Остановка…"; error = null
            try {
                val (r, o) = script(conn, registry!!, model.id, if (force) "kill" else "stop")
                NativeCore.objIO("ai.parseStop", json("output" to r.stdout))
                var waited = 0
                do { delay(1000); waited++; refresh(model) } while (status[model.id]?.running == true && waited < o.optInt("stopTimeout", 30))
                if (status[model.id]?.running == true) {
                    confirm = Triple("Модель не остановилась", "${model.name} не завершилась за $waited с. Остановить принудительно?") { stop(model, true) }
                } else script(conn, registry!!, model.id, "release")
                refresh(model)
            } catch (e: CancellationException) { throw e } catch (e: Exception) { error = "${model.name}: ${e.message}" }
            busy.remove(model.id)
        }
    }

    chat?.let { model ->
        BackHandler { chat = null }
        ChatView(m, conn, registry ?: "", model, onBack = { chat = null })
        return
    }

    Column(Modifier.fillMaxSize()) {
        error?.let { Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.padding(16.dp, 8.dp)) }
        if (registry == null) {
            Column(Modifier.fillMaxSize().padding(28.dp), verticalArrangement = Arrangement.Center, horizontalAlignment = Alignment.CenterHorizontally) {
                Icon(Icons.Default.SmartToy, null, Modifier.size(56.dp), tint = MaterialTheme.colorScheme.primary)
                Spacer(Modifier.height(16.dp))
                Text("Модели ещё не добавлены", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold)
                Spacer(Modifier.height(8.dp))
                Text(if (noCopy) "На сервере ещё нет настроек. Откройте этот сервер в NEXUS на Mac, в разделе AI Studio, и нажмите «Обновить»."
                    else "Настройки берутся с сервера: их туда кладёт NEXUS на Mac.",
                    textAlign = TextAlign.Center, color = MaterialTheme.colorScheme.onSurfaceVariant)
                Spacer(Modifier.height(20.dp))
                Button(onClick = { scope.launch { sync() } }, enabled = !syncing) { Text(if (syncing) "Обновляю…" else "Обновить") }
                TextButton(onClick = { picker.launch(arrayOf("application/json", "application/octet-stream", "text/*")) }) { Text("Выбрать файл вручную") }
            }
        } else LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            item {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Text(updated?.let { "Настройки с Mac от " + SimpleDateFormat("d MMM, HH:mm", Locale("ru")).format(Date(it * 1000)) } ?: "Настройки сохранены на телефоне",
                        Modifier.weight(1f), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    TextButton(onClick = { scope.launch { sync() } }, enabled = !syncing) {
                        Icon(Icons.Default.Refresh, null, Modifier.size(18.dp)); Spacer(Modifier.width(4.dp)); Text(if (syncing) "Обновляю…" else "Обновить")
                    }
                }
            }
            items(models, key = { it.id }) { model ->
                ModelCard(model, status[model.id], busy[model.id],
                    onStart = {
                        val others = models.filter { it.id != model.id && status[it.id]?.running == true }.joinToString { it.name }
                        if (others.isEmpty()) start(model)
                        else confirm = Triple("Уже работает: $others", "Памяти видеокарты может не хватить на вторую модель. Всё равно запустить ${model.name}?") { start(model) }
                    },
                    onStop = { confirm = Triple("Остановить ${model.name}?", "Все, кто сейчас пользуется этой моделью, получат обрыв ответа.") { stop(model, false) } },
                    onChat = { chat = model })
            }
        }
    }
    confirm?.let { (title, text, action) -> ConfirmDialog(title, text) { ok -> confirm = null; if (ok) action() } }
}

@Composable
private fun ModelCard(model: ModelInfo, s: ModelStatus?, busy: String?, onStart: () -> Unit, onStop: () -> Unit, onChat: () -> Unit) {
    val (label, color) = when {
        model.problem != null -> "ошибка настроек" to Bad
        busy != null -> busy to Warn
        s == null -> "проверяю…" to MaterialTheme.colorScheme.outline
        s.running && s.ready -> "работает" to Good
        s.running -> "загружается…" to Warn
        s.external -> "запущена вне NEXUS" to Warn
        else -> "остановлена" to MaterialTheme.colorScheme.outline
    }
    Surface(Modifier.fillMaxWidth(), shape = RoundedCornerShape(18.dp), color = MaterialTheme.colorScheme.surfaceContainer,
        border = BorderStroke(1.dp, if (s?.running == true) Good.copy(alpha = 0.5f) else MaterialTheme.colorScheme.outlineVariant)) {
        Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Text(model.name, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
            Row(verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.size(9.dp).clip(CircleShape).background(color))
                Spacer(Modifier.width(8.dp))
                Text(label, fontSize = 13.sp)
                Spacer(Modifier.width(10.dp))
                Text("порт ${model.port}", fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            Text(model.file, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
            model.problem?.let { Text(it, color = Bad, style = MaterialTheme.typography.bodySmall) }
            if (model.problem == null) Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (s?.running == true) {
                    Button(onClick = onChat, enabled = s.ready && busy == null) { Text("Чат") }
                    OutlinedButton(onClick = onStop, enabled = busy == null) { Text("Остановить") }
                } else Button(onClick = onStart, enabled = busy == null && s != null && !s.external) {
                    Icon(Icons.Default.PlayArrow, null, Modifier.size(18.dp)); Spacer(Modifier.width(4.dp)); Text("Запустить")
                }
            }
            if (busy != null) LinearProgressIndicator(Modifier.fillMaxWidth())
        }
    }
}

@Composable
private fun ChatView(m: AppModel, conn: Connection, registry: String, model: ModelInfo, onBack: () -> Unit) {
    val chat = remember(model.id, m.openServer?.id) { m.chat("${m.openServer?.id}/${model.id}") }
    val list = rememberLazyListState()
    LaunchedEffect(chat.messages.size, chat.waiting) { val n = chat.messages.size + if (chat.waiting) 1 else 0; if (n > 0) list.animateScrollToItem(n - 1) }

    Column(Modifier.fillMaxSize()) {
        Row(Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surface), verticalAlignment = Alignment.CenterVertically) {
            IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "К моделям") }
            Text(model.name, Modifier.weight(1f), fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            IconButton(onClick = { chat.messages.clear() }, enabled = !chat.waiting) { Icon(Icons.Default.DeleteSweep, "Очистить чат") }
        }
        LazyColumn(Modifier.weight(1f).fillMaxWidth(), state = list, contentPadding = PaddingValues(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            items(chat.messages) { Bubble(it) }
            if (chat.waiting) item { Row(verticalAlignment = Alignment.CenterVertically) {
                CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp); Spacer(Modifier.width(10.dp))
                Text("Модель отвечает…", color = MaterialTheme.colorScheme.onSurfaceVariant)
            } }
        }
        Row(Modifier.fillMaxWidth().padding(10.dp), verticalAlignment = Alignment.Bottom) {
            OutlinedTextField(chat.draft, { chat.draft = it }, placeholder = { Text("Сообщение") }, maxLines = 5, shape = RoundedCornerShape(20.dp), modifier = Modifier.weight(1f))
            Spacer(Modifier.width(8.dp))
            FilledIconButton(onClick = { m.sendChat(chat, conn, registry, model.id) }, enabled = !chat.waiting && chat.draft.isNotBlank(), modifier = Modifier.size(52.dp)) {
                Icon(Icons.AutoMirrored.Filled.Send, "Отправить")
            }
        }
    }
}

@Composable
private fun Bubble(msg: ChatMessage) {
    val user = msg.role == "user"
    var showReasoning by remember { mutableStateOf(false) }
    Row(Modifier.fillMaxWidth(), horizontalArrangement = if (user) Arrangement.End else Arrangement.Start) {
        Surface(
            shape = RoundedCornerShape(16.dp), modifier = Modifier.widthIn(max = 320.dp),
            color = if (user) MaterialTheme.colorScheme.primaryContainer else MaterialTheme.colorScheme.surfaceContainerHigh,
        ) {
            Column(Modifier.padding(12.dp, 9.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                if (msg.reasoning.isNotBlank()) {
                    Text(if (showReasoning) "Скрыть рассуждения" else "Показать рассуждения", color = MaterialTheme.colorScheme.primary, fontSize = 12.sp,
                        modifier = Modifier.clickable { showReasoning = !showReasoning })
                    if (showReasoning) Text(msg.reasoning, fontSize = 12.sp, fontStyle = FontStyle.Italic, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                SelectionContainer { Text(msg.text, color = if (msg.failed) Bad else MaterialTheme.colorScheme.onSurface) }
                if (msg.note.isNotEmpty()) Text(msg.note, fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
}

/** Последние сообщения для запроса: команда по SSH ограничена по длине, поэтому старое отбрасывается. */
fun chatHistory(messages: List<ChatMessage>): JSONArray {
    var size = 0
    val tail = messages.filter { !it.failed }.asReversed().takeWhile { size += it.text.length; size <= 24_000 }.asReversed()
    val a = JSONArray()
    tail.forEach { a.put(JSONObject().put("role", it.role).put("content", it.text)) }
    return a
}
