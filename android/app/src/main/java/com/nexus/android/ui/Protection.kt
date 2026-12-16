package com.nexus.android.ui

import android.app.KeyguardManager
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.nexus.android.AppModel

@Composable
fun ProtectionDialog(m: AppModel, onClose: () -> Unit) {
    var erased by remember { mutableStateOf(false) }
    val secure = LocalContext.current.getSystemService(KeyguardManager::class.java)?.isDeviceSecure == true
    AlertDialog(
        onDismissRequest = onClose,
        title = { Text("Защита") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Toggle("Блокировка приложения", if (secure) "Отпечаток, лицо или PIN устройства при входе и после 30 секунд в фоне. Снимки экрана запрещаются." else "Сначала включите блокировку экрана в настройках устройства.",
                    m.settings.lock) { if (secure || !it) m.settings.lock = it }
                Toggle("Буфер обмена с сервера", "Программы на сервере (tmux, vim) могут копировать текст на устройство. Читать буфер они не могут.",
                    m.settings.clipboardWrite) { m.settings.clipboardWrite = it }
                Toggle("Сохранять историю терминалов", "Хранится на устройстве в зашифрованном виде. При выключении стирается.", m.settings.history, m::setHistory)
                TextButton(onClick = { m.eraseHistory(); erased = true }) { Text(if (erased) "История стёрта" else "Стереть историю") }
            }
        },
        confirmButton = { TextButton(onClick = onClose) { Text("Готово") } },
    )
}

@Composable
private fun Toggle(title: String, hint: String, on: Boolean, set: (Boolean) -> Unit) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f).padding(end = 12.dp)) {
            Text(title)
            Text(hint, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Switch(on, set)
    }
}
