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

    private var lockState by mutableStateOf(prefs.getBoolean("lock", false))

    /** Требовать разблокировку устройства при входе и скрывать экран от снимков. */
    var lock: Boolean
        get() = lockState
        set(v) { lockState = v; prefs.edit().putBoolean("lock", v).apply() }
}
