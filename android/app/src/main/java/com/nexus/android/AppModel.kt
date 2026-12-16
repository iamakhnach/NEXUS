package com.nexus.android

import android.app.Application
import android.net.ConnectivityManager
import android.net.Network
import android.net.Uri
import android.os.SystemClock
import android.util.Base64
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.nexus.android.core.*
import com.nexus.android.data.*
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.asCoroutineDispatcher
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
import java.security.MessageDigest
import java.util.concurrent.Executors

/** Запрос подтверждения ключа хоста: показываем отпечаток, пользователь решает. */
class HostKeyPrompt(val server: Server, val changed: Boolean, val fingerprint: String, val keyType: String, val key: String, val oldFingerprints: List<String>) {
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
    /** Связь оборвалась сама: переподключаться, как только это возможно. */
    private var lost = false
    private var visible = false
    private var network: Network? = null
    /** Запись вкладок на диск и закрытие оболочек идут по очереди и не в главном потоке. */
    private val saver = Executors.newSingleThreadExecutor { Thread(it, "nexus-save").apply { isDaemon = true } }
    private val connectivity = app.getSystemService(ConnectivityManager::class.java)
    private val networkWatch = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(n: Network) { viewModelScope.launch { networkChanged(n) } }
    }
    /** Вкладки терминала переживают смену экрана, пока соединение живо. */
    val terminals = mutableStateListOf<com.nexus.android.terminal.TerminalSession>()
    var currentTab by mutableStateOf(0)

    val settings = Settings(app)
    /** Показывать экран блокировки. */
    var locked by mutableStateOf(settings.lock)
    private var hiddenAt = 0L
    val session = SessionStore(app, secrets)
    /** Для какого соединения вкладки уже восстановлены: до этого сохранять нечего (и затирать нельзя). */
    private var tabsFor: Connection? = null

    fun restoreTabs(c: Connection) {
        if (tabsFor === c) return
        tabsFor = c
        val (saved, current) = session.load(c.serverId)
        saved.forEach { terminals.add(com.nexus.android.terminal.TerminalSession(c, it.name, it.tmux, it.history, it.tmuxName)) }
        if (terminals.none { it.conn === c }) terminals.add(com.nexus.android.terminal.TerminalSession(c, "Терминал", false))
        currentTab = current.coerceIn(0, terminals.lastIndex)
    }

    fun saveSession() {
        val c = tabsFor ?: return
        val list = terminals.filter { it.conn === c }
        val current = currentTab
        val keep = settings.history
        saver.execute { runCatching { session.save(c.serverId, list.map { SessionStore.Tab(it.name, it.tmux, if (keep) it.historyText() else "", it.tmuxName) }, current) } }
    }

    fun setHistory(on: Boolean) {
        settings.history = on
        if (!on) eraseHistory()
    }

    fun eraseHistory() {
        saver.execute { runCatching { session.eraseHistory() } }
    }

    /** Сохраняет вкладки и освобождает их оболочки: следующее соединение восстановит вкладки из файла. */
    private fun dropTerminals() {
        saveSession()
        tabsFor = null
        val old = terminals.toList()
        terminals.clear()
        saver.execute { old.forEach { it.close() } }
    }

    /** Сервис работает ровно пока есть соединение. */
    private fun syncService(state: ConnState) {
        val server = openServer
        if (state is ConnState.Connected && server != null) SessionService.start(ctx, server.name.ifEmpty { server.host })
        else SessionService.stop(ctx)
    }

    fun onForeground() {
        visible = true
        if (conn is ConnState.Connected) syncService(conn)
        // Короткий уход (выбор файла, ответ на звонок) повторного входа не требует.
        if (settings.lock && hiddenAt > 0 && SystemClock.elapsedRealtime() - hiddenAt > 30_000) locked = true
        if (lost) retry()
    }

    fun onBackground() {
        visible = false
        hiddenAt = if (locked) 0 else SystemClock.elapsedRealtime()
        saveSession()
    }

    private fun networkChanged(n: Network) {
        val previous = network
        network = n
        val c = (conn as? ConnState.Connected)?.conn
        // Прежний сокет привязан к старой сети и уже не оживёт.
        if (previous != null && previous != n && c != null) lose(c, "Сеть изменилась")
        else if (lost) retry()
    }

    private fun lose(c: Connection, why: String) {
        watchJob?.cancel()
        terminals.forEach { it.markClosed() }
        saveSession()
        // Ядро забывает оболочки вместе с соединением, поэтому сначала запись истории.
        saver.execute { c.close() }
        lost = true
        conn = ConnState.Failed(why)
        retry()
    }

    /** Несколько попыток с паузами. Ошибки входа и ключа хоста не повторяются. */
    private fun retry() {
        val server = openServer ?: return
        if (!visible || connectJob?.isActive == true) return
        val why = (conn as? ConnState.Failed)?.message ?: "Соединение потеряно"
        connectJob = viewModelScope.launch {
            var last = why
            for ((i, pause) in RETRY_DELAYS.withIndex()) {
                conn = ConnState.Connecting("$last. Повтор ${i + 1} из ${RETRY_DELAYS.size} через $pause с")
                delay(pause * 1000L)
                try { establish(server); return@launch }
                catch (e: kotlinx.coroutines.CancellationException) { throw e }
                catch (e: CoreException) { last = describe(e); if (e.code !in RETRY_CODES) break }
                catch (e: Throwable) { last = e.message ?: e.toString(); break }
            }
            conn = ConnState.Failed(last)
        }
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
        connectivity?.registerDefaultNetworkCallback(networkWatch)
        SessionService.disconnect = { close() }
        viewModelScope.launch { snapshotFlow { conn }.collect { syncService(it) } }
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
        saver.execute { session.delete(s.id) }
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
        if (openServer?.id != server.id) { dropTerminals(); disconnect(); currentTab = 0 }
        session.lastServer = server.id
        openServer = server
        if (conn !is ConnState.Connected) connect(server)
    }

    fun close() { dropTerminals(); disconnect(); openServer = null; session.lastServer = null }

    fun disconnect() {
        lost = false
        connectJob?.cancel(); watchJob?.cancel()
        (conn as? ConnState.Connected)?.conn?.let { c -> saver.execute { c.close() } }
        terminals.forEach { it.markClosed() }
        conn = ConnState.Idle
    }

    fun reconnect() { openServer?.let { s -> dropTerminals(); disconnect(); connect(s) } }

    private fun connect(server: Server) {
        connectJob?.cancel()
        connectJob = viewModelScope.launch {
            conn = ConnState.Connecting("Подключение…")
            try { establish(server)
            } catch (e: kotlinx.coroutines.CancellationException) { throw e
            } catch (e: CoreException) { conn = ConnState.Failed(describe(e))
            } catch (e: Throwable) { conn = ConnState.Failed(e.message ?: e.toString()) }
        }
    }

    private suspend fun establish(server: Server) {
        val c = doConnect(server)
        // Прежние вкладки сначала записываются и закрываются, иначе восстановились бы устаревшие.
        dropTerminals()
        withContext(saver.asCoroutineDispatcher()) {}
        lost = false
        conn = ConnState.Connected(c)
        store.touchConnected(servers.toList(), server.id)
        watch(c)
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
                privateKey = secrets.get(Secrets.privateKey(server.id)) ?: throw CoreException("auth.missing",
                    if (secrets.has(Secrets.privateKey(server.id))) "Сохранённый ключ не расшифровывается на этом устройстве: импортируйте его заново"
                    else "Ключ не импортирован: откройте профиль и выберите файл закрытого ключа")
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
                        val p = HostKeyPrompt(server, changed, e.extra.optString("fingerprint"), e.extra.optString("keyType"), e.extra.optString("key"),
                            e.extra.optString("oldKeys").split(' ').filter { it.isNotEmpty() }.map(::fingerprint))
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
                    lose(c, why ?: "Соединение потеряно")
                    return@launch
                }
            }
        }
    }

    override fun onCleared() {
        SessionService.disconnect = null
        SessionService.stop(ctx)
        runCatching { connectivity?.unregisterNetworkCallback(networkWatch) }
        disconnect()
    }

    /** Отпечаток в том же виде, что у OpenSSH: SHA256 в base64 без «=». */
    private fun fingerprint(keyBase64: String) = runCatching {
        "SHA256:" + Base64.encodeToString(MessageDigest.getInstance("SHA-256").digest(Base64.decode(keyBase64, Base64.DEFAULT)), Base64.NO_WRAP).trimEnd('=')
    }.getOrDefault("не удалось вычислить")

    private companion object {
        val RETRY_DELAYS = listOf(2, 5, 10)
        val RETRY_CODES = setOf("connect", "timeout", "dns", "handshake", "lost")
    }
}
