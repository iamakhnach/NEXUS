package com.nexus.android

import android.Manifest
import android.app.KeyguardManager
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.nexus.android.ui.*

class MainActivity : ComponentActivity() {
    private val model: AppModel by viewModels()
    private val notifications = registerForActivityResult(ActivityResultContracts.RequestPermission()) {}
    private var asking = false
    private val credential = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        asking = false
        if (it.resultCode == RESULT_OK) model.locked = false
    }

    /** Системное окно: отпечаток, лицо, PIN или пароль устройства. */
    private fun unlock() {
        if (asking) return
        val guard = getSystemService(KeyguardManager::class.java)
        // Блокировку экрана на устройстве убрали: проверять нечем.
        @Suppress("DEPRECATION")
        val intent = guard?.takeIf { it.isDeviceSecure }?.createConfirmDeviceCredentialIntent("NEXUS", "Подтвердите, что это вы")
        if (intent == null) { model.locked = false; return }
        asking = true
        credential.launch(intent)
    }

    override fun onStart() { super.onStart(); model.onForeground() }
    override fun onStop() { model.onBackground(); super.onStop() }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContent {
            NexusTheme {
                Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
                    Root(model)
                    LaunchedEffect(model.settings.lock) {
                        if (model.settings.lock) window.addFlags(WindowManager.LayoutParams.FLAG_SECURE) else window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    }
                    // Без разрешения соединение в фоне работает, но уведомления о нём не видно.
                    val connected = model.conn is ConnState.Connected
                    LaunchedEffect(connected) {
                        if (connected && Build.VERSION.SDK_INT >= 33) notifications.launch(Manifest.permission.POST_NOTIFICATIONS)
                    }
                    if (model.locked) LockScreen(::unlock)
                }
            }
        }
    }
}

/** Отдельное окно поверх всего, включая открытые диалоги; экран под ним сохраняется. */
@Composable
private fun LockScreen(unlock: () -> Unit) {
    LaunchedEffect(Unit) { unlock() }
    Dialog(onDismissRequest = {}, properties = DialogProperties(dismissOnBackPress = false, dismissOnClickOutside = false, usePlatformDefaultWidth = false)) {
        Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
            Column(Modifier.fillMaxSize(), verticalArrangement = Arrangement.Center, horizontalAlignment = Alignment.CenterHorizontally) {
                Text("NEXUS заблокирован", style = MaterialTheme.typography.titleLarge)
                Spacer(Modifier.height(16.dp))
                Button(onClick = unlock) { Text("Разблокировать") }
            }
        }
    }
}

@Composable
fun Root(m: AppModel) {
    val editing = m.editing
    when {
        m.coreError != null -> Box(Modifier.fillMaxSize().padding(24.dp)) {
            Column {
                Text("Не удалось загрузить ядро", style = MaterialTheme.typography.titleLarge)
                Text(m.coreError ?: "", color = MaterialTheme.colorScheme.error)
            }
        }
        editing != null -> {
            BackHandler { m.editing = null }
            ServerEditor(m, editing, m.editingIsNew)
        }
        m.openServer != null -> {
            BackHandler { m.close() }
            ServerScreen(m)
        }
        else -> ServerList(m)
    }
    HostKeyDialog(m)
    SecretDialog(m)
}
