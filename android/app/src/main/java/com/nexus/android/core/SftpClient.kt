package com.nexus.android.core

import android.content.ContentResolver
import android.net.Uri
import android.os.ParcelFileDescriptor
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import org.json.JSONObject

data class RemoteFile(val name: String, val isDir: Boolean, val isLink: Boolean, val size: Long, val mtime: Long, val mode: Int) {
    fun path(dir: String) = if (dir.endsWith("/")) dir + name else "$dir/$name"
}

data class TransferProgress(val done: Long, val total: Long, val finished: Boolean, val error: String?)

class SftpClient(private val conn: Connection) {
    private val id get() = conn.id

    suspend fun list(path: String): List<RemoteFile> = withContext(Dispatchers.IO) {
        NativeCore.arr("sftp.list", json("id" to id, "path" to path)).objects().map {
            RemoteFile(it.getString("name"), it.optBoolean("isDir"), it.optBoolean("isLink"), it.optLong("size"), it.optLong("mtime"), it.optInt("mode"))
        }
    }

    suspend fun stat(path: String): RemoteFile = withContext(Dispatchers.IO) {
        val it = NativeCore.obj("sftp.stat", json("id" to id, "path" to path))
        RemoteFile(it.getString("name"), it.optBoolean("isDir"), it.optBoolean("isLink"), it.optLong("size"), it.optLong("mtime"), it.optInt("mode"))
    }

    suspend fun realpath(path: String): String = NativeCore.objIO("sftp.realpath", json("id" to id, "path" to path)).getString("path")
    suspend fun mkdir(path: String) { NativeCore.objIO("sftp.mkdir", json("id" to id, "path" to path)) }
    suspend fun rename(from: String, to: String) { NativeCore.objIO("sftp.rename", json("id" to id, "from" to from, "to" to to)) }
    suspend fun chmod(path: String, mode: Int) { NativeCore.objIO("sftp.chmod", json("id" to id, "path" to path, "mode" to mode)) }
    suspend fun delete(path: String, recursive: Boolean) { NativeCore.objIO("sftp.delete", json("id" to id, "path" to path, "recursive" to recursive)) }

    data class Text(val text: String, val binary: Boolean, val truncated: Boolean)
    suspend fun readText(path: String, limit: Int = 512 * 1024): Text {
        val r = NativeCore.objIO("sftp.readText", json("id" to id, "path" to path, "limit" to limit))
        return Text(r.optString("text"), r.optBoolean("binary"), r.optBoolean("truncated"))
    }

    /** Скачивает файл в Uri (SAF). Дескриптор передаётся ядру, оно закроет его само. */
    suspend fun download(resolver: ContentResolver, remote: String, target: Uri, onProgress: (TransferProgress) -> Unit) {
        val pfd = withContext(Dispatchers.IO) { resolver.openFileDescriptor(target, "wt") ?: throw CoreException("local", "Не удалось открыть файл для записи") }
        start("sftp.download", pfd, json("remote" to remote), onProgress)
    }

    /** Загружает файл из Uri на сервер. */
    suspend fun upload(resolver: ContentResolver, source: Uri, remote: String, size: Long, overwrite: Boolean, onProgress: (TransferProgress) -> Unit) {
        val pfd = withContext(Dispatchers.IO) { resolver.openFileDescriptor(source, "r") ?: throw CoreException("local", "Не удалось открыть файл") }
        start("sftp.upload", pfd, json("remote" to remote, "size" to size, "overwrite" to overwrite), onProgress)
    }

    private suspend fun start(method: String, pfd: ParcelFileDescriptor, extra: JSONObject, onProgress: (TransferProgress) -> Unit) {
        val fd = pfd.detachFd() // дальше дескриптором владеет ядро
        val tid = try {
            extra.put("id", id); extra.put("fd", fd)
            NativeCore.objIO(method, extra).getInt("transfer")
        } catch (e: Exception) { ParcelFileDescriptor.adoptFd(fd).close(); throw e }
        try {
            while (true) {
                val r = withContext(Dispatchers.IO) { NativeCore.peek("transfer.progress", json("transfer" to tid)) }
                val p = TransferProgress(r.optLong("done"), r.optLong("total"), r.optBoolean("finished"), r.str("error"))
                onProgress(p)
                if (p.finished) {
                    withContext(Dispatchers.IO) { NativeCore.peek("transfer.progress", json("transfer" to tid, "forget" to true)) }
                    if (p.error != null && p.error != "cancelled") throw CoreException("transfer", p.error)
                    if (p.error == "cancelled") throw kotlinx.coroutines.CancellationException("Передача отменена")
                    return
                }
                delay(150)
            }
        } finally {
            // Отмена корутины отменяет передачу в ядре.
            withContext(kotlinx.coroutines.NonCancellable + Dispatchers.IO) { runCatching { NativeCore.obj("transfer.cancel", json("transfer" to tid)) } }
        }
    }
}
