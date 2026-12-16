package com.nexus.android

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest

/** Обновление из выпусков GitHub: проверка, скачивание APK своей архитектуры и системная установка. */
object Updates {
    private const val LATEST = "https://api.github.com/repos/iamakhnach/NEXUS/releases/latest"
    private const val DAY = 86_400_000L

    data class Release(val version: String, val apkName: String, val apkUrl: String, val sumsUrl: String)

    sealed interface State {
        data object Idle : State
        data object Checking : State
        data object UpToDate : State
        data object NoReleases : State
        data class Available(val release: Release) : State
        data object Installing : State
        data class Failed(val message: String) : State
    }

    var state by mutableStateOf<State>(State.Idle)
        private set
    var showDialog by mutableStateOf(false)

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)

    fun currentVersion(context: Context): String =
        context.packageManager.getPackageInfo(context.packageName, 0).versionName.orEmpty()

    /** Проверка при запуске: не чаще раза в сутки; диалог открывается, только если есть новая версия. */
    fun checkOnLaunch(context: Context) {
        val prefs = context.getSharedPreferences("updates", Context.MODE_PRIVATE)
        if (System.currentTimeMillis() - prefs.getLong("lastCheck", 0) < DAY) return
        check(context) {
            if (state !is State.Failed) prefs.edit().putLong("lastCheck", System.currentTimeMillis()).apply()
            if (state is State.Available) showDialog = true
        }
    }

    fun check(context: Context, done: () -> Unit = {}) {
        if (state == State.Checking || state == State.Installing) return
        val current = currentVersion(context)
        state = State.Checking
        scope.launch {
            state = try {
                val release = withContext(Dispatchers.IO) { latest() }
                when {
                    release == null -> State.NoReleases
                    isNewer(release.version, current) -> State.Available(release)
                    else -> State.UpToDate
                }
            } catch (e: Exception) {
                State.Failed("Не удалось проверить: ${e.message}")
            }
            done()
        }
    }

    fun install(context: Context, release: Release) {
        if (state == State.Installing) return
        val app = context.applicationContext
        state = State.Installing
        scope.launch {
            try {
                withContext(Dispatchers.IO) { downloadAndCommit(app, release) }
            } catch (e: Exception) {
                state = State.Failed("Не удалось обновить: ${e.message}")
            }
        }
    }

    /** Ответ системного установщика. */
    internal fun installFinished(message: String?) {
        state = if (message == null) State.Idle else State.Failed(message)
        if (message != null) showDialog = true
    }

    private fun open(url: String): HttpURLConnection = (URL(url).openConnection() as HttpURLConnection).apply {
        connectTimeout = 15_000
        readTimeout = 30_000
        setRequestProperty("User-Agent", "NEXUS")
    }

    private fun text(url: String): String? {
        val c = open(url)
        try {
            if (c.responseCode == 404) return null
            if (c.responseCode != 200) error("GitHub ответил с кодом ${c.responseCode}")
            return c.inputStream.bufferedReader().readText()
        } finally {
            c.disconnect()
        }
    }

    /** `null`: выпусков ещё нет. */
    private fun latest(): Release? {
        val json = JSONObject(text(LATEST) ?: return null)
        val version = json.getString("tag_name").removePrefix("v")
        val list = json.getJSONArray("assets")
        val assets = (0 until list.length()).map { list.getJSONObject(it) }
            .associate { it.getString("name") to it.getString("browser_download_url") }
        val apk = (Build.SUPPORTED_ABIS.toList() + "universal")
            .map { "NEXUS-$version-android-$it.apk" }.firstOrNull { it in assets }
            ?: error("в выпуске нет APK для этого устройства")
        return Release(version, apk, assets.getValue(apk), assets["SHA256SUMS"] ?: error("в выпуске нет контрольных сумм"))
    }

    private fun isNewer(candidate: String, current: String): Boolean {
        val a = candidate.split(".").map { it.toIntOrNull() ?: 0 }
        val b = current.split(".").map { it.toIntOrNull() ?: 0 }
        for (i in 0 until maxOf(a.size, b.size)) {
            val d = a.getOrElse(i) { 0 } - b.getOrElse(i) { 0 }
            if (d != 0) return d > 0
        }
        return false
    }

    private fun downloadAndCommit(context: Context, release: Release) {
        val expected = (text(release.sumsUrl) ?: error("нет контрольных сумм")).lineSequence()
            .map { it.trim().split(Regex("\\s+")) }
            .firstOrNull { it.size == 2 && it[1].removePrefix("*") == release.apkName }?.get(0)
            ?: error("нет контрольной суммы для APK")

        val installer = context.packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
        params.setAppPackageName(context.packageName)
        val id = installer.createSession(params)
        var committed = false
        try {
            installer.openSession(id).use { session ->
                val digest = MessageDigest.getInstance("SHA-256")
                val c = open(release.apkUrl)
                try {
                    if (c.responseCode != 200) error("скачивание: код ${c.responseCode}")
                    session.openWrite("nexus.apk", 0, -1).use { out ->
                        c.inputStream.use { input ->
                            val buffer = ByteArray(1 shl 16)
                            while (true) {
                                val n = input.read(buffer)
                                if (n < 0) break
                                digest.update(buffer, 0, n)
                                out.write(buffer, 0, n)
                            }
                        }
                        session.fsync(out)
                    }
                } finally {
                    c.disconnect()
                }
                val actual = digest.digest().joinToString("") { "%02x".format(it) }
                if (!actual.equals(expected, ignoreCase = true)) error("контрольная сумма не совпала")

                val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                    if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0
                val result = PendingIntent.getBroadcast(context, id, Intent(context, InstallReceiver::class.java), flags)
                session.commit(result.intentSender)
                committed = true
            }
        } finally {
            if (!committed) installer.abandonSession(id)
        }
    }
}

class InstallReceiver : BroadcastReceiver() {
    @Suppress("DEPRECATION")
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                // Система просит подтверждение; после её окна приложение снова может проверять обновления.
                Updates.installFinished(null)
                intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)?.let {
                    context.startActivity(it.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                }
            }
            PackageInstaller.STATUS_SUCCESS -> Updates.installFinished(null)
            PackageInstaller.STATUS_FAILURE_ABORTED -> Updates.installFinished(null)
            PackageInstaller.STATUS_FAILURE_CONFLICT, PackageInstaller.STATUS_FAILURE_INCOMPATIBLE ->
                Updates.installFinished("Система отклонила обновление: у установленного приложения другая подпись. Удалите NEXUS и установите новую версию из выпуска (настройки серверов придётся ввести заново).")
            else -> Updates.installFinished("Установка не удалась: ${intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)}")
        }
    }
}
