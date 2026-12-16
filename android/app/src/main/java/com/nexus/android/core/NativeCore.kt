package com.nexus.android.core

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

/** Ошибка, пришедшая из ядра. `code` — стабильный идентификатор причины (hostkey.unknown, auth, timeout, lost…). */
class CoreException(val code: String, message: String, val extra: JSONObject = JSONObject()) : Exception(message)

/** Мост к Swift-ядру (libnexuscore.so). Все вызовы блокирующие: из интерфейса их надо делать через `io {}`. */
object NativeCore {
    init { System.loadLibrary("nexuscore") }

    private external fun call(method: String, payload: ByteArray): ByteArray

    fun raw(method: String, args: JSONObject = JSONObject()): ByteArray = call(method, args.toString().toByteArray(Charsets.UTF_8))

    private val readable = mapOf("parse" to "Не удалось разобрать ответ сервера", "incomplete" to "Сервер прислал неполный ответ", "unit" to "Недопустимое имя службы")

    /** Ответ-состояние: поле error здесь часть данных, а не сбой вызова. */
    fun peek(method: String, args: JSONObject = JSONObject()): JSONObject {
        val b = raw(method, args)
        return if (b.isEmpty()) JSONObject() else JSONObject(String(b, Charsets.UTF_8))
    }

    private fun check(o: JSONObject): JSONObject {
        if (o.has("error") && !o.isNull("error") && o.optString("error").isNotEmpty() && o.opt("error") is String) {
            val m = o.getString("error")
            throw CoreException(o.optString("code", "error"), readable[m] ?: m, o)
        }
        return o
    }

    /** Вызов с ответом-объектом. Ошибки ядра становятся исключениями. */
    fun obj(method: String, args: JSONObject = JSONObject()): JSONObject {
        val b = raw(method, args)
        if (b.isEmpty()) return JSONObject()
        return check(JSONObject(String(b, Charsets.UTF_8)))
    }

    /** Вызов с ответом-массивом. */
    fun arr(method: String, args: JSONObject = JSONObject()): JSONArray {
        val s = String(raw(method, args), Charsets.UTF_8)
        if (s.startsWith("{")) { check(JSONObject(s)); return JSONArray() }
        return if (s.isEmpty()) JSONArray() else JSONArray(s)
    }

    suspend fun objIO(method: String, args: JSONObject = JSONObject()): JSONObject = withContext(Dispatchers.IO) { obj(method, args) }
    suspend fun arrIO(method: String, args: JSONObject = JSONObject()): JSONArray = withContext(Dispatchers.IO) { arr(method, args) }
}

fun json(vararg pairs: Pair<String, Any?>): JSONObject = JSONObject().also { o -> pairs.forEach { (k, v) -> o.put(k, v ?: JSONObject.NULL) } }

fun JSONObject.str(k: String): String? = if (has(k) && !isNull(k)) optString(k) else null
fun JSONObject.dbl(k: String): Double? = if (has(k) && !isNull(k)) optDouble(k) else null
fun JSONObject.lng(k: String): Long? = if (has(k) && !isNull(k)) optLong(k) else null
fun JSONObject.int(k: String): Int? = if (has(k) && !isNull(k)) optInt(k) else null
fun JSONObject.obj(k: String): JSONObject? = if (has(k) && !isNull(k)) optJSONObject(k) else null
fun JSONObject.arr(k: String): JSONArray? = if (has(k) && !isNull(k)) optJSONArray(k) else null
fun JSONArray.objects(): List<JSONObject> = (0 until length()).mapNotNull { optJSONObject(it) }
