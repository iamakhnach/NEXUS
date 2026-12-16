package com.nexus.android.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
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
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.nexus.android.AppModel
import com.nexus.android.R
import com.nexus.android.data.Server
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Locale
import java.util.TimeZone

private val BrandDark = Color(0xFF0B0E14)

/** Начальный экран: шапка, поиск, избранные и остальные серверы; без серверов — приглашение добавить первый. */
@Composable
fun ServerList(m: AppModel) {
    var confirmDelete by remember { mutableStateOf<Server?>(null) }
    var query by rememberSaveable { mutableStateOf("") }
    val add = { m.editingIsNew = true; m.editing = Server.create() }
    val all = m.servers.toList()

    Scaffold(
        containerColor = MaterialTheme.colorScheme.background,
        floatingActionButton = {
            if (all.isNotEmpty()) ExtendedFloatingActionButton(onClick = add, containerColor = MaterialTheme.colorScheme.primary,
                contentColor = MaterialTheme.colorScheme.onPrimary, icon = { Icon(Icons.Default.Add, null) }, text = { Text("Сервер") })
        },
    ) { pad ->
        Column(Modifier.fillMaxSize().padding(pad)) {
            var protection by remember { mutableStateOf(false) }
            Header(all.size) { protection = true }
            if (protection) ProtectionDialog(m) { protection = false }
            if (all.isEmpty()) EmptyState(add) else {
                if (all.size > 4) OutlinedTextField(
                    query, { query = it }, singleLine = true, shape = RoundedCornerShape(16.dp),
                    placeholder = { Text("Поиск по названию или адресу") }, leadingIcon = { Icon(Icons.Default.Search, null) },
                    trailingIcon = { if (query.isNotEmpty()) IconButton(onClick = { query = "" }) { Icon(Icons.Default.Close, "Очистить") } },
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp),
                )
                val q = if (all.size > 4) query.trim().lowercase() else ""
                val shown = all.filter { q.isEmpty() || listOf(it.name, it.host, it.username).any { v -> v.lowercase().contains(q) } }
                    .sortedBy { it.name.lowercase() }
                val favorites = shown.filter { it.isFavorite }
                val others = shown.filterNot { it.isFavorite }
                LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(16.dp, 8.dp, 16.dp, 96.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    fun section(title: String, list: List<Server>) {
                        if (list.isEmpty()) return
                        if (favorites.isNotEmpty()) item(key = "title-$title") { SectionTitle(title) }
                        items(list, key = { it.id }) { s ->
                            ServerCard(s, onOpen = { m.open(s) },
                                onEdit = { m.editingIsNew = false; m.editing = Server(org.json.JSONObject(s.raw.toString())) },
                                onFav = { m.toggleFavorite(s) }, onDelete = { confirmDelete = s })
                        }
                    }
                    section("Избранные", favorites)
                    section("Остальные", others)
                    if (shown.isEmpty()) item { Text("Ничего не найдено", color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(top = 24.dp)) }
                }
            }
        }
    }
    confirmDelete?.let { s ->
        AlertDialog(
            onDismissRequest = { confirmDelete = null },
            title = { Text("Удалить «${s.name}»?") },
            text = { Text("Профиль и сохранённые для него пароли и ключ будут удалены с этого устройства.") },
            confirmButton = { TextButton(onClick = { m.delete(s); confirmDelete = null }) { Text("Удалить", color = MaterialTheme.colorScheme.error) } },
            dismissButton = { TextButton(onClick = { confirmDelete = null }) { Text("Отмена") } },
        )
    }
}

@Composable
private fun Logo(size: Int) {
    Box(Modifier.size(size.dp).clip(RoundedCornerShape((size * 0.28f).dp)).background(BrandDark), contentAlignment = Alignment.Center) {
        // Векторный знак занимает середину холста 108×108 (как у значка приложения), поэтому растянут шире плитки.
        Icon(painterResource(R.drawable.ic_launcher_fg), null, tint = Color.Unspecified, modifier = Modifier.requiredSize((size * 1.35f).dp))
    }
}

@Composable
private fun Header(count: Int, onProtection: () -> Unit) {
    Row(Modifier.fillMaxWidth().padding(20.dp, 16.dp, 20.dp, 14.dp), verticalAlignment = Alignment.CenterVertically) {
        Logo(44)
        Spacer(Modifier.width(14.dp))
        Column(Modifier.weight(1f)) {
            Text("NEXUS", style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold, letterSpacing = 2.sp)
            Text(if (count == 0) "Управление серверами по SSH" else serversText(count),
                style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        UpdateButton()
        IconButton(onClick = onProtection) { Icon(Icons.Default.Security, "Защита") }
    }
}

private fun serversText(n: Int): String {
    val word = if (n % 10 == 1 && n % 100 != 11) "сервер" else if (n % 10 in 2..4 && n % 100 !in 12..14) "сервера" else "серверов"
    return "$n $word"
}

@Composable
private fun EmptyState(add: () -> Unit) {
    Column(
        Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(horizontal = 24.dp, vertical = 8.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Spacer(Modifier.height(24.dp))
        Box(
            Modifier.size(112.dp).clip(RoundedCornerShape(32.dp))
                .background(Brush.linearGradient(listOf(MaterialTheme.colorScheme.primaryContainer, MaterialTheme.colorScheme.surfaceVariant))),
            contentAlignment = Alignment.Center,
        ) { Icon(Icons.Default.Dns, null, Modifier.size(56.dp), tint = MaterialTheme.colorScheme.onPrimaryContainer) }
        Spacer(Modifier.height(20.dp))
        Text("Добавьте первый сервер", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
        Spacer(Modifier.height(8.dp))
        Text("Нужны адрес, имя пользователя и ключ или пароль. Они останутся только на этом устройстве.",
            textAlign = TextAlign.Center, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Spacer(Modifier.height(20.dp))
        Button(onClick = add, modifier = Modifier.fillMaxWidth().height(52.dp), shape = RoundedCornerShape(16.dp)) {
            Icon(Icons.Default.Add, null); Spacer(Modifier.width(8.dp)); Text("Добавить сервер", fontSize = 16.sp)
        }
        Spacer(Modifier.height(28.dp))
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            Feature(Icons.Default.Terminal, "Терминал", "вкладки и tmux", Modifier.weight(1f))
            Feature(Icons.Default.Speed, "Обзор", "нагрузка и диски", Modifier.weight(1f))
        }
        Spacer(Modifier.height(10.dp))
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            Feature(Icons.Default.Folder, "Файлы", "по SFTP", Modifier.weight(1f))
            Feature(Icons.Default.Memory, "Процессы", "службы и команды", Modifier.weight(1f))
        }
        Spacer(Modifier.height(24.dp))
    }
}

@Composable
private fun Feature(icon: ImageVector, title: String, sub: String, modifier: Modifier) {
    Surface(modifier, shape = RoundedCornerShape(16.dp), color = MaterialTheme.colorScheme.surface,
        border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant)) {
        Column(Modifier.padding(14.dp)) {
            Icon(icon, null, tint = MaterialTheme.colorScheme.primary)
            Spacer(Modifier.height(8.dp))
            Text(title, fontWeight = FontWeight.SemiBold)
            Text(sub, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

@Composable
private fun SectionTitle(text: String) {
    Text(text.uppercase(), style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
        letterSpacing = 1.sp, modifier = Modifier.padding(start = 4.dp, top = 8.dp))
}

private val tagColors = mapOf(
    "red" to Color(0xFFE5534B), "orange" to Color(0xFFE8833A), "yellow" to Color(0xFFC99A06), "green" to Color(0xFF2E9E63),
    "blue" to Color(0xFF2F74D0), "purple" to Color(0xFF8A5CD0), "gray" to Color(0xFF6E7785),
)

/** Цвет из профиля (как на десктопе); если не задан, постоянный цвет по идентификатору. */
private fun avatarColor(s: Server): Color =
    tagColors[s.raw.optString("colorTag")] ?: listOf("green", "blue", "purple", "orange").let { tagColors.getValue(it[Math.floorMod(s.id.hashCode(), it.size)]) }

@Composable
private fun ServerCard(s: Server, onOpen: () -> Unit, onEdit: () -> Unit, onFav: () -> Unit, onDelete: () -> Unit) {
    var menu by remember { mutableStateOf(false) }
    Card(
        onClick = onOpen, modifier = Modifier.fillMaxWidth(), shape = RoundedCornerShape(18.dp),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surface),
        border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant),
    ) {
        Row(Modifier.padding(start = 14.dp, top = 12.dp, bottom = 12.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.size(46.dp).clip(RoundedCornerShape(14.dp)).background(avatarColor(s)), contentAlignment = Alignment.Center) {
                Text(s.name.ifBlank { s.host }.trim().take(1).uppercase(), color = Color.White, fontSize = 20.sp, fontWeight = FontWeight.Bold)
            }
            Spacer(Modifier.width(14.dp))
            Column(Modifier.weight(1f)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(s.name.ifEmpty { s.host }, fontWeight = FontWeight.SemiBold, style = MaterialTheme.typography.titleMedium,
                        maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
                    if (s.isFavorite) { Spacer(Modifier.width(6.dp)); Icon(Icons.Default.Star, "В избранном", Modifier.size(16.dp), tint = Warn) }
                }
                Text("${s.username}@${s.host}" + if (s.port != 22) ":${s.port}" else "", fontFamily = FontFamily.Monospace,
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Row(Modifier.padding(top = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                    Icon(if (s.authMethod == "password") Icons.Default.Password else Icons.Default.Key, null, Modifier.size(13.dp), tint = MaterialTheme.colorScheme.outline)
                    Spacer(Modifier.width(4.dp))
                    Text(lastSeen(s), style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
            Box {
                IconButton(onClick = { menu = true }) { Icon(Icons.Default.MoreVert, "Меню") }
                DropdownMenu(menu, { menu = false }) {
                    DropdownMenuItem(text = { Text(if (s.isFavorite) "Убрать из избранного" else "В избранное") },
                        leadingIcon = { Icon(if (s.isFavorite) Icons.Default.StarBorder else Icons.Default.Star, null) }, onClick = { menu = false; onFav() })
                    DropdownMenuItem(text = { Text("Изменить") }, leadingIcon = { Icon(Icons.Default.Edit, null) }, onClick = { menu = false; onEdit() })
                    DropdownMenuItem(text = { Text("Удалить") }, leadingIcon = { Icon(Icons.Default.Delete, null) }, onClick = { menu = false; onDelete() })
                }
            }
        }
    }
}

private fun lastSeen(s: Server): String {
    val raw = if (s.raw.isNull("lastConnectedAt")) "" else s.raw.optString("lastConnectedAt")
    val date = runCatching {
        SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US).apply { timeZone = TimeZone.getTimeZone("UTC") }.parse(raw)
    }.getOrNull() ?: return "ещё не подключались"
    fun day(c: Calendar) = c.get(Calendar.YEAR) * 1000 + c.get(Calendar.DAY_OF_YEAR)
    val then = Calendar.getInstance().apply { time = date }
    val now = Calendar.getInstance()
    val time = SimpleDateFormat("HH:mm", Locale.getDefault()).format(date)
    if (day(then) == day(now)) return "сегодня в $time"
    now.add(Calendar.DAY_OF_YEAR, -1)
    if (day(then) == day(now)) return "вчера в $time"
    return SimpleDateFormat("dd.MM.yyyy", Locale.getDefault()).format(date)
}
