package com.nexus.android.terminal

import android.content.Context
import android.graphics.*
import android.text.InputType
import android.util.LruCache
import android.view.*
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * Экран терминала: рисует снимок, который собирает Swift-ядро (SwiftTerm), принимает касания и ввод.
 * Эмуляцию терминала здесь не делаем: только отрисовка и ввод.
 */
class TerminalCanvasView(context: Context) : View(context) {
    var session: TerminalSession? = null
    var onGeometry: ((cols: Int, rows: Int, cw: Int, ch: Int) -> Unit)? = null
    var onSelection: ((String?) -> Unit)? = null
    var onTap: (() -> Unit)? = null

    private var snap: Snapshot? = null
    private val BACKGROUND = Color.rgb(0x0B, 0x0E, 0x14)
    private val density = resources.displayMetrics.density
    var fontSizeSp = 11f
        private set

    private val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.SUBPIXEL_TEXT_FLAG)
    private val fill = Paint()
    private val regular = Typeface.MONOSPACE
    private val bold = Typeface.create(Typeface.MONOSPACE, Typeface.BOLD)
    private val italic = Typeface.create(Typeface.MONOSPACE, Typeface.ITALIC)
    private val boldItalic = Typeface.create(Typeface.MONOSPACE, Typeface.BOLD_ITALIC)
    var cellW = 8f; private set
    var cellH = 16f; private set
    private var baseline = 12f

    private val bitmaps = object : LruCache<String, Bitmap>(48 * 1024 * 1024) {
        override fun sizeOf(key: String, value: Bitmap) = value.byteCount
    }
    private val bitmapPaint = Paint(Paint.FILTER_BITMAP_FLAG)

    // Выделение в координатах видимого экрана.
    private var selStart: IntArray? = null
    private var selEnd: IntArray? = null
    private var selecting = false
    private var scrollAcc = 0f
    private var cursorOn = true

    init {
        isFocusable = true
        isFocusableInTouchMode = true
        applyFont(11f)
        postDelayed(object : Runnable { override fun run() { cursorOn = !cursorOn; if (snap?.cursorHidden == false) invalidate(); postDelayed(this, 530) } }, 530)
    }

    private fun applyFont(sp: Float) {
        fontSizeSp = sp.coerceIn(2f, 30f)
        paint.textSize = fontSizeSp * density
        paint.typeface = regular
        cellW = paint.measureText("M")
        val fm = paint.fontMetrics
        cellH = Math.ceil((fm.descent - fm.ascent).toDouble()).toFloat()
        baseline = -fm.ascent
        notifyGeometry()
    }

    private fun notifyGeometry() {
        if (width <= 0 || height <= 0) return
        val c = max(2, (width / cellW).toInt()); val r = max(2, (height / cellH).toInt())
        onGeometry?.invoke(c, r, cellW.toInt(), cellH.toInt())
    }

    override fun onSizeChanged(w: Int, h: Int, ow: Int, oh: Int) { super.onSizeChanged(w, h, ow, oh); notifyGeometry() }

    fun setSnapshot(s: Snapshot?) { snap = s; postInvalidateOnAnimation() }
    fun hasBitmap(key: String) = bitmaps.get(key) != null
    fun putBitmap(key: String, b: Bitmap) { bitmaps.put(key, b) }

    // MARK: отрисовка

    override fun onDraw(canvas: Canvas) {
        // drawColor заливает всю область отсечения: без этого терминал закрашивает соседние элементы (строку вкладок).
        canvas.clipRect(0, 0, width, height)
        val s = snap
        if (s == null) { canvas.drawColor(BACKGROUND); return }
        canvas.drawColor(s.defBg)
        val cols = s.cols; val rows = s.rows
        // Фоны
        for (r in 0 until rows) {
            var c = 0
            while (c < cols) {
                val bg = s.bg[r * cols + c]
                var e = c + 1
                while (e < cols && s.bg[r * cols + e] == bg) e++
                if (bg != s.defBg) { fill.color = bg; canvas.drawRect(c * cellW, r * cellH, e * cellW, (r + 1) * cellH, fill) }
                c = e
            }
        }
        drawImages(canvas, s, below = true)
        // Текст
        for (r in 0 until rows) {
            val y = r * cellH + baseline
            for (c in 0 until cols) {
                val i = r * cols + c
                val t = s.text[i] ?: continue
                val st = s.style[i].toInt()
                if (st and 16 != 0) continue
                val b = st and 1 != 0; val it = st and 64 != 0
                paint.typeface = if (b && it) boldItalic else if (b) bold else if (it) italic else regular
                paint.color = s.fg[i]
                if (st and 32 != 0) paint.alpha = 140
                val x = c * cellW
                canvas.drawText(t, x, y, paint)
                val w = max(1, s.width[i].toInt()) * cellW
                if (st and 2 != 0) { fill.color = s.fg[i]; canvas.drawRect(x, y + 2f, x + w, y + 2f + max(1f, density), fill) }
                if (st and 128 != 0) { fill.color = s.fg[i]; canvas.drawRect(x, r * cellH + cellH / 2, x + w, r * cellH + cellH / 2 + max(1f, density), fill) }
            }
        }
        drawImages(canvas, s, below = false)
        // Выделение
        val a = selStart; val e = selEnd
        if (a != null && e != null) {
            fill.color = 0x553D8BFF
            val (s0, s1) = ordered(a, e)
            for (r in s0[1]..s1[1]) {
                val c0 = if (r == s0[1]) s0[0] else 0
                val c1 = if (r == s1[1]) s1[0] else cols - 1
                canvas.drawRect(c0 * cellW, r * cellH, (c1 + 1) * cellW, (r + 1) * cellH, fill)
            }
        }
        // Курсор
        if (!s.cursorHidden && (cursorOn || !hasFocus()) && s.cursorY < rows && session?.scrollOffset == 0) {
            val x = s.cursorX * cellW; val y = s.cursorY * cellH
            fill.color = if (s.cursorColor != 0) s.cursorColor else s.defFg
            when (s.cursorStyle) {
                1 -> canvas.drawRect(x, y + cellH - 3 * density, x + cellW, y + cellH, fill)
                2 -> canvas.drawRect(x, y, x + 2 * density, y + cellH, fill)
                else -> { fill.alpha = 150; canvas.drawRect(x, y, x + cellW, y + cellH, fill) }
            }
        }
    }

    private fun drawImages(canvas: Canvas, s: Snapshot, below: Boolean) {
        for (p in s.images) {
            if ((p.z < 0) != below) continue
            val bmp = bitmaps.get("${p.key}:${p.gen}") ?: continue
            val src = Rect(p.sx.coerceIn(0, bmp.width), p.sy.coerceIn(0, bmp.height), (p.sx + p.sw).coerceIn(0, bmp.width), (p.sy + p.sh).coerceIn(0, bmp.height))
            if (src.width() <= 0 || src.height() <= 0) continue
            // Ядро знает размер клетки целым числом; поправка возвращает картинку на настоящую сетку.
            val kx = cellW / max(1, cellW.toInt()); val ky = cellH / max(1, cellH.toInt())
            val left = p.col * cellW + p.ox * kx; val top = p.row * cellH + p.oy * ky
            val dw = (if (p.dw > 0) p.dw else src.width().toFloat()) * kx
            val dh = (if (p.dh > 0) p.dh else src.height().toFloat()) * ky
            canvas.drawBitmap(bmp, src, RectF(left, top, left + dw, top + dh), bitmapPaint)
        }
    }

    // MARK: касания

    private val scaleDetector = ScaleGestureDetector(context, object : ScaleGestureDetector.SimpleOnScaleGestureListener() {
        private var accum = 1f
        override fun onScaleBegin(d: ScaleGestureDetector): Boolean { accum = 1f; return true }
        override fun onScale(d: ScaleGestureDetector): Boolean {
            accum *= d.scaleFactor
            if (accum > 1.12f) { applyFont(fontSizeSp + 1); accum = 1f } else if (accum < 0.89f) { applyFont(fontSizeSp - 1); accum = 1f }
            return true
        }
    })

    private val gestures = GestureDetector(context, object : GestureDetector.SimpleOnGestureListener() {
        override fun onDown(e: MotionEvent) = true
        override fun onSingleTapUp(e: MotionEvent): Boolean {
            clearSelection()
            val ses = session
            // Программа с мышью: касание — щелчок по кнопке. Клавиатуру не открываем, иначе экран сжался бы и кнопки уехали.
            if (ses != null && ses.mouse && ses.scrollOffset == 0) {
                val c = cellAt(e.x, e.y)
                ses.mouseEvent("click", c[0], c[1])
                performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY)
            } else { requestFocus(); showKeyboard() }
            onTap?.invoke(); return true
        }
        override fun onLongPress(e: MotionEvent) {
            val p = cellAt(e.x, e.y)
            selStart = p; selEnd = p; selecting = true
            parent?.requestDisallowInterceptTouchEvent(true)
            performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
            invalidate()
        }
        override fun onScroll(e1: MotionEvent?, e2: MotionEvent, dx: Float, dy: Float): Boolean {
            if (selecting || scaleDetector.isInProgress) return false
            scrollAcc += -dy
            val lines = (scrollAcc / cellH).toInt()
            if (lines != 0) {
                scrollAcc -= lines * cellH
                val ses = session
                if (ses != null && ses.mouse) {
                    val c = cellAt(e2.x, e2.y)
                    repeat(min(abs(lines), 5)) { ses.mouseEvent(if (lines > 0) "wheelUp" else "wheelDown", c[0], c[1]) }
                } else if (snap?.alt == true) {
                    repeat(min(abs(lines), 5)) { ses?.sendKey(if (lines > 0) TerminalSession.Key.Up else TerminalSession.Key.Down) }
                } else ses?.scroll(-lines)
            }
            return true
        }
    })

    private fun cellAt(x: Float, y: Float): IntArray {
        val s = snap
        val c = (x / cellW).toInt().coerceIn(0, (s?.cols ?: 1) - 1)
        val r = (y / cellH).toInt().coerceIn(0, (s?.rows ?: 1) - 1)
        return intArrayOf(c, r)
    }

    private fun ordered(a: IntArray, b: IntArray): Pair<IntArray, IntArray> =
        if (a[1] < b[1] || (a[1] == b[1] && a[0] <= b[0])) a to b else b to a

    fun clearSelection() { if (selStart != null) { selStart = null; selEnd = null; selecting = false; onSelection?.invoke(null); invalidate() } }

    override fun onTouchEvent(ev: MotionEvent): Boolean {
        scaleDetector.onTouchEvent(ev)
        if (!scaleDetector.isInProgress) gestures.onTouchEvent(ev)
        if (selecting) {
            when (ev.actionMasked) {
                MotionEvent.ACTION_MOVE -> { selEnd = cellAt(ev.x, ev.y); invalidate() }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    selecting = false
                    val a = selStart; val e = selEnd; val ses = session
                    if (a != null && e != null && ses != null) {
                        val (s0, s1) = ordered(a, e)
                        Thread {
                            val text = runCatching { ses.selectedText(s0[0], s0[1], s1[0], s1[1]) }.getOrDefault("")
                            post { onSelection?.invoke(text.ifEmpty { null }) }
                        }.start()
                    }
                }
            }
        }
        if (ev.actionMasked == MotionEvent.ACTION_UP || ev.actionMasked == MotionEvent.ACTION_CANCEL) scrollAcc = 0f
        return true
    }

    // MARK: ввод

    // Иначе фокус остаётся на кнопке «Назад», и Enter с физической клавиатуры закрывает сеанс.
    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        post { requestFocus() }
    }

    fun showKeyboard() {
        requestFocus()
        (context.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager).showSoftInput(this, InputMethodManager.SHOW_IMPLICIT)
    }

    fun hideKeyboard() {
        (context.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager).hideSoftInputFromWindow(windowToken, 0)
    }

    override fun onCheckIsTextEditor() = true

    override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection {
        outAttrs.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        outAttrs.imeOptions = EditorInfo.IME_FLAG_NO_FULLSCREEN or EditorInfo.IME_FLAG_NO_EXTRACT_UI or EditorInfo.IME_ACTION_NONE
        return object : BaseInputConnection(this, false) {
            private var composing = ""
            private fun replaceComposing(text: CharSequence) {
                val ses = session ?: return
                val t = text.toString()
                if (composing.isNotEmpty()) repeat(composing.codePointCount(0, composing.length)) { ses.sendKey(TerminalSession.Key.Backspace) }
                if (t.isNotEmpty()) ses.sendText(t)
            }
            override fun commitText(text: CharSequence, newCursorPosition: Int): Boolean { replaceComposing(text); composing = ""; return true }
            override fun setComposingText(text: CharSequence, newCursorPosition: Int): Boolean { replaceComposing(text); composing = text.toString(); return true }
            override fun finishComposingText(): Boolean { composing = ""; return true }
            override fun deleteSurroundingText(before: Int, after: Int): Boolean {
                repeat(max(1, before)) { session?.sendKey(TerminalSession.Key.Backspace) }; return true
            }
            override fun sendKeyEvent(event: KeyEvent): Boolean {
                if (event.action == KeyEvent.ACTION_DOWN) handleKey(event)
                return true
            }
            override fun performEditorAction(actionCode: Int): Boolean { session?.sendKey(TerminalSession.Key.Enter); return true }
        }
    }

    private fun handleKey(e: KeyEvent): Boolean {
        val s = session ?: return false
        val key = when (e.keyCode) {
            KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER -> TerminalSession.Key.Enter
            KeyEvent.KEYCODE_DEL -> TerminalSession.Key.Backspace
            KeyEvent.KEYCODE_FORWARD_DEL -> TerminalSession.Key.Del
            KeyEvent.KEYCODE_TAB -> if (e.isShiftPressed) TerminalSession.Key.ShiftTab else TerminalSession.Key.Tab
            KeyEvent.KEYCODE_ESCAPE -> TerminalSession.Key.Esc
            KeyEvent.KEYCODE_DPAD_UP -> TerminalSession.Key.Up
            KeyEvent.KEYCODE_DPAD_DOWN -> TerminalSession.Key.Down
            KeyEvent.KEYCODE_DPAD_LEFT -> TerminalSession.Key.Left
            KeyEvent.KEYCODE_DPAD_RIGHT -> TerminalSession.Key.Right
            KeyEvent.KEYCODE_MOVE_HOME -> TerminalSession.Key.Home
            KeyEvent.KEYCODE_MOVE_END -> TerminalSession.Key.End
            KeyEvent.KEYCODE_PAGE_UP -> TerminalSession.Key.PgUp
            KeyEvent.KEYCODE_PAGE_DOWN -> TerminalSession.Key.PgDn
            KeyEvent.KEYCODE_INSERT -> TerminalSession.Key.Ins
            KeyEvent.KEYCODE_F1 -> TerminalSession.Key.F1
            KeyEvent.KEYCODE_F2 -> TerminalSession.Key.F2
            KeyEvent.KEYCODE_F3 -> TerminalSession.Key.F3
            KeyEvent.KEYCODE_F4 -> TerminalSession.Key.F4
            KeyEvent.KEYCODE_F5 -> TerminalSession.Key.F5
            KeyEvent.KEYCODE_F6 -> TerminalSession.Key.F6
            KeyEvent.KEYCODE_F7 -> TerminalSession.Key.F7
            KeyEvent.KEYCODE_F8 -> TerminalSession.Key.F8
            KeyEvent.KEYCODE_F9 -> TerminalSession.Key.F9
            KeyEvent.KEYCODE_F10 -> TerminalSession.Key.F10
            KeyEvent.KEYCODE_F11 -> TerminalSession.Key.F11
            KeyEvent.KEYCODE_F12 -> TerminalSession.Key.F12
            else -> null
        }
        if (key != null) { s.sendKey(key, e.isShiftPressed, e.isCtrlPressed, e.isAltPressed); return true }
        // Символ берётся без Ctrl и Alt: с ними раскладка обычно не даёт ничего.
        var uc = e.getUnicodeChar(e.metaState and (KeyEvent.META_CTRL_MASK or KeyEvent.META_ALT_MASK).inv())
        var alt = e.isAltPressed
        // Правый Alt (AltGr) на многих раскладках набирает отдельные символы.
        if (e.metaState and KeyEvent.META_ALT_RIGHT_ON != 0 && !e.isCtrlPressed && e.unicodeChar != 0 && e.unicodeChar != uc) {
            uc = e.unicodeChar; alt = false
        }
        // Ctrl в нелатинской раскладке: сочетание определяется по самой клавише.
        if (e.isCtrlPressed && uc > 127 && e.keyCode in KeyEvent.KEYCODE_A..KeyEvent.KEYCODE_Z) uc = 'a'.code + (e.keyCode - KeyEvent.KEYCODE_A)
        if (uc == 0 || e.keyCode == KeyEvent.KEYCODE_UNKNOWN) return false
        s.sendText(String(Character.toChars(uc and KeyCharacterMap.COMBINING_ACCENT_MASK.inv())), e.isCtrlPressed, alt)
        return true
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean = handleKey(event) || super.onKeyDown(keyCode, event)
}
