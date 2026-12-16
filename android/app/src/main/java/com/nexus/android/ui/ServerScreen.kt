package com.nexus.android.ui

import androidx.compose.foundation.clickable
import androidx.core.view.WindowInsetsControllerCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowCompat
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.sp
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.draw.clip
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import android.content.res.Configuration
import android.content.pm.ActivityInfo
import android.app.Activity
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import com.nexus.android.AppModel
import com.nexus.android.ConnState
import com.nexus.android.core.Connection
import com.nexus.android.terminal.TerminalScreen
import com.nexus.android.terminal.TerminalSession

private enum class Section(val title: String) { Terminal("Терминал"), Dashboard("Обзор"), Processes("Процессы"), Files("Файлы"), Commands("Команды"), AI("ИИ") }

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ServerScreen(m: AppModel) {
    val server = m.openServer ?: return
    var tab by rememberSaveable { mutableStateOf(Section.entries.firstOrNull { it.name == m.session.section } ?: Section.Terminal) }
    LaunchedEffect(tab) { m.session.section = tab.name }
    val state = m.conn
    val conn = (state as? ConnState.Connected)?.conn

    val landscape = LocalConfiguration.current.orientation == Configuration.ORIENTATION_LANDSCAPE
    val activity = LocalContext.current as? Activity
    // Поворот кнопкой работает и при выключенном автоповороте телефона; при выходе с сервера ориентация возвращается.
    DisposableEffect(Unit) { onDispose { activity?.requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED } }
    fun rotate() { activity?.requestedOrientation = if (landscape) ActivityInfo.SCREEN_ORIENTATION_PORTRAIT else ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE }
    // Горизонтально — полный экран: часы, батарея и полоса навигации скрыты, возвращаются свайпом от края.
    val view = LocalView.current
    DisposableEffect(landscape) {
        val bars = activity?.window?.let { WindowCompat.getInsetsController(it, view) }
        if (landscape) {
            bars?.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            bars?.hide(WindowInsetsCompat.Type.systemBars())
        }
        onDispose { bars?.show(WindowInsetsCompat.Type.systemBars()) }
    }
    fun icon(t: Section) = when (t) { Section.Terminal -> Icons.Default.Terminal; Section.Dashboard -> Icons.Default.Speed; Section.Processes -> Icons.Default.Memory; Section.Files -> Icons.Default.Folder; Section.Commands -> Icons.Default.PlayArrow; Section.AI -> Icons.Default.SmartToy }

    Scaffold(
        // В горизонтальном режиме нет верхней и нижней панелей: вся высота нужна содержимому, разделы — в узкой полосе слева.
        contentWindowInsets = WindowInsets.safeDrawing,
        topBar = {
            if (!landscape) TopAppBar(
                title = {
                    Column {
                        Text(server.name.ifEmpty { server.host }, style = MaterialTheme.typography.titleMedium)
                        Text(when (state) { is ConnState.Connected -> "подключено"; is ConnState.Connecting -> state.stage; is ConnState.Failed -> "нет соединения"; else -> "" },
                            style = MaterialTheme.typography.bodySmall,
                            color = if (state is ConnState.Connected) Good else if (state is ConnState.Failed) Bad else MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                },
                navigationIcon = { IconButton(onClick = { m.close() }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "К серверам") } },
                actions = {
                    IconButton(onClick = { rotate() }) { Icon(Icons.Default.ScreenRotation, "Повернуть экран") }
                    if (state is ConnState.Failed || state is ConnState.Idle) IconButton(onClick = { m.reconnect() }) { Icon(Icons.Default.Refresh, "Переподключиться") }
                },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = MaterialTheme.colorScheme.surface),
            )
        },
        bottomBar = {
            if (!landscape) NavigationBar(containerColor = MaterialTheme.colorScheme.surface) {
                for (t in Section.entries) NavigationBarItem(
                    selected = tab == t, onClick = { tab = t },
                    icon = { Icon(icon(t), t.title) },
                    label = { Text(t.title, maxLines = 1, softWrap = false, overflow = TextOverflow.Visible, fontSize = 10.sp, letterSpacing = 0.sp) },
                )
            }
        },
    ) { pad ->
        Row(Modifier.padding(pad).consumeWindowInsets(pad).fillMaxSize()) {
        if (landscape) Column(Modifier.fillMaxHeight().background(MaterialTheme.colorScheme.surface).verticalScroll(rememberScrollState()).padding(horizontal = 2.dp)) {
            IconButton(onClick = { m.close() }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "К серверам") }
            for (t in Section.entries) IconButton(onClick = { tab = t },
                modifier = Modifier.clip(CircleShape).background(if (tab == t) MaterialTheme.colorScheme.secondaryContainer else Color.Transparent)) { Icon(icon(t), t.title) }
            if (state is ConnState.Failed || state is ConnState.Idle) IconButton(onClick = { m.reconnect() }) { Icon(Icons.Default.Refresh, "Переподключиться") }
            IconButton(onClick = { rotate() }) { Icon(Icons.Default.ScreenRotation, "Повернуть экран") }
        }
        Box(Modifier.weight(1f).fillMaxHeight()) {
            when (state) {
                is ConnState.Connected -> when (tab) {
                    Section.Terminal -> TerminalTabs(m, state.conn)
                    Section.Dashboard -> DashboardScreen(m, state.conn)
                    Section.Processes -> ProcessesAndServices(state.conn)
                    Section.Files -> FilesScreen(state.conn)
                    Section.Commands -> CommandsScreen(m, state.conn) { tab = Section.Terminal }
                    Section.AI -> AIScreen(m, state.conn)
                }
                is ConnState.Failed -> Column(Modifier.fillMaxSize().padding(24.dp), verticalArrangement = Arrangement.Center, horizontalAlignment = Alignment.CenterHorizontally) {
                    Text("Нет соединения", style = MaterialTheme.typography.titleLarge)
                    Spacer(Modifier.height(8.dp))
                    Text(state.message, color = MaterialTheme.colorScheme.error)
                    Spacer(Modifier.height(16.dp))
                    Button(onClick = { m.reconnect() }) { Text("Переподключиться") }
                }
                else -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
            }
        }
        }
    }
}

@Composable
private fun TerminalTabs(m: AppModel, conn: Connection) {
    // Первая вкладка создаётся сама.
    LaunchedEffect(conn) { m.restoreTabs(conn) }
    val list = m.terminals.filter { it.conn === conn }
    if (list.isEmpty()) return
    val idx = m.currentTab.coerceIn(0, list.lastIndex)
    var menu by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxSize()) {
        val compact = LocalConfiguration.current.orientation == Configuration.ORIENTATION_LANDSCAPE
        Row(Modifier.fillMaxWidth().then(if (compact) Modifier.height(40.dp) else Modifier).background(MaterialTheme.colorScheme.surface).padding(start = 10.dp), verticalAlignment = Alignment.CenterVertically) {
            Row(Modifier.weight(1f).horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                list.forEachIndexed { i, t ->
                    FilterChip(selected = i == idx, onClick = { m.currentTab = i },
                        label = { Text(t.title.take(22) + if (t.closed) " · закрыт" else "", maxLines = 1) })
                }
            }
            Box {
                IconButton(onClick = { menu = true }) { Icon(Icons.Default.Add, "Новая вкладка") }
                DropdownMenu(menu, { menu = false }) {
                    DropdownMenuItem(text = { Text("Новая вкладка") }, onClick = { menu = false; m.terminals.add(TerminalSession(conn, "Терминал ${list.size + 1}", false)); m.currentTab = list.size })
                    DropdownMenuItem(text = { Text("Новая вкладка в tmux") }, onClick = { menu = false; m.terminals.add(TerminalSession(conn, "tmux", true)); m.currentTab = list.size })
                }
            }
            IconButton(onClick = {
                val t = list[idx]; t.close(); m.terminals.remove(t)
                m.currentTab = (idx - 1).coerceAtLeast(0)
                m.saveSession()
            }) { Icon(Icons.Default.Close, "Закрыть вкладку") }
        }
        key(list[idx]) { TerminalScreen(list[idx], Modifier.weight(1f)) }
    }
}

@Composable
fun HostKeyDialog(m: AppModel) {
    val p = m.hostKeyPrompt ?: return
    var verified by remember(p) { mutableStateOf(false) }
    AlertDialog(
        onDismissRequest = { p.answer.complete(false) },
        title = { Text(if (p.changed) "Ключ хоста изменился!" else "Новый сервер") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (p.changed) Text("Ключ сервера ${p.server.host} не совпадает с сохранённым. Это может быть переустановка сервера или перехват соединения. Продолжайте только если уверены.", color = MaterialTheme.colorScheme.error)
                else Text("Сервер ${p.server.host} подключается впервые. Сверьте отпечаток с тем, что известно вам от администратора.")
                Text("Тип: ${p.keyType}", style = MaterialTheme.typography.bodySmall)
                if (p.changed) {
                    Text("Был:", style = MaterialTheme.typography.bodySmall)
                    for (f in p.oldFingerprints) Text(f, fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodyMedium)
                    Text("Стал:", style = MaterialTheme.typography.bodySmall)
                }
                Text(p.fingerprint, fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodyMedium)
                if (p.changed) Row(Modifier.clickable { verified = !verified }, verticalAlignment = Alignment.CenterVertically) {
                    Checkbox(verified, { verified = it }); Text("Я сверил новый отпечаток")
                }
            }
        },
        confirmButton = { TextButton(onClick = { p.answer.complete(true) }, enabled = !p.changed || verified) { Text(if (p.changed) "Доверять новому ключу" else "Доверять и подключиться") } },
        dismissButton = { TextButton(onClick = { p.answer.complete(false) }) { Text("Отмена") } },
    )
}

@Composable
fun SecretDialog(m: AppModel) {
    val p = m.secretPrompt ?: return
    var value by remember(p) { mutableStateOf("") }
    var remember by remember(p) { mutableStateOf(true) }
    AlertDialog(
        onDismissRequest = { p.answer.complete(null) },
        title = { Text(p.title) },
        text = {
            Column {
                OutlinedTextField(value, { value = it }, singleLine = true, visualTransformation = PasswordVisualTransformation(), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password), modifier = Modifier.fillMaxWidth())
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Checkbox(remember, { remember = it }); Text("Запомнить на этом устройстве (шифруется)")
                }
            }
        },
        confirmButton = { TextButton(enabled = value.isNotEmpty(), onClick = { p.answer.complete(SecretPrompt0(value, remember)) }) { Text("Войти") } },
        dismissButton = { TextButton(onClick = { p.answer.complete(null) }) { Text("Отмена") } },
    )
}

private fun SecretPrompt0(v: String, r: Boolean) = com.nexus.android.SecretPrompt.Answer(v, r)

/** Запрос пароля администратора для sudo. Пароль только в памяти, на время одной операции. */
@Composable
fun SudoPasswordDialog(onDone: (String?) -> Unit) {
    var value by remember { mutableStateOf("") }
    AlertDialog(
        onDismissRequest = { onDone(null) },
        title = { Text("Пароль администратора") },
        text = {
            Column {
                Text("Нужен для sudo на сервере. Пароль не сохраняется.")
                OutlinedTextField(value, { value = it }, singleLine = true, visualTransformation = PasswordVisualTransformation(), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password), modifier = Modifier.fillMaxWidth())
            }
        },
        confirmButton = { TextButton(enabled = value.isNotEmpty(), onClick = { onDone(value) }) { Text("Выполнить") } },
        dismissButton = { TextButton(onClick = { onDone(null) }) { Text("Отмена") } },
    )
}
