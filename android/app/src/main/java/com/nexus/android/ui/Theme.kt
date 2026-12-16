package com.nexus.android.ui

import android.app.Activity
import android.os.Build
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalView
import androidx.core.view.WindowCompat

private val Dark = darkColorScheme(
    primary = Color(0xFF5EE6C8), onPrimary = Color(0xFF00382D), secondaryContainer = Color(0xFF16433A), onSecondaryContainer = Color(0xFFB4F5E6), primaryContainer = Color(0xFF0F4D41), onPrimaryContainer = Color(0xFFB4F5E6),
    secondary = Color(0xFF8AB4F8), background = Color(0xFF0B0E14), onBackground = Color(0xFFE3E6EB),
    surface = Color(0xFF121722), onSurface = Color(0xFFE3E6EB), surfaceVariant = Color(0xFF1D2433), onSurfaceVariant = Color(0xFFB8BFCC),
    error = Color(0xFFFF6B6B), errorContainer = Color(0xFF5A1D1D), onErrorContainer = Color(0xFFFFD9D9),
    outline = Color(0xFF3A4458), outlineVariant = Color(0xFF262E3E),
    surfaceContainer = Color(0xFF161C29), surfaceContainerLow = Color(0xFF121722), surfaceContainerHigh = Color(0xFF1D2433), surfaceContainerHighest = Color(0xFF232B3C),
)
@Composable
fun NexusTheme(content: @Composable () -> Unit) {
    // Всегда тёмная: терминал и панели показателей выглядят одинаково при любой теме телефона.
    val scheme = Dark
    // Системные панели того же цвета, что и фон приложения, значки читаются в обеих темах.
    val view = LocalView.current
    SideEffect {
        val window = (view.context as? Activity)?.window ?: return@SideEffect
        window.statusBarColor = scheme.background.toArgb()
        // До Android 8 значки нижней панели всегда светлые, поэтому там она остаётся тёмной.
        window.navigationBarColor = if (Build.VERSION.SDK_INT >= 26) scheme.background.toArgb() else 0xFF000000.toInt()
        WindowCompat.getInsetsController(window, view).apply { isAppearanceLightStatusBars = false; isAppearanceLightNavigationBars = false }
    }
    MaterialTheme(colorScheme = scheme, content = content)
}

val Good = Color(0xFF4CD08B)
val Warn = Color(0xFFF5B942)
val Bad = Color(0xFFFF6B6B)

fun levelColor(fraction: Double) = when { fraction >= 0.9 -> Bad; fraction >= 0.7 -> Warn; else -> Good }

fun fmtBytes(b: Long): String {
    if (b < 1024) return "$b Б"
    val u = arrayOf("КБ", "МБ", "ГБ", "ТБ", "ПБ")
    var v = b / 1024.0; var i = 0
    while (v >= 1024 && i < u.lastIndex) { v /= 1024; i++ }
    return (if (v >= 100) "%.0f" else if (v >= 10) "%.1f" else "%.2f").format(java.util.Locale("ru"), v) + " " + u[i]
}
fun fmtRate(b: Double) = fmtBytes(b.toLong()) + "/с"
fun fmtDuration(sec: Double): String {
    val s = sec.toLong(); val d = s / 86400; val h = s % 86400 / 3600; val m = s % 3600 / 60
    return if (d > 0) "$d д $h ч" else if (h > 0) "$h ч $m мин" else "$m мин ${s % 60} с"
}
