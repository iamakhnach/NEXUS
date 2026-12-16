package com.nexus.android

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.viewModels
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.nexus.android.ui.*

class MainActivity : ComponentActivity() {
    private val model: AppModel by viewModels()

    override fun onStart() { super.onStart(); model.onForeground() }
    override fun onStop() { model.onBackground(); super.onStop() }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContent {
            NexusTheme {
                Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
                    Root(model)
                }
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
