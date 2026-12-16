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

    private var clipboardState by mutableStateOf(prefs.getBoolean("clipboardWrite", true))

    /** Разрешить программам на сервере писать в буфер обмена (OSC 52). */
    var clipboardWrite: Boolean
        get() = clipboardState
        set(v) { clipboardState = v; prefs.edit().putBoolean("clipboardWrite", v).apply() }
}
