package com.nexus.android.ui

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import com.nexus.android.AppModel
import com.nexus.android.data.Secrets
import com.nexus.android.data.Server
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ServerEditor(m: AppModel, s: Server, isNew: Boolean) {
    val scope = rememberCoroutineScope()
    var name by remember { mutableStateOf(s.name) }
    var host by remember { mutableStateOf(s.host) }
    var port by remember { mutableStateOf(s.port.toString()) }
    var user by remember { mutableStateOf(s.username) }
    var auth by remember { mutableStateOf(if (s.authMethod == "agent") "key" else s.authMethod) }
    var password by remember { mutableStateOf("") }
    var passphrase by remember { mutableStateOf("") }
    var extra by remember { mutableStateOf(s.extraOptions) }
    var notes by remember { mutableStateOf(s.notes) }
    var keyMsg by remember { mutableStateOf<String?>(null) }
    var keyOk by remember { mutableStateOf(m.secrets.has(Secrets.privateKey(s.id))) }
    val ctx = androidx.compose.ui.platform.LocalContext.current

    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null) scope.launch {
            m.importKey(s, uri).onSuccess { keyOk = true; keyMsg = "Ключ импортирован и сохранён в защищённом хранилище" }
                .onFailure { keyMsg = it.message }
        }
    }

    val portInt = port.toIntOrNull()
    val valid = host.isNotBlank() && user.isNotBlank() && portInt != null && portInt in 1..65535 && (auth == "password" || keyOk)

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(if (isNew) "Новый сервер" else "Сервер") },
                navigationIcon = { IconButton(onClick = { m.editing = null }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Назад") } },
                actions = {
                    TextButton(enabled = valid, onClick = {
                        s.name = name.ifBlank { host }; s.host = host.trim(); s.port = portInt ?: 22; s.username = user.trim()
                        s.authMethod = auth; s.extraOptions = extra; s.notes = notes
                        if (auth == "password" && password.isNotEmpty()) m.secrets.set(Secrets.password(s.id), password)
                        if (auth == "key" && passphrase.isNotEmpty()) m.secrets.set(Secrets.passphrase(s.id), passphrase)
                        m.upsert(s); m.editing = null
                    }) { Text("Сохранить") }
                },
            )
        },
    ) { pad ->
        Column(Modifier.padding(pad).padding(16.dp).verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            OutlinedTextField(name, { name = it }, label = { Text("Название") }, singleLine = true, modifier = Modifier.fillMaxWidth())
            OutlinedTextField(host, { host = it }, label = { Text("Адрес (хост или IP)") }, singleLine = true, modifier = Modifier.fillMaxWidth(),
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri))
            Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                OutlinedTextField(port, { port = it.filter(Char::isDigit) }, label = { Text("Порт") }, singleLine = true, modifier = Modifier.weight(0.4f),
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number))
                OutlinedTextField(user, { user = it }, label = { Text("Пользователь") }, singleLine = true, modifier = Modifier.weight(0.6f))
            }
            Text("Способ входа", style = MaterialTheme.typography.labelLarge)
            SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
                SegmentedButton(auth == "key", { auth = "key" }, SegmentedButtonDefaults.itemShape(0, 2)) { Text("Ключ") }
                SegmentedButton(auth == "password", { auth = "password" }, SegmentedButtonDefaults.itemShape(1, 2)) { Text("Пароль") }
            }
            if (auth == "key") {
                OutlinedButton(onClick = { picker.launch(arrayOf("*/*")) }, Modifier.fillMaxWidth()) { Text(if (keyOk) "Заменить закрытый ключ…" else "Выбрать файл закрытого ключа…") }
                Text(keyMsg ?: if (keyOk) "Ключ сохранён на устройстве в зашифрованном виде." else "Нужен закрытый ключ (OpenSSH или PEM). Ключ хранится только на этом устройстве.",
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                OutlinedTextField(passphrase, { passphrase = it }, label = { Text("Фраза-пароль ключа (если есть)") }, singleLine = true, modifier = Modifier.fillMaxWidth(),
                    visualTransformation = PasswordVisualTransformation(), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password))
            } else {
                OutlinedTextField(password, { password = it }, label = { Text(if (m.secrets.has(Secrets.password(s.id))) "Пароль (сохранён; введите, чтобы заменить)" else "Пароль (можно оставить пустым и вводить при входе)") },
                    singleLine = true, modifier = Modifier.fillMaxWidth(), visualTransformation = PasswordVisualTransformation(), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password))
            }
            OutlinedTextField(extra, { extra = it }, label = { Text("Параметры ssh (по одному в строке)") }, modifier = Modifier.fillMaxWidth(), minLines = 2,
                supportingText = { Text("Например: ServerAliveInterval=30. ProxyJump пока не поддерживается.") })
            OutlinedTextField(notes, { notes = it }, label = { Text("Заметки") }, modifier = Modifier.fillMaxWidth(), minLines = 2)
        }
    }
}
