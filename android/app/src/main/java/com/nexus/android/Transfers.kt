package com.nexus.android

import android.content.ContentResolver
import android.net.Uri
import android.provider.DocumentsContract
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.nexus.android.core.SftpClient
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

class FileTransfer(val serverId: String, val title: String) {
    var done by mutableLongStateOf(0L)
    var total by mutableLongStateOf(0L)
    var error by mutableStateOf<String?>(null)
    var finished by mutableStateOf(false)
    var job: Job? = null
}

/** Передачи файлов живут дольше экрана: смена вкладки или сервера их не обрывает. */
object Transfers {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    val list = mutableStateListOf<FileTransfer>()
    /** Растёт после каждой завершённой передачи: экран файлов перечитывает каталог. */
    var completed by mutableIntStateOf(0)
        private set

    fun upload(serverId: String, sftp: SftpClient, resolver: ContentResolver, source: Uri, name: String, remote: String, size: Long, overwrite: Boolean) =
        run(serverId, "↑ $name") { t -> sftp.upload(resolver, source, remote, size, overwrite) { t.done = it.done; t.total = it.total } }

    fun download(serverId: String, sftp: SftpClient, resolver: ContentResolver, remote: String, name: String, target: Uri) =
        run(serverId, "↓ $name") { t ->
            var ok = false
            try {
                sftp.download(resolver, remote, target) { t.done = it.done; t.total = it.total }
                ok = true
            } finally {
                // Недокачанный файл не должен выглядеть готовым.
                if (!ok) withContext(NonCancellable + Dispatchers.IO) { runCatching { DocumentsContract.deleteDocument(resolver, target) } }
            }
        }

    private fun run(serverId: String, title: String, body: suspend (FileTransfer) -> Unit) {
        val t = FileTransfer(serverId, title)
        list.add(t)
        t.job = scope.launch {
            try { body(t) }
            catch (e: CancellationException) { t.error = "Отменено" }
            catch (e: Exception) { t.error = e.message }
            t.finished = true
            completed++
        }
    }
}
