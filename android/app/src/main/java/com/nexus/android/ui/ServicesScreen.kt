package com.nexus.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.nexus.android.core.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import org.json.JSONObject

private class Unit0(val o: JSONObject) {
    val name = o.optString("name"); val short = o.optString("shortName"); val desc = o.optString("description")
    val active = o.optString("active"); val sub = o.optString("sub"); val isActive = o.optBoolean("isActive"); val isFailed = o.optBoolean("isFailed")
    val enabled: Boolean? = if (o.isNull("autostart") || !o.has("autostart")) null else o.optBoolean("autostart")
}

@Composable
fun ServicesScreen(conn: Connection) {
    var units by remember { mutableStateOf<List<Unit0>>(emptyList()) }
    var systemd by remember { mutableStateOf(true) }
    var loading by remember { mutableStateOf(true) }
    var error by remember { mutableStateOf<String?>(null) }
    var query by remember { mutableStateOf("") }
    var filter by rememberSaveable { mutableStateOf("all") }
    var selected by remember { mutableStateOf<Unit0?>(null) }
    var tick by remember { mutableIntStateOf(0) }

    LaunchedEffect(conn, tick) {
        loading = true
        try {
            val r = conn.script("svc.listScript", timeoutSec = 40.0)
            val l = NativeCore.objIO("svc.parseList", json("output" to r.stdout))
            if (l.has("error")) error = "Не удалось разобрать список служб" else {
                systemd = l.optBoolean("systemd"); units = l.arr("units")!!.objects().map { Unit0(it) }; error = null
            }
        } catch (e: CancellationException) { throw e } catch (e: Exception) { error = e.message }
        loading = false
    }

    val shown = remember(units, query, filter) {
        val q = query.trim().lowercase()
        units.filter { u ->
            (q.isEmpty() || u.name.lowercase().contains(q) || u.desc.lowercase().contains(q)) &&
                when (filter) { "active" -> u.isActive; "failed" -> u.isFailed; "inactive" -> !u.isActive && !u.isFailed; else -> true }
        }
    }

    Column(Modifier.fillMaxSize()) {
        Row(Modifier.padding(horizontal = 12.dp), verticalAlignment = Alignment.CenterVertically) {
            OutlinedTextField(query, { query = it }, singleLine = true, placeholder = { Text("Поиск служб") }, leadingIcon = { Icon(Icons.Default.Search, null) }, modifier = Modifier.weight(1f))
            IconButton(onClick = { tick++ }) { Icon(Icons.Default.Refresh, "Обновить") }
        }
        Row(Modifier.padding(horizontal = 12.dp, vertical = 4.dp), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            for ((k, t) in listOf("all" to "Все", "active" to "Работают", "failed" to "Сбой", "inactive" to "Остановлены")) FilterChip(filter == k, { filter = k }, { Text(t) })
        }
        if (loading) LinearProgressIndicator(Modifier.fillMaxWidth())
        error?.let { Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.padding(12.dp)) }
        if (!systemd && !loading && error == null) Text("На сервере нет systemd: управление службами недоступно.", modifier = Modifier.padding(12.dp))
        LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(12.dp, 4.dp, 12.dp, 16.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            items(shown, key = { it.name }) { u ->
                Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp)).background(MaterialTheme.colorScheme.surface).clickable { selected = u }.padding(10.dp), verticalAlignment = Alignment.CenterVertically) {
                    Box(Modifier.size(10.dp).clip(CircleShape).background(if (u.isFailed) Bad else if (u.isActive) Good else MaterialTheme.colorScheme.outline))
                    Spacer(Modifier.width(10.dp))
                    Column(Modifier.weight(1f)) {
                        Text(u.short, fontWeight = FontWeight.Medium, maxLines = 1)
                        Text(u.desc, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
                    }
                    Text("${u.active}/${u.sub}", style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace)
                }
            }
        }
    }
    selected?.let { u -> ServiceSheet(conn, u, onDismiss = { selected = null }, onChanged = { tick++ }) }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ServiceSheet(conn: Connection, u: Unit0, onDismiss: () -> Unit, onChanged: () -> Unit) {
    val scope = rememberCoroutineScope()
    var props by remember { mutableStateOf<JSONObject?>(null) }
    var journal by remember { mutableStateOf<String?>(null) }
    var message by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    var confirm by remember { mutableStateOf<String?>(null) }
    var askPassword by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(u.name) {
        try {
            val r = conn.script("svc.detailsScript", json("unit" to u.name))
            val d = NativeCore.objIO("svc.parseDetails", json("output" to r.stdout))
            if (!d.has("error")) props = d
        } catch (e: CancellationException) { throw e } catch (e: Exception) { message = e.message }
    }

    fun act(action: String, password: String?) {
        scope.launch {
            busy = true; message = null
            try {
                val a = NativeCore.objIO("svc.actionScript", json("unit" to u.name, "action" to action))
                val r = conn.runPrivileged(a.getString("script"), password)
                message = if (r.ok) "Готово" else (r.stderr.ifBlank { r.stdout }.ifBlank { "Команда завершилась с кодом ${r.exitCode}" })
                if (r.ok) onChanged()
            } catch (e: NeedsPassword) { askPassword = action } catch (e: WrongPassword) { message = e.message; askPassword = action
            } catch (e: CancellationException) { throw e } catch (e: Exception) { message = e.message }
            busy = false
        }
    }

    fun loadJournal() {
        scope.launch {
            try {
                val r = conn.script("svc.journalScript", json("unit" to u.name, "lines" to 200), 30.0)
                journal = (r.stdout + r.stderr).ifBlank { "Журнал пуст или недоступен для этого пользователя" }
            } catch (e: CancellationException) { throw e } catch (e: Exception) { message = e.message }
        }
    }

    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(Modifier.padding(16.dp).verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(u.name, style = MaterialTheme.typography.titleMedium)
            Text(u.desc, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            Text("Состояние: ${u.active}/${u.sub}" + (u.enabled?.let { if (it) " · автозапуск включён" else " · автозапуск выключен" } ?: ""))
            props?.obj("properties")?.let { p ->
                for (k in listOf("MainPID", "MemoryCurrent", "ActiveEnterTimestamp", "FragmentPath")) p.str(k)?.takeIf { it.isNotEmpty() && it != "[not set]" }?.let { Text("$k: $it", style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace) }
            }
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                if (u.isActive) { AB("Стоп", busy) { confirm = "stop" }; AB("Перезапуск", busy) { confirm = "restart" } } else AB("Старт", busy) { act("start", null) }
            }
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                AB(if (u.enabled == true) "Выкл. автозапуск" else "Вкл. автозапуск", busy) { if (u.enabled == true) confirm = "disable" else act("enable", null) }
                AB("Журнал", busy) { loadJournal() }
            }
            if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
            message?.let { Text(it, color = if (it == "Готово") Good else MaterialTheme.colorScheme.error) }
            journal?.let { Text(it, fontFamily = FontFamily.Monospace, fontSize = 11.sp, modifier = Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surfaceVariant).padding(8.dp)) }
            Spacer(Modifier.height(24.dp))
        }
    }
    confirm?.let { action ->
        AlertDialog(
            onDismissRequest = { confirm = null },
            title = { Text(when (action) { "stop" -> "Остановить службу?"; "disable" -> "Отключить автозапуск?"; else -> "Перезапустить службу?" }) },
            text = { Text(if (action == "disable") "${u.short} не запустится после перезагрузки сервера." else "${u.short}: соединения с этой службой будут прерваны.") },
            confirmButton = { TextButton(onClick = { confirm = null; act(action, null) }) { Text("Да", color = MaterialTheme.colorScheme.error) } },
            dismissButton = { TextButton(onClick = { confirm = null }) { Text("Отмена") } },
        )
    }
    askPassword?.let { action -> SudoPasswordDialog { pw -> askPassword = null; if (pw != null) act(action, pw) } }
}

@Composable
private fun AB(text: String, busy: Boolean, onClick: () -> Unit) = OutlinedButton(onClick = onClick, enabled = !busy) { Text(text) }
