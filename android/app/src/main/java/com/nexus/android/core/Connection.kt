package com.nexus.android.core

import android.util.Base64
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject

data class ExecResult(val stdout: String, val stderr: String, val exitCode: Int, val timedOut: Boolean, val truncated: Boolean) {
    val ok get() = exitCode == 0 && !timedOut
}

/** Активное SSH-соединение. Одна сессия на сервер, поверх неё каналы: терминалы, команды, SFTP. */
class Connection(val id: Int, val serverId: String) {
    @Volatile var closed = false
        private set
    private var isRoot: Boolean? = null

    suspend fun exec(command: String, timeoutSec: Double = 30.0, input: String? = null, maxOutput: Int = 4_000_000): ExecResult =
        withContext(Dispatchers.IO) {
            val a = json("id" to id, "command" to command, "timeout" to timeoutSec, "maxOutput" to maxOutput)
            if (input != null) a.put("input", Base64.encodeToString(input.toByteArray(), Base64.NO_WRAP))
            val r = NativeCore.obj("ssh.exec", a)
            ExecResult(r.optString("stdout"), r.optString("stderr"), r.optInt("exitCode", -1), r.optBoolean("timedOut"), r.optBoolean("truncated"))
        }

    /** Выполняет скрипт, подготовленный ядром (метод *.script), и возвращает вывод. */
    suspend fun script(method: String, args: JSONObject = JSONObject(), timeoutSec: Double = 30.0): ExecResult {
        val cmd = NativeCore.objIO(method, args).getString("command")
        return exec(cmd, timeoutSec)
    }

    suspend fun alive(): Boolean = withContext(Dispatchers.IO) {
        if (closed) false else NativeCore.peek("ssh.state", json("id" to id)).optBoolean("alive")
    }

    suspend fun lastError(): String? = withContext(Dispatchers.IO) {
        NativeCore.peek("ssh.state", json("id" to id)).str("error")
    }

    /** Права администратора: root — напрямую, иначе sudo. Если нужен пароль, бросает NeedsPassword. Пароль не сохраняется. */
    suspend fun runPrivileged(script: String, password: String? = null, timeoutSec: Double = 60.0): ExecResult {
        if (isRoot == null) {
            val r = exec(NativeCore.objIO("admin.plainCommand", json("script" to "id -u")).getString("command"), 10.0)
            isRoot = r.ok && r.stdout.trim() == "0"
        }
        if (isRoot == true) return exec(NativeCore.objIO("admin.plainCommand", json("script" to script)).getString("command"), timeoutSec)
        val cmd = NativeCore.objIO("admin.sudoCommand", json("script" to script, "usePassword" to (password != null))).getString("command")
        val r = exec(cmd, timeoutSec, input = password?.let { it + "\n" })
        if (r.exitCode != 0) {
            val kind = NativeCore.objIO("admin.classifySudo", json("stderr" to r.stderr, "exitCode" to r.exitCode)).optString("kind")
            when {
                kind.contains("needsPassword") -> throw NeedsPassword()
                kind.contains("wrongPassword") -> throw WrongPassword()
                kind.contains("notAllowed") -> throw CoreException("sudo", "Пользователю не разрешён sudo")
                kind.contains("noSudo") -> throw CoreException("sudo", "На сервере нет sudo")
            }
        }
        return r
    }

    fun close() {
        if (closed) return
        closed = true
        Thread { try { NativeCore.obj("ssh.close", json("id" to id)) } catch (_: Exception) {} }.start()
    }
}

class NeedsPassword : Exception("Нужен пароль администратора")
class WrongPassword : Exception("Неверный пароль администратора")
