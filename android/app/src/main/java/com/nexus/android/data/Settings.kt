package com.nexus.android.data

import android.content.Context
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue

/** Настройки защиты. */
class Settings(ctx: Context) {
    private val prefs = ctx.getSharedPreferences("settings", Context.MODE_PRIVATE)
    private var historyState by mutableStateOf(prefs.getBoolean("history", true))

    /** Сохранять ли текст терминалов между запусками. */
    var history: Boolean
        get() = historyState
        set(v) { historyState = v; prefs.edit().putBoolean("history", v).apply() }
}
