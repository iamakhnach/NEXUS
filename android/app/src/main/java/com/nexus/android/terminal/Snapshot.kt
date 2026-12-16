package com.nexus.android.terminal

import java.nio.ByteBuffer
import java.nio.ByteOrder

class ImagePlacement(
    val key: Long, val gen: Long, val w: Int, val h: Int,
    val sx: Int, val sy: Int, val sw: Int, val sh: Int,
    val col: Int, val row: Int, val ox: Int, val oy: Int, val dw: Float, val dh: Float, val z: Int,
)

/** Разобранный снимок экрана (формат NXT1, см. TerminalSnapshot.swift). */
class Snapshot(
    val cols: Int, val rows: Int, val cursorX: Int, val cursorY: Int, val cursorHidden: Boolean, val cursorStyle: Int,
    val alt: Boolean, val defFg: Int, val defBg: Int, val cursorColor: Int,
    val text: Array<String?>, val width: ByteArray, val style: ByteArray, val fg: IntArray, val bg: IntArray,
    val images: List<ImagePlacement>,
) {
    companion object {
        fun parse(bytes: ByteArray): Snapshot? {
            if (bytes.size < 30 || bytes[0] != 'N'.code.toByte() || bytes[1] != 'X'.code.toByte() || bytes[2] != 'T'.code.toByte() || bytes[3] != '1'.code.toByte()) return null
            val b = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
            b.position(4)
            val cols = b.short.toInt() and 0xFFFF; val rows = b.short.toInt() and 0xFFFF
            val cx = b.short.toInt() and 0xFFFF; val cy = b.short.toInt() and 0xFFFF
            val cf = b.get().toInt() and 0xFF
            val alt = b.get().toInt() != 0
            val defFg = b.int; val defBg = b.int; val curColor = b.int
            val n = cols * rows
            val text = arrayOfNulls<String>(n); val width = ByteArray(n); val style = ByteArray(n)
            val fg = IntArray(n); val bg = IntArray(n)
            for (r in 0 until rows) {
                b.get() // флаги строки
                for (c in 0 until cols) {
                    val i = r * cols + c
                    width[i] = b.get(); style[i] = b.get(); fg[i] = b.int; bg[i] = b.int
                    val len = b.get().toInt() and 0xFF
                    if (len > 0) { text[i] = String(bytes, b.position(), len, Charsets.UTF_8); b.position(b.position() + len) }
                }
            }
            val count = b.short.toInt() and 0xFFFF
            val images = ArrayList<ImagePlacement>(count)
            repeat(count) {
                val key = b.int.toLong() and 0xFFFFFFFFL; val gen = b.int.toLong() and 0xFFFFFFFFL
                val w = b.int; val h = b.int
                val sx = b.int; val sy = b.int; val sw = b.int; val sh = b.int
                val col = b.int; val row = b.int; val ox = b.int; val oy = b.int
                val dw = b.float; val dh = b.float; val z = b.int
                images.add(ImagePlacement(key, gen, w, h, sx, sy, sw, sh, col, row, ox, oy, dw, dh, z))
            }
            return Snapshot(cols, rows, cx, cy, cf and 1 != 0, (cf shr 2) and 7, alt, defFg, defBg, curColor, text, width, style, fg, bg, images)
        }
    }
}
