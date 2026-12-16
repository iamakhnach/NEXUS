package com.nexus.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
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
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.json.JSONObject

@Composable
fun ProcessesAndServices(conn: Connection) {
    var section by rememberSaveable { mutableIntStateOf(0) }
    Column(Modifier.fillMaxSize()) {
        SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth().padding(12.dp, 8.dp)) {
            SegmentedButton(section == 0, { section = 0 }, SegmentedButtonDefaults.itemShape(0, 2)) { Text("Процессы") }
            SegmentedButton(section == 1, { section = 1 }, SegmentedButtonDefaults.itemShape(1, 2)) { Text("Службы") }
        }
        if (section == 0) ProcessesScreen(conn) else ServicesScreen(conn)
    }
}

private class Proc(val o: JSONObject) {
    val pid = o.optInt("pid"); val name = o.optString("name"); val user = o.optString("user")
    val cpu = o.optDouble("cpu", 0.0); val rss = o.optLong("rssBytes"); val state = o.optString("state")
}

@Composable
private fun ProcessesScreen(conn: Connection) {
    var rows by remember { mutableStateOf<List<Proc>>(emptyList()) }
    var error by remember { mutableStateOf<String?>(null) }
    var query by remember { mutableStateOf("") }
    var sort by rememberSaveable { mutableStateOf("cpu") }
    var auto by rememberSaveable { mutableStateOf(true) }
    var selected by remember { mutableStateOf<Proc?>(null) }
    var tick by remember { mutableIntStateOf(0) }

    LaunchedEffect(conn, auto, tick) {
        while (true) {
            try {
                val r = conn.script("proc.script")
                val p = NativeCore.objIO("proc.parse", json("output" to r.stdout))
                if (p.has("error")) error = "Не удалось разобрать список процессов" else {
                    rows = p.arr("rows")!!.objects().map { Proc(it) }; error = null
                }
            } catch (e: CancellationException) { throw e } catch (e: Exception) { error = e.message }
            if (!auto) break
            delay(3000)
        }
    }

    val shown = remember(rows, query, sort) {
        val q = query.trim().lowercase()
        rows.filter { q.isEmpty() || it.name.lowercase().contains(q) || it.user.lowercase().contains(q) || it.pid.toString() == q }
            .sortedWith(when (sort) {
                "mem" -> compareByDescending { it.rss }
                "pid" -> compareBy { it.pid }
                "name" -> compareBy { it.name.lowercase() }
                else -> compareByDescending { it.cpu }
            })
    }

    Column(Modifier.fillMaxSize()) {
        OutlinedTextField(query, { query = it }, singleLine = true, placeholder = { Text("Поиск: имя, пользователь, PID") },
            leadingIcon = { Icon(Icons.Default.Search, null) }, modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp))
        Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp), horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            for ((k, t) in listOf("cpu" to "CPU", "mem" to "Память", "pid" to "PID", "name" to "Имя")) FilterChip(sort == k, { sort = k }, { Text(t) })
            Spacer(Modifier.weight(1f))
            Text("авто", style = MaterialTheme.typography.bodySmall); Switch(auto, { auto = it })
        }
        error?.let { Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.padding(12.dp)) }
        Text("${shown.size} процессов", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(horizontal = 12.dp))
        LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(12.dp, 4.dp, 12.dp, 16.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            items(shown.take(400), key = { it.pid }) { p ->
                Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp)).background(MaterialTheme.colorScheme.surface).clickable { selected = p }.padding(10.dp), verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text(p.name, fontWeight = FontWeight.Medium, maxLines = 1)
                        Text("${p.pid} · ${p.user} · ${p.state}", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
                    }
                    Column(horizontalAlignment = Alignment.End) {
                        Text("%.1f%%".format(p.cpu), color = levelColor(p.cpu / 100), fontFamily = FontFamily.Monospace)
                        Text(fmtBytes(p.rss), style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace)
                    }
                }
            }
        }
    }

    selected?.let { p -> ProcessSheet(conn, p.pid, p.name, onDismiss = { selected = null }, onKilled = { selected = null; tick++ }) }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ProcessSheet(conn: Connection, pid: Int, name: String, onDismiss: () -> Unit, onKilled: () -> Unit) {
    val scope = rememberCoroutineScope()
    var details by remember { mutableStateOf<JSONObject?>(null) }
    var message by remember { mutableStateOf<String?>(null) }
    var confirm by remember { mutableStateOf<Boolean?>(null) }
    var askPassword by remember { mutableStateOf<Boolean?>(null) }

    LaunchedEffect(pid) {
        try {
            val r = conn.script("proc.detailsScript", json("pid" to pid))
            val d = NativeCore.objIO("proc.parseDetails", json("output" to r.stdout, "pid" to pid))
            if (!d.has("error")) details = d
        } catch (e: CancellationException) { throw e } catch (e: Exception) { message = e.message }
    }

    fun kill(force: Boolean, password: String?) {
        scope.launch {
            try {
                val cmd = NativeCore.objIO("proc.kill", json("pid" to pid, "force" to force)).getString("command")
                var r = conn.exec(NativeCore.objIO("admin.plainCommand", json("script" to cmd)).getString("command"), 15.0)
                if (!r.ok && r.stderr.contains("not permitted", true)) r = conn.runPrivileged(cmd, password)
                if (r.ok) onKilled() else message = r.stderr.ifBlank { "Не удалось завершить процесс" }
            } catch (e: NeedsPassword) { askPassword = force } catch (e: WrongPassword) { message = e.message; askPassword = force
            } catch (e: CancellationException) { throw e } catch (e: Exception) { message = e.message }
        }
    }

    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(Modifier.padding(16.dp).verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("$name  (PID $pid)", style = MaterialTheme.typography.titleMedium)
            details?.let { d ->
                Text(d.optString("commandLine"), fontFamily = FontFamily.Monospace, fontSize = 12.sp)
                d.str("workingDirectory")?.let { Text("Каталог: $it", style = MaterialTheme.typography.bodySmall) }
                d.str("executable")?.let { Text("Файл: $it", style = MaterialTheme.typography.bodySmall) }
                d.str("service")?.let { Text("Служба: $it", style = MaterialTheme.typography.bodySmall) }
                d.int("openFiles")?.let { Text("Открытых файлов: $it", style = MaterialTheme.typography.bodySmall) }
                d.obj("status")?.let { st -> for (k in listOf("VmRSS", "VmSize", "Threads", "State")) st.str(k)?.let { Text("$k: $it", style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace) } }
            } ?: LinearProgressIndicator(Modifier.fillMaxWidth())
            message?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedButton(onClick = { confirm = false }) { Text("Завершить (TERM)") }
                Button(onClick = { confirm = true }, colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error)) { Text("Убить (KILL)") }
            }
            Spacer(Modifier.height(24.dp))
        }
    }
    confirm?.let { force ->
        AlertDialog(
            onDismissRequest = { confirm = null },
            title = { Text(if (force) "Принудительно убить процесс?" else "Завершить процесс?") },
            text = { Text("$name (PID $pid). Несохранённые данные процесса могут быть потеряны.") },
            confirmButton = { TextButton(onClick = { confirm = null; kill(force, null) }) { Text("Да", color = MaterialTheme.colorScheme.error) } },
            dismissButton = { TextButton(onClick = { confirm = null }) { Text("Отмена") } },
        )
    }
    askPassword?.let { force -> SudoPasswordDialog { pw -> askPassword = null; if (pw != null) kill(force, pw) } }
}
