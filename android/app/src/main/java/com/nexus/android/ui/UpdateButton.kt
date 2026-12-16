package com.nexus.android.ui

import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.SystemUpdate
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import com.nexus.android.Updates

/** Кнопка обновления в шапке списка серверов; при запуске сама открывает окно, если вышла новая версия. */
@Composable
fun UpdateButton() {
    val context = LocalContext.current
    LaunchedEffect(Unit) { Updates.checkOnLaunch(context) }
    val state = Updates.state

    IconButton(onClick = { Updates.showDialog = true; if (state !is Updates.State.Available) Updates.check(context) }) {
        BadgedBox(badge = { if (state is Updates.State.Available) Badge() }) {
            Icon(Icons.Default.SystemUpdate, "Обновления")
        }
    }
    if (!Updates.showDialog) return

    val release = (state as? Updates.State.Available)?.release
    AlertDialog(
        onDismissRequest = { Updates.showDialog = false },
        title = { Text("Обновление NEXUS") },
        text = {
            Text(when (state) {
                Updates.State.Idle -> "Установлена версия ${Updates.currentVersion(context)}."
                Updates.State.Checking -> "Проверяю обновления…"
                Updates.State.UpToDate -> "Установлена последняя версия, ${Updates.currentVersion(context)}."
                Updates.State.NoReleases -> "Выпусков пока нет."
                is Updates.State.Available -> "Доступна версия ${state.release.version}. Открытые подключения прервутся при установке."
                Updates.State.Installing -> "Скачиваю обновление…"
                is Updates.State.Failed -> state.message
            })
        },
        confirmButton = {
            if (release != null) TextButton(onClick = { Updates.install(context, release) }) { Text("Обновить") }
        },
        dismissButton = { TextButton(onClick = { Updates.showDialog = false }) { Text(if (release != null) "Позже" else "Закрыть") } },
    )
}
