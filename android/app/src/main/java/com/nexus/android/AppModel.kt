package com.nexus.android

import android.app.Application
import android.net.Uri
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.nexus.android.core.*
import com.nexus.android.data.*
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

/** Запрос подтверждения ключа хоста: показываем отпечаток, пользователь решает. */
class HostKeyPrompt(val server: Server, val changed: Boolean, val fingerprint: String, val keyType: String, val key: String) {
    val answer = CompletableDeferred<Boolean>()
}

/** Запрос секрета (пароль или фраза ключа), если он не сохранён. */
class SecretPrompt(val server: Server, val title: String, val remember: Boolean) {
    class Answer(val value: String, val remember: Boolean)
    val answer = CompletableDeferred<Answer?>()
}

sealed interface ConnState {
    data object Idle : ConnState
    class Connecting(val stage: String) : ConnState
    class Connected(val conn: Connection) : ConnState
    class Failed(val message: String) : ConnState
}

class AppModel(app: Application) : AndroidViewModel(app) {
    private val ctx get() = getApplication<Application>()
    val store = ServerStore(app)
    val secrets = Secrets(app)
    val servers = mutableStateListOf<Server>()

    /** Открытый сервер (экран с вкладками). */
    var openServer by mutableStateOf<Server?>(null)
    var conn by mutableStateOf<ConnState>(ConnState.Idle)
    var hostKeyPrompt by mutableStateOf<HostKeyPrompt?>(null)
    var secretPrompt by mutableStateOf<SecretPrompt?>(null)
    var editing by mutableStateOf<Server?>(null)
    var editingIsNew by mutableStateOf(false)
    var coreReady by mutableStateOf(false)
    var coreError by mutableStateOf<String?>(null)

    private var connectJob: Job? = null
    private var watchJob: Job? = null
    /** Вкладки терминала переживают смену экрана, пока соединение живо. */
    val terminals = mutableStateListOf<com.nexus.android.terminal.TerminalSession>()
    var currentTab by mutableStateOf(0)

    val session = SessionStore(app)
    /** Для какого соединения вкладки уже восстановлены: до этого сохранять нечего (и затирать нельзя). */
    private var tabsFor: Connection? = null

    fun restoreTabs(c: Connection) {
        if (tabsFor === c) return
        tabsFor = c
        val (saved, current) = session.load(c.serverId)
        saved.forEach { terminals.add(com.nexus.android.terminal.TerminalSession(c, it.name, it.tmux, it.history)) }
        if (terminals.none { it.conn === c }) terminals.add(com.nexus.android.terminal.TerminalSession(c, "Терминал", false))
        currentTab = current.coerceIn(0, terminals.lastIndex)
    }

    fun saveSession() {
        val c = tabsFor ?: return
        val list = terminals.filter { it.conn === c }
        runCatching { session.save(c.serverId, list.map { SessionStore.Tab(it.name, it.tmux, it.historyText()) }, currentTab) }
    }

    private val chats = HashMap<String, com.nexus.android.ui.ChatState>()
    fun chat(key: String) = chats.getOrPut(key) { com.nexus.android.ui.ChatState() }

    /** Отправляет сообщение модели. Запрос идёт через curl на сервере: ключ API на телефон не попадает. */
    fun sendChat(chat: com.nexus.android.ui.ChatState, conn: Connection, registry: String, instance: String) {
        val text = chat.draft.trim()
        if (text.isEmpty() || chat.waiting) return
        if (text.length > 24_000) { chat.messages.add(com.nexus.android.ui.ChatMessage("assistant", "Сообщение слишком длинное", failed = true)); return }
        chat.draft = ""
        chat.messages.add(com.nexus.android.ui.ChatMessage("user", text))
        chat.waiting = true
        viewModelScope.launch {
            try {
                val cmd = NativeCore.objIO("ai.chatScript", json("registry" to registry, "instance" to instance, "messages" to com.nexus.android.ui.chatHistory(chat.messages))).getString("command")
                val r = conn.exec(cmd, 620.0)
                val a = NativeCore.objIO("ai.parseChat", json("output" to r.stdout))
                val note = listOfNotNull(a.optDouble("speed").takeIf { it > 0 }?.let { "%.1f ток/с".format(it) }, if (a.optBoolean("cut")) "ответ обрезан по длине" else null).joinToString(" · ")
                chat.messages.add(com.nexus.android.ui.ChatMessage("assistant", a.optString("content").ifBlank { "(пустой ответ)" }, a.optString("reasoning"), note))
            } catch (e: kotlinx.coroutines.CancellationException) { throw e
            } catch (e: Exception) { chat.messages.add(com.nexus.android.ui.ChatMessage("assistant", e.message ?: "Ошибка", failed = true)) }
            chat.waiting = false
        }
    }

    init {
        viewModelScope.launch {
            try {
                withContext(Dispatchers.IO) {
                    val strings = File(ctx.filesDir, "Localizable.strings")
                    ctx.assets.open("Localizable.strings").use { i -> strings.outputStream().use { i.copyTo(it) } }
                    NativeCore.obj("core.init", json("strings" to strings.absolutePath))
                }
                coreReady = true
            } catch (e: Throwable) { coreError = e.message ?: e.toString() }
            reload()
            // Возвращаемся туда, где были при выходе.
            if (coreReady) servers.firstOrNull { it.id == session.lastServer }?.let(::open)
        }
        // Приложение могут выгрузить без предупреждения: история сохраняется и по ходу работы.
        viewModelScope.launch { while (true) { delay(20_000); saveSession() } }
    }

    fun reload() { servers.clear(); servers.addAll(store.load()) }

    fun saveServers() = store.save(servers.toList())

    fun upsert(s: Server) {
        val i = servers.indexOfFirst { it.id == s.id }
        if (i >= 0) servers[i] = s else servers.add(s)
        saveServers()
    }

    fun delete(s: Server) {
        servers.removeAll { it.id == s.id }
        saveServers()
        session.delete(s.id)
        listOf(Secrets.password(s.id), Secrets.passphrase(s.id), Secrets.privateKey(s.id)).forEach(secrets::delete)
    }

    fun toggleFavorite(s: Server) { s.isFavorite = !s.isFavorite; val i = servers.indexOfFirst { it.id == s.id }; servers[i] = Server(s.raw); saveServers() }

    /** Импортирует закрытый ключ из выбранного файла: содержимое уходит в зашифрованное хранилище. */
    suspend fun importKey(server: Server, uri: Uri): Result<Unit> = withContext(Dispatchers.IO) {
        runCatching {
            val text = ctx.contentResolver.openInputStream(uri)?.use { it.readBytes().toString(Charsets.UTF_8) } ?: error("Файл не прочитан")
            if (!text.contains("PRIVATE KEY")) error("Это не закрытый ключ SSH (нет строки PRIVATE KEY)")
            if (text.contains("PUBLIC KEY") && !text.contains("PRIVATE")) error("Выбран открытый ключ, нужен закрытый")
            secrets.set(Secrets.privateKey(server.id), text)
            server.keyPath = "imported"
        }
    }

    fun open(server: Server) {
        if (openServer?.id != server.id) { saveSession(); tabsFor = null; disconnect(); terminals.clear(); currentTab = 0 }
        session.lastServer = server.id
        openServer = server
        if (conn !is ConnState.Connected) connect(server)
    }

    fun close() { saveSession(); tabsFor = null; disconnect(); terminals.clear(); openServer = null; session.lastServer = null }

    fun disconnect() {
        connectJob?.cancel(); watchJob?.cancel()
        (conn as? ConnState.Connected)?.conn?.close()
        terminals.forEach { it.markClosed() }
        conn = ConnState.Idle
    }

    fun reconnect() { openServer?.let { s -> saveSession(); tabsFor = null; terminals.clear(); (conn as? ConnState.Connected)?.conn?.close(); connect(s) } }

    private fun connect(server: Server) {
        connectJob?.cancel()
        connectJob = viewModelScope.launch {
            conn = ConnState.Connecting("Подключение…")
            try {
                val c = doConnect(server)
                conn = ConnState.Connected(c)
                store.touchConnected(servers.toList(), server.id)
                watch(c)
            } catch (e: kotlinx.coroutines.CancellationException) { throw e
            } catch (e: CoreException) { conn = ConnState.Failed(describe(e))
            } catch (e: Throwable) { conn = ConnState.Failed(e.message ?: e.toString()) }
        }
    }

    private fun describe(e: CoreException): String = when (e.code) {
        "auth" -> "Не удалось войти: ${e.message}"
        "dns" -> e.message ?: "Адрес не найден"
        "timeout" -> "Сервер не отвечает (таймаут)"
        "hostkey.rejected" -> "Подключение отменено: ключ хоста не подтверждён"
        else -> e.message ?: e.code
    }

    private suspend fun askSecret(server: Server, title: String): SecretPrompt.Answer? {
        val p = SecretPrompt(server, title, true)
        secretPrompt = p
        val a = p.answer.await()
        secretPrompt = null
        return a
    }

    private suspend fun doConnect(server: Server): Connection {
        var password: String? = null
        var privateKey: String? = null
        var passphrase: String? = null
        when (server.authMethod) {
            "password" -> {
                password = secrets.get(Secrets.password(server.id))
                if (password == null) {
                    val a = askSecret(server, "Пароль для ${server.username}@${server.host}") ?: throw CoreException("cancel", "Ввод пароля отменён")
                    password = a.value
                    if (a.remember) secrets.set(Secrets.password(server.id), a.value)
                }
            }
            "key" -> {
                privateKey = secrets.get(Secrets.privateKey(server.id)) ?: throw CoreException("auth.missing", "Ключ не импортирован: откройте профиль и выберите файл закрытого ключа")
                passphrase = secrets.get(Secrets.passphrase(server.id))
            }
            else -> throw CoreException("unsupported", "Вход через ssh-agent на Android недоступен. Выберите ключ или пароль")
        }
        val kh = DataDir.knownHosts(ctx).absolutePath
        var attempts = 0
        while (true) {
            conn = ConnState.Connecting("Подключение к ${server.host}…")
            val args = json(
                "host" to server.host, "port" to server.port, "user" to server.username, "knownHosts" to kh,
                "password" to password, "privateKey" to privateKey, "passphrase" to passphrase, "timeout" to 20.0,
            )
            server.extraOptions.lines().map { it.trim() }.filter { it.isNotEmpty() && !it.startsWith("#") }.let { opts ->
                args.put("extra", org.json.JSONArray(opts))
            }
            try {
                // Вызов ядра не прерывается. Если за это время ушли с сервера, готовое соединение сразу закрывается.
                val r = withContext(Dispatchers.IO + NonCancellable) { NativeCore.obj("ssh.connect", args) }
                val c = Connection(r.getInt("id"), server.id)
                if (!currentCoroutineContext().isActive) c.close()
                currentCoroutineContext().ensureActive()
                return c
            } catch (e: CoreException) {
                when {
                    e.code.startsWith("hostkey.") && e.code != "hostkey.rejected" && attempts++ < 3 -> {
                        val changed = e.code == "hostkey.changed"
                        val p = HostKeyPrompt(server, changed, e.extra.optString("fingerprint"), e.extra.optString("keyType"), e.extra.optString("key"))
                        hostKeyPrompt = p
                        val ok = p.answer.await()
                        hostKeyPrompt = null
                        if (!ok) throw CoreException("hostkey.rejected", "Ключ хоста не подтверждён")
                        withContext(Dispatchers.IO) {
                            if (changed) NativeCore.obj("knownhosts.remove", json("file" to kh, "host" to server.host, "port" to server.port))
                            NativeCore.obj("knownhosts.add", json("file" to kh, "host" to server.host, "port" to server.port, "keyType" to p.keyType, "key" to p.key))
                        }
                    }
                    e.code == "auth.passphrase" && attempts++ < 3 -> {
                        val a = askSecret(server, "Фраза-пароль ключа") ?: throw CoreException("cancel", "Ввод отменён")
                        passphrase = a.value
                        if (a.remember) secrets.set(Secrets.passphrase(server.id), a.value)
                    }
                    e.code == "auth" && server.authMethod == "password" && attempts++ < 2 -> {
                        secrets.delete(Secrets.password(server.id))
                        val a = askSecret(server, "Пароль не подошёл. Введите заново") ?: throw CoreException("cancel", "Ввод отменён")
                        password = a.value
                        if (a.remember) secrets.set(Secrets.password(server.id), a.value)
                    }
                    else -> throw e
                }
            }
        }
    }

    /** Следит за соединением: если оборвалось, показывает ошибку, а не молча зависает. */
    private fun watch(c: Connection) {
        watchJob?.cancel()
        watchJob = viewModelScope.launch {
            while (true) {
                delay(3000)
                val alive = try { c.alive() } catch (_: Throwable) { false }
                if (!alive) {
                    val why = try { c.lastError() } catch (_: Throwable) { null }
                    conn = ConnState.Failed(why ?: "Соединение потеряно")
                    terminals.forEach { it.markClosed() }
                    return@launch
                }
            }
        }
    }

    override fun onCleared() { disconnect() }
}
