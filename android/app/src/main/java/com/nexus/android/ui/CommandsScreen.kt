package com.nexus.android.ui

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
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.nexus.android.AppModel
import com.nexus.android.core.*
import com.nexus.android.data.DataDir
import com.nexus.android.terminal.TerminalSession
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID

private class Cmd(val o: JSONObject) {
    val id: String get() = o.optString("id")
    val name: String get() = o.optString("name")
    val desc: String get() = o.optString("description")
    val category: String get() = o.optString("category")
    val text: String get() = o.optString("text")
    val sudo: Boolean get() = o.optBoolean("sudo")
    val confirm: Boolean get() = o.optBoolean("confirm")
    val target: String get() = o.optString("target", "background")
    val params: List<JSONObject> get() = o.optJSONArray("params")?.objects() ?: emptyList()
    val custom: Boolean get() = o.optBoolean("custom")
}

private val categoryTitles = mapOf("system" to "Система", "monitoring" to "Мониторинг", "network" to "Сеть", "disks" to "Диски", "gpu" to "Видеокарты",
    "docker" to "Docker", "services" to "Службы", "users" to "Пользователи", "maintenance" to "Обслуживание", "custom" to "Мои")

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CommandsScreen(m: AppModel, conn: Connection, openTerminal: () -> Unit) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val file = remember { File(DataDir.root(ctx), "commands-android.json") }
    var custom by remember { mutableStateOf<List<Cmd>>(emptyList()) }
    var defaults by remember { mutableStateOf<List<Cmd>>(emptyList()) }
    var query by remember { mutableStateOf("") }
    var category by rememberSaveable { mutableStateOf("all") }
    var pending by remember { mutableStateOf<Cmd?>(null) }          // нужны параметры или подтверждение
    var editing by remember { mutableStateOf<Cmd?>(null) }
    var result by remember { mutableStateOf<Triple<String, String, Boolean>?>(null) }
    var running by remember { mutableStateOf(false) }
    var askPassword by remember { mutableStateOf<(suspend (String) -> Unit)?>(null) }

    LaunchedEffect(Unit) {
        defaults = withContext(Dispatchers.IO) { NativeCore.arr("cmd.defaults").objects().map { Cmd(it) } }
        custom = withContext(Dispatchers.IO) { runCatching { JSONArray(file.readText()).objects().map { Cmd(it) } }.getOrDefault(emptyList()) }
    }
    fun saveCustom(list: List<Cmd>) { custom = list; val a = JSONArray(); list.forEach { a.put(it.o) }; file.writeText(a.toString()) }

    suspend fun terminalFor(): TerminalSession {
        val t = m.terminals.firstOrNull { it.conn === conn && !it.closed } ?: TerminalSession(conn, "Терминал", false).also { m.terminals.add(it) }
        m.currentTab = m.terminals.filter { it.conn === conn }.indexOf(t)
        return t
    }

    /** Подставляет параметры (с экранированием), показывает результат или отправляет в терминал. */
    fun execute(c: Cmd, values: Map<String, String>, inTerminal: Boolean, password: String? = null) {
        scope.launch {
            running = true
            try {
                val text = NativeCore.objIO("cmd.render", json("text" to c.text, "values" to JSONObject(values))).getString("text")
                if (inTerminal) {
                    val t = terminalFor()
                    openTerminal()
                    var waited = 0
                    while (t.shellId < 0 && !t.closed && waited < 50) { kotlinx.coroutines.delay(100); waited++ }
                    t.paste(text.trimEnd(), force = true); t.sendNamed("Enter")
                } else {
                    val r = if (c.sudo || NativeCore.objIO("cmd.safety", json("text" to text)).optBoolean("sudo")) conn.runPrivileged(text, password, 120.0)
                    else conn.exec(NativeCore.objIO("admin.plainCommand", json("script" to text)).getString("command"), 120.0)
                    val out = (r.stdout + (if (r.stderr.isNotBlank()) "\n" + r.stderr else "")).ifBlank { "(пустой вывод)" }
                    result = Triple(c.name, out + if (r.timedOut) "\n\n— превышено время ожидания" else if (r.truncated) "\n\n— вывод обрезан" else "", r.ok)
                }
            } catch (e: NeedsPassword) { askPassword = { pw -> execute(c, values, inTerminal, pw) }
            } catch (e: WrongPassword) { result = Triple(c.name, e.message ?: "", false); askPassword = { pw -> execute(c, values, inTerminal, pw) }
            } catch (e: CancellationException) { throw e } catch (e: Exception) { result = Triple(c.name, e.message ?: "Ошибка", false) }
            running = false
        }
    }

    val all = remember(defaults, custom) { custom.map { Cmd(JSONObject(it.o.toString()).put("category", "custom")) } + defaults }
    val shown = remember(all, query, category) {
        val q = query.trim().lowercase()
        all.filter { (category == "all" || it.category == category) && (q.isEmpty() || it.name.lowercase().contains(q) || it.text.lowercase().contains(q) || it.desc.lowercase().contains(q)) }
    }
    val cats = remember(all) { listOf("all") + all.map { it.category }.distinct() }

    Scaffold(
        floatingActionButton = { FloatingActionButton(onClick = { editing = Cmd(JSONObject().put("id", UUID.randomUUID().toString()).put("name", "").put("text", "").put("custom", true).put("category", "custom").put("params", JSONArray())) }) { Icon(Icons.Default.Add, "Новая команда") } },
        containerColor = MaterialTheme.colorScheme.background,
    ) { pad ->
        Column(Modifier.padding(pad).fillMaxSize()) {
            OutlinedTextField(query, { query = it }, singleLine = true, placeholder = { Text("Поиск команд") }, leadingIcon = { Icon(Icons.Default.Search, null) }, modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp))
            Row(Modifier.padding(horizontal = 12.dp, vertical = 4.dp).horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                for (c in cats) FilterChip(category == c, { category = c }, { Text(if (c == "all") "Все" else categoryTitles[c] ?: c) })
            }
            if (running) LinearProgressIndicator(Modifier.fillMaxWidth())
            LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(12.dp, 4.dp, 12.dp, 96.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                items(shown, key = { it.id + it.custom }) { c ->
                    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp)).background(MaterialTheme.colorScheme.surface).clickable { pending = c }.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text(c.name, fontWeight = FontWeight.Medium)
                            if (c.desc.isNotBlank()) Text(c.desc, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            Text(c.text.lines().first().take(80), fontFamily = FontFamily.Monospace, fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
                        }
                        if (c.custom) IconButton(onClick = { editing = c }) { Icon(Icons.Default.Edit, "Изменить") }
                        Icon(Icons.Default.PlayArrow, null, tint = MaterialTheme.colorScheme.primary)
                    }
                }
            }
        }
    }

    pending?.let { c -> RunDialog(c, onDismiss = { pending = null }) { values, inTerminal -> pending = null; execute(c, values, inTerminal) } }
    editing?.let { c ->
        EditCommand(c, onDismiss = { editing = null }, onDelete = { saveCustom(custom.filter { it.id != c.id }); editing = null }) { saved ->
            saveCustom(custom.filter { it.id != saved.id } + saved); editing = null
        }
    }
    result?.let { (title, text, ok) ->
        AlertDialog(onDismissRequest = { result = null }, title = { Text(title, color = if (ok) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.error) },
            text = { Text(text, fontFamily = FontFamily.Monospace, fontSize = 11.sp, modifier = Modifier.verticalScroll(rememberScrollState())) },
            confirmButton = { TextButton(onClick = { result = null }) { Text("Закрыть") } })
    }
    askPassword?.let { cont -> SudoPasswordDialog { pw -> askPassword = null; if (pw != null) scope.launch { cont(pw) } } }
}

@Composable
private fun RunDialog(c: Cmd, onDismiss: () -> Unit, onRun: (Map<String, String>, Boolean) -> Unit) {
    val values = remember { mutableStateMapOf<String, String>().apply { c.params.forEach { put(it.optString("name"), it.optString("defaultValue")) } } }
    var danger by remember { mutableStateOf(false) }
    var sudo by remember { mutableStateOf(c.sudo) }
    LaunchedEffect(c) {
        val s = withContext(Dispatchers.IO) { NativeCore.obj("cmd.safety", json("text" to c.text)) }
        danger = s.optBoolean("dangerous"); sudo = c.sudo || s.optBoolean("sudo")
    }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(c.name) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(c.text, fontFamily = FontFamily.Monospace, fontSize = 12.sp, modifier = Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surfaceVariant).padding(8.dp))
                for (p in c.params) {
                    val n = p.optString("name")
                    OutlinedTextField(values[n] ?: "", { values[n] = it }, label = { Text(p.optString("label").ifBlank { n }) }, singleLine = true, modifier = Modifier.fillMaxWidth())
                }
                if (danger) Text("Команда может необратимо изменить данные или систему сервера.", color = MaterialTheme.colorScheme.error)
                if (sudo) Text("Команда выполняется с правами администратора (sudo).", color = Warn)
            }
        },
        confirmButton = {
            Row {
                TextButton(onClick = { onRun(values.toMap(), true) }) { Text("В терминале", color = if (danger) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.primary) }
                TextButton(onClick = { onRun(values.toMap(), false) }) { Text("В фоне", color = if (danger) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.primary) }
            }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Отмена") } },
    )
}

@Composable
private fun EditCommand(c: Cmd, onDismiss: () -> Unit, onDelete: () -> Unit, onSave: (Cmd) -> Unit) {
    var name by remember { mutableStateOf(c.name) }
    var text by remember { mutableStateOf(c.text) }
    var desc by remember { mutableStateOf(c.desc) }
    var sudo by remember { mutableStateOf(c.sudo) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(if (c.name.isEmpty()) "Новая команда" else "Команда") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(name, { name = it }, label = { Text("Название") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                OutlinedTextField(desc, { desc = it }, label = { Text("Описание") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                OutlinedTextField(text, { text = it }, label = { Text("Команда") }, minLines = 3, modifier = Modifier.fillMaxWidth(), supportingText = { Text("Параметры: {{имя}}. Значения подставляются с экранированием.") })
                Row(verticalAlignment = Alignment.CenterVertically) { Checkbox(sudo, { sudo = it }); Text("Выполнять через sudo") }
            }
        },
        confirmButton = {
            TextButton(enabled = name.isNotBlank() && text.isNotBlank(), onClick = {
                val names = Regex("\\{\\{\\s*([A-Za-z0-9_]{1,32})\\s*\\}\\}").findAll(text).map { it.groupValues[1] }.distinct().toList()
                val params = JSONArray(); names.forEach { params.put(JSONObject().put("name", it).put("label", it).put("defaultValue", "")) }
                onSave(Cmd(JSONObject().put("id", c.id).put("name", name.trim()).put("description", desc).put("text", text).put("sudo", sudo)
                    .put("custom", true).put("category", "custom").put("target", "background").put("params", params)))
            }) { Text("Сохранить") }
        },
        dismissButton = { Row { if (c.name.isNotEmpty()) TextButton(onClick = onDelete) { Text("Удалить", color = MaterialTheme.colorScheme.error) }; TextButton(onClick = onDismiss) { Text("Отмена") } } },
    )
}
