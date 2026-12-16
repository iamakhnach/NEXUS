package com.nexus.android.data

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID

/**
 * Профиль сервера. Файл servers.json имеет тот же формат, что у десктопа: неизвестные поля сохраняются как есть,
 * поэтому профили можно переносить между версиями приложения.
 */
class Server(val raw: JSONObject) {
    val id: String get() = raw.getString("id")
    var name: String get() = raw.optString("name"); set(v) { raw.put("name", v) }
    var host: String get() = raw.optString("host"); set(v) { raw.put("host", v) }
    var port: Int get() = raw.optInt("port", 22); set(v) { raw.put("port", v) }
    var username: String get() = raw.optString("username"); set(v) { raw.put("username", v) }
    /** key | password | agent (agent на Android недоступен). */
    var authMethod: String get() = raw.optString("authMethod", "key"); set(v) { raw.put("authMethod", v) }
    var keyPath: String? get() = if (raw.isNull("keyPath")) null else raw.optString("keyPath").ifEmpty { null }; set(v) { raw.put("keyPath", v ?: JSONObject.NULL) }
    var notes: String get() = raw.optString("notes"); set(v) { raw.put("notes", v) }
    var extraOptions: String get() = raw.optString("extraOptions"); set(v) { raw.put("extraOptions", v) }
    var isFavorite: Boolean get() = raw.optBoolean("isFavorite"); set(v) { raw.put("isFavorite", v) }

    companion object {
        fun create(): Server = Server(JSONObject().apply {
            put("id", UUID.randomUUID().toString().uppercase())
            put("name", ""); put("host", ""); put("port", 22); put("username", "")
            put("authMethod", "key"); put("colorTag", "none"); put("notes", ""); put("groups", JSONArray())
            put("isFavorite", false); put("extraOptions", "")
        })
    }
}

class ServerStore(ctx: Context) {
    private val file = File(DataDir.root(ctx), "servers.json")
    private val lock = Any()

    fun load(): List<Server> = synchronized(lock) {
        if (!file.exists()) return emptyList()
        return try {
            val a = JSONArray(file.readText())
            (0 until a.length()).mapNotNull { a.optJSONObject(it) }.filter { it.has("id") }.map { Server(it) }
        } catch (e: Exception) {
            file.renameTo(File(file.path + ".corrupt"))
            emptyList()
        }
    }

    fun save(list: List<Server>) = synchronized(lock) {
        val a = JSONArray(); list.forEach { a.put(it.raw) }
        val tmp = File(file.path + ".tmp")
        tmp.writeText(a.toString(2)); tmp.renameTo(file)
    }

    fun touchConnected(list: List<Server>, id: String) {
        val s = list.firstOrNull { it.id == id } ?: return
        val f = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US).apply { timeZone = TimeZone.getTimeZone("UTC") }
        s.raw.put("lastConnectedAt", f.format(Date()))
        save(list)
    }
}

/** Вкладки терминала и их история для каждого сервера. Лежит в закрытом каталоге приложения, в резервные копии не попадает. */
class SessionStore(private val ctx: Context, private val secrets: Secrets) {
    class Tab(val name: String, val tmux: Boolean, val history: String, val tmuxName: String = "")
    private val prefs = ctx.getSharedPreferences("session", Context.MODE_PRIVATE)
    private fun file(id: String) = File(DataDir.root(ctx), "session-$id.json")

    /** Сервер, открытый при прошлом выходе (null — был список серверов). */
    var lastServer: String?
        get() = prefs.getString("server", null)
        set(v) = prefs.edit().putString("server", v).apply()
    var section: String
        get() = prefs.getString("section", null) ?: "Terminal"
        set(v) = prefs.edit().putString("section", v).apply()

    fun load(id: String): Pair<List<Tab>, Int> = runCatching {
        val bytes = file(id).readBytes()
        // Файлы прежних версий лежали открытым текстом; при следующей записи они зашифруются.
        val o = JSONObject(if (bytes.firstOrNull() == '{'.code.toByte() && runCatching { JSONObject(String(bytes)) }.isSuccess) String(bytes) else secrets.open(bytes))
        val a = o.getJSONArray("tabs")
        // Раньше все tmux-вкладки жили в одном сеансе «nexus»: первая из сохранённых остаётся в нём.
        var shared = "nexus"
        (0 until a.length()).map {
            val t = a.getJSONObject(it)
            var tmuxName = t.optString("tmuxName")
            if (t.optBoolean("tmux") && tmuxName.isEmpty()) { tmuxName = shared; shared = "" }
            Tab(t.getString("name"), t.optBoolean("tmux"), t.optString("history"), tmuxName)
        } to o.optInt("current")
    }.getOrDefault(emptyList<Tab>() to 0)

    fun save(id: String, tabs: List<Tab>, current: Int) {
        val a = JSONArray()
        tabs.forEach { a.put(JSONObject().put("name", it.name).put("tmux", it.tmux).put("history", it.history).put("tmuxName", it.tmuxName)) }
        val f = file(id); val tmp = File(f.path + ".tmp")
        tmp.writeBytes(secrets.seal(JSONObject().put("tabs", a).put("current", current).toString())); tmp.renameTo(f)
    }

    fun delete(id: String) { file(id).delete(); if (lastServer == id) lastServer = null }

    /** Стирает сохранённый текст всех терминалов; вкладки остаются. */
    fun eraseHistory() {
        for (f in DataDir.root(ctx).listFiles().orEmpty()) {
            if (!f.name.startsWith("session-") || !f.name.endsWith(".json")) continue
            val id = f.name.removePrefix("session-").removeSuffix(".json")
            val (tabs, current) = load(id)
            if (tabs.isEmpty()) f.delete() else save(id, tabs.map { Tab(it.name, it.tmux, "", it.tmuxName) }, current)
        }
    }
}

object DataDir {
    fun root(ctx: Context): File = File(ctx.filesDir, "NEXUS").apply { mkdirs() }
    fun knownHosts(ctx: Context): File = File(root(ctx), "known_hosts")
}
