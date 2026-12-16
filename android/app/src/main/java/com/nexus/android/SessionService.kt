package com.nexus.android

import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationChannelCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/** Пока есть соединение, не даёт системе выгрузить приложение и показывает это в уведомлении. */
class SessionService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_DISCONNECT) { disconnect?.invoke(); stopSelf(); return START_NOT_STICKY }
        NotificationManagerCompat.from(this).createNotificationChannel(
            NotificationChannelCompat.Builder(CHANNEL, NotificationManagerCompat.IMPORTANCE_LOW).setName("Соединение с сервером").build())
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP), PendingIntent.FLAG_IMMUTABLE)
        val stop = PendingIntent.getService(this, 1, Intent(this, SessionService::class.java).setAction(ACTION_DISCONNECT), PendingIntent.FLAG_IMMUTABLE)
        val notification = NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(android.R.drawable.stat_notify_sync_noanim)
            .setContentTitle("Подключено: " + intent?.getStringExtra(EXTRA_NAME).orEmpty())
            .setContentText("Соединение открыто")
            .setContentIntent(open)
            .addAction(0, "Отключить", stop)
            .setOngoing(true)
            .build()
        val type = if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE else 0
        ServiceCompat.startForeground(this, 1, notification, type)
        // Без приложения восстанавливать нечего: соединение живёт в его процессе.
        return START_NOT_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) { stopSelf() }

    companion object {
        private const val CHANNEL = "session"
        private const val EXTRA_NAME = "name"
        private const val ACTION_DISCONNECT = "disconnect"
        /** Задаёт модель приложения. */
        var disconnect: (() -> Unit)? = null

        fun start(context: Context, name: String) {
            // Из фона Android запускать сервис не разрешает: тогда он стартует при возврате.
            runCatching { ContextCompat.startForegroundService(context, Intent(context, SessionService::class.java).putExtra(EXTRA_NAME, name)) }
        }

        fun stop(context: Context) { context.stopService(Intent(context, SessionService::class.java)) }
    }
}
