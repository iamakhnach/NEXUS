package com.nexus.android.ui

import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.material.icons.filled.*
import androidx.compose.material.icons.Icons
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.background
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.nexus.android.AppModel
import com.nexus.android.core.*
import kotlinx.coroutines.delay
import org.json.JSONObject


/** Лёгкий обзор без агента: один скрипт по SSH раз в несколько секунд, разбор в ядре. */
@Composable
fun DashboardScreen(m: AppModel, conn: Connection) {
    var info by remember(conn) { mutableStateOf<JSONObject?>(null) }
    var snap by remember(conn) { mutableStateOf<JSONObject?>(null) }
    var error by remember(conn) { mutableStateOf<String?>(null) }
    val cpuHist = remember(conn) { mutableStateListOf<Float>() }
    val rxHist = remember(conn) { mutableStateListOf<Float>() }
    val txHist = remember(conn) { mutableStateListOf<Float>() }

    LaunchedEffect(conn) {
        try {
            val r = conn.script("metrics.staticScript")
            info = NativeCore.objIO("metrics.parseStatic", json("output" to r.stdout))
        } catch (e: kotlinx.coroutines.CancellationException) { throw e } catch (e: Exception) { error = e.message }
        val key = "srv-${conn.id}"
        NativeCore.objIO("metrics.reset", json("key" to key))
        var firstProc = true
        while (true) {
            try {
                val cmd = NativeCore.objIO("metrics.sampleScript", json("processes" to true, "interfaces" to false)).getString("command")
                val r = conn.exec(cmd, 20.0)
                val s = NativeCore.objIO("metrics.parseSample", json("key" to key, "output" to r.stdout))
                if (!s.has("error")) {
                    snap = s; error = null
                    s.obj("cpu")?.dbl("usage")?.let { cpuHist.add(it.toFloat()); if (cpuHist.size > 60) cpuHist.removeAt(0) }
                    s.obj("network")?.let { n ->
                        n.dbl("rxRate")?.let { rxHist.add(it.toFloat()); if (rxHist.size > 60) rxHist.removeAt(0) }
                        n.dbl("txRate")?.let { txHist.add(it.toFloat()); if (txHist.size > 60) txHist.removeAt(0) }
                    }
                }
            } catch (e: kotlinx.coroutines.CancellationException) { throw e } catch (e: Exception) { error = e.message }
            delay(3000)
        }
    }

    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(14.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        val s = snap
        if (s == null && error == null) Box(Modifier.fillMaxWidth().padding(40.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator(color = Accent) }
        if (s != null) {
            Heading("Показатели системы")
            Grid(metrics(s))

            Heading("Сеть")
            s.obj("network")?.let { n ->
                Panel {
                    CardTitle(Icons.Default.ArrowDownward, "Приём")
                    Value(fmtRate(n.dbl("rxRate") ?: 0.0))
                    Spark(rxHist, color = Accent)
                    Spacer(Modifier.height(4.dp))
                    CardTitle(Icons.Default.ArrowUpward, "Передача")
                    Value(fmtRate(n.dbl("txRate") ?: 0.0))
                    Spark(txHist, color = Good)
                    n.int("establishedConnections")?.let { Muted("Соединений: $it") }
                }
            }
            s.obj("cpu")?.let { cpu ->
                Heading("Процессор")
                Panel {
                    Spark(cpuHist, max = 100f, color = Accent)
                    cpu.arr("perCore")?.takeIf { it.length() > 1 }?.let { pc ->
                        Muted("По ядрам")
                        Row(Modifier.fillMaxWidth().height(40.dp), horizontalArrangement = Arrangement.spacedBy(3.dp), verticalAlignment = Alignment.Bottom) {
                            for (k in 0 until pc.length()) {
                                val v = pc.optDouble(k, 0.0).coerceIn(0.0, 100.0)
                                Box(Modifier.weight(1f).fillMaxHeight().clip(RoundedCornerShape(3.dp)).background(MaterialTheme.colorScheme.surfaceContainerHighest), contentAlignment = Alignment.BottomCenter) {
                                    Box(Modifier.fillMaxWidth().fillMaxHeight((v / 100).toFloat().coerceAtLeast(0.08f)).background(barColor(v / 100)))
                                }
                            }
                        }
                    }
                }
            }
            s.obj("disk")?.arr("filesystems")?.objects()?.takeIf { it.isNotEmpty() }?.let { fs ->
                Heading("Диски")
                Panel {
                    for (f in fs.take(8)) {
                        val total = f.optLong("totalBytes"); val used = f.optLong("usedBytes")
                        val frac = if (total > 0) used.toDouble() / total else 0.0
                        Row {
                            Text(f.optString("mountPoint"), Modifier.weight(1f), maxLines = 1, fontWeight = FontWeight.Medium)
                            Muted("${fmtBytes(used)} из ${fmtBytes(total)}")
                        }
                        Bar(frac)
                    }
                }
            }
            s.arr("topCPU")?.objects()?.takeIf { it.isNotEmpty() }?.let { p ->
                Heading("Нагружают процессор")
                Panel {
                    for (e in p.take(5)) Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(e.optString("command"), Modifier.weight(1f).padding(end = 8.dp), maxLines = 1, overflow = TextOverflow.Ellipsis, fontFamily = FontFamily.Monospace, fontSize = 12.sp)
                        Text(percent(e.optDouble("cpu")), fontWeight = FontWeight.SemiBold, fontSize = 13.sp)
                    }
                }
            }
        }
        info?.let { i ->
            Heading("О сервере")
            Panel {
                Text(i.str("hostname") ?: "Сервер", fontWeight = FontWeight.SemiBold, style = MaterialTheme.typography.titleMedium)
                listOfNotNull(i.str("distribution"), i.str("kernel"), i.str("architecture")).takeIf { it.isNotEmpty() }?.let { Muted(it.joinToString(" · ")) }
                i.str("cpuModel")?.let { Muted("$it · ${i.int("logicalCPUs") ?: "?"} потоков") }
                i.arr("addresses")?.let { a -> if (a.length() > 0) Text((0 until a.length()).joinToString(", ") { a.getString(it) }, fontFamily = FontFamily.Monospace, fontSize = 12.sp) }
            }
        }
    }
}

private val Accent = Color(0xFF3B82F6)

private class Metric(val icon: ImageVector, val title: String, val value: String, val fraction: Double? = null, val note: String? = null)

private fun percent(v: Double) = String.format(java.util.Locale("ru"), "%.1f%%", v)
private fun degrees(v: Double) = String.format(java.util.Locale("ru"), "%.0f °C", v)
private fun barColor(f: Double) = if (f >= 0.9) Bad else if (f >= 0.75) Warn else Accent

/** Плитки главных показателей. Того, чего сервер не сообщает (видеокарта, датчики), на экране нет. */
private fun metrics(s: JSONObject): List<Metric> {
    val out = ArrayList<Metric>()
    s.obj("cpu")?.let { c -> val u = c.dbl("usage"); out.add(Metric(Icons.Default.Memory, "Загрузка ЦП", u?.let(::percent) ?: "…", u?.div(100))) }
    val temps = s.arr("temperatures")?.objects() ?: emptyList()
    (temps.filter { it.optString("group") == "cpu" }.ifEmpty { temps }).maxOfOrNull { it.optDouble("celsius") }?.let {
        out.add(Metric(Icons.Default.Thermostat, "Температура ЦП", degrees(it)))
    }
    s.arr("gpus")?.objects()?.forEachIndexed { i, g ->
        val n = if ((s.arr("gpus")?.length() ?: 0) > 1) " ${i + 1}" else ""
        g.dbl("utilization")?.let { out.add(Metric(Icons.Default.Layers, "Загрузка ГП$n", percent(it), it / 100, g.str("name"))) }
        g.dbl("temperature")?.let { out.add(Metric(Icons.Default.Thermostat, "Температура ГП$n", degrees(it))) }
        val used = g.dbl("vramUsed"); val total = g.dbl("vramTotal")
        if (used != null && total != null && total > 0) out.add(Metric(Icons.Default.DeveloperBoard, "Видеопамять$n", percent(used / total * 100), used / total, "${fmtBytes(used.toLong())} из ${fmtBytes(total.toLong())}"))
    }
    s.obj("memory")?.let { m ->
        val total = m.optLong("total"); val used = (total - m.optLong("available")).coerceAtLeast(0)
        if (total > 0) out.add(Metric(Icons.Default.Storage, "Память", percent(used * 100.0 / total), used.toDouble() / total, "${fmtBytes(used)} из ${fmtBytes(total)}"))
        val st = m.optLong("swapTotal"); val su = (st - m.optLong("swapFree")).coerceAtLeast(0)
        if (st > 0) out.add(Metric(Icons.Default.SwapHoriz, "Подкачка", percent(su * 100.0 / st), su.toDouble() / st, "${fmtBytes(su)} из ${fmtBytes(st)}"))
    }
    val fs = s.obj("disk")?.arr("filesystems")?.objects()
    (fs?.firstOrNull { it.optString("mountPoint") == "/" } ?: fs?.firstOrNull())?.let { f ->
        val total = f.optLong("totalBytes"); val used = f.optLong("usedBytes")
        if (total > 0) out.add(Metric(Icons.Default.Album, "Диск " + f.optString("mountPoint"), percent(used * 100.0 / total), used.toDouble() / total, "${fmtBytes(used)} из ${fmtBytes(total)}"))
    }
    s.obj("cpu")?.dbl("load1")?.let { out.add(Metric(Icons.Default.Speed, "Нагрузка", String.format(java.util.Locale("ru"), "%.2f", it), note = "за минуту")) }
    s.dbl("uptime")?.let { out.add(Metric(Icons.Default.Schedule, "Работает", fmtDuration(it))) }
    return out
}

@Composable
private fun Grid(items: List<Metric>) {
    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
        for (pair in items.chunked(2)) Row(Modifier.height(IntrinsicSize.Min), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            for (m in pair) Panel(Modifier.weight(1f).fillMaxHeight()) {
                CardTitle(m.icon, m.title)
                Value(m.value)
                m.fraction?.let { Bar(it) }
                m.note?.let { Muted(it) }
            }
            if (pair.size == 1) Spacer(Modifier.weight(1f))
        }
    }
}

@Composable
private fun Panel(modifier: Modifier = Modifier.fillMaxWidth(), content: @Composable ColumnScope.() -> Unit) {
    Surface(modifier, shape = RoundedCornerShape(18.dp), color = MaterialTheme.colorScheme.surfaceContainer, border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant)) {
        Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp), content = content)
    }
}

@Composable
private fun Heading(text: String) = Text(text, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold, modifier = Modifier.padding(top = 4.dp))

@Composable
private fun CardTitle(icon: ImageVector, title: String) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Icon(icon, null, Modifier.size(18.dp), tint = Accent)
        Spacer(Modifier.width(8.dp))
        Text(title, color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
private fun Value(text: String) = Text(text, fontSize = 22.sp, fontWeight = FontWeight.Bold, maxLines = 1)

@Composable
private fun Muted(text: String) = Text(text, maxLines = 2, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)

@Composable
private fun Bar(frac: Double) {
    Box(Modifier.fillMaxWidth().height(6.dp).clip(RoundedCornerShape(3.dp)).background(MaterialTheme.colorScheme.surfaceContainerHighest)) {
        Box(Modifier.fillMaxHeight().fillMaxWidth(frac.toFloat().coerceIn(0.02f, 1f)).clip(RoundedCornerShape(3.dp)).background(barColor(frac)))
    }
}

@Composable
private fun Spark(values: List<Float>, max: Float? = null, color: Color) {
    Canvas(Modifier.fillMaxWidth().height(40.dp)) {
        if (values.size < 2) return@Canvas
        val top = max ?: values.max().coerceAtLeast(1f)
        val path = Path()
        values.forEachIndexed { i, v ->
            val x = size.width * i / (values.size - 1)
            val y = size.height - size.height * (v / top).coerceIn(0f, 1f)
            if (i == 0) path.moveTo(x, y) else path.lineTo(x, y)
        }
        drawPath(path, color, style = Stroke(width = 3f))
    }
}
