import Foundation
import NEXUSLogic

// Проверки логики Android-ядра на хосте (без SSH): swift run LogicChecks
nonisolated(unsafe) var failed = 0
nonisolated(unsafe) var total = 0
func check(_ name: String, _ ok: @autoclosure () -> Bool, _ detail: @autoclosure () -> String = "") {
    total += 1
    if ok() { print("  ok  \(name)") } else { failed += 1; print("  FAIL \(name) \(detail())") }
}

func js(_ s: String) -> String {
    let d = (try? JSONSerialization.data(withJSONObject: [s], options: [])) ?? Data()
    let arr = String(decoding: d, as: UTF8.self)
    return String(arr.dropFirst().dropLast())
}
func obj(_ s: String) -> [String: Any] { (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? [:] }

// MARK: Локализация
print("Строки")
let strings = StringsFile.parse("/* c */\n\"a.b\" = \"Привет \\\"мир\\\"\\nстрока\";\n// x\n\"k\" = \"v\";")
check("разбор .strings", strings["a.b"] == "Привет \"мир\"\nстрока" && strings["k"] == "v", "\(strings)")

// MARK: Команды, процессы, службы
print("Команды и скрипты")
let defaults = (try? JSONSerialization.jsonObject(with: Data(LogicAPI.call("cmd.defaults", "{}").utf8))) as? [[String: Any]] ?? []
check("команды по умолчанию", defaults.count >= 15, "\(defaults.count)")
check("в команде есть текст", defaults.allSatisfy { ($0["text"] as? String)?.isEmpty == false })
let cmd = obj(LogicAPI.call("proc.script", "{}"))["command"] as? String ?? ""
check("скрипт процессов — base64-обёртка", cmd.hasPrefix("printf %s ") && cmd.hasSuffix("| base64 -d | sh"))
check("рендер параметров экранирует", obj(LogicAPI.call("cmd.render", #"{"text":"ping {{h}}","values":{"h":"a; rm -rf /"}}"#))["text"] as? String == "ping 'a; rm -rf /'")
check("опасная команда распознаётся", obj(LogicAPI.call("cmd.safety", #"{"text":"rm -rf /tmp/x"}"#))["dangerous"] as? Bool == true)
check("обычная команда не опасна", obj(LogicAPI.call("cmd.safety", #"{"text":"uptime"}"#))["dangerous"] as? Bool == false)
check("плохое имя службы отклоняется", obj(LogicAPI.call("svc.detailsScript", #"{"unit":"a;b"}"#))["error"] != nil)
check("kill строится", obj(LogicAPI.call("proc.kill", #"{"pid":42,"force":true}"#))["command"] as? String == "kill -s KILL -- 42")
check("действие службы", obj(LogicAPI.call("svc.actionScript", #"{"unit":"nginx.service","action":"restart"}"#))["needsConfirmation"] as? Bool == true)

// MARK: Разбор ответов сервера на фикстурах
print("Разбор метрик")
let sample = """
@@begin
@@uptime
12345.67 9999.0
@@loadavg
0.50 0.40 0.30 1/200 999
@@meminfo
MemTotal:       16000000 kB
MemFree:         2000000 kB
MemAvailable:    8000000 kB
Buffers:          100000 kB
Cached:          3000000 kB
SwapTotal:       2000000 kB
SwapFree:        2000000 kB
@@end
"""
let parsed = LogicAPI.call("metrics.parseSample", "{\"key\":\"t\",\"output\":\(js(sample))}")
check("разбор образца", obj(parsed)["memory"] != nil || obj(parsed)["error"] as? String == "incomplete", parsed)

let svc = """
@@begin
@@systemd
yes
@@units
nginx.service loaded active running A web server
cron.service loaded failed failed Cron
@@files
nginx.service enabled
cron.service disabled
@@end
"""
let svcJSON = LogicAPI.call("svc.parseList", "{\"output\":\(js(svc))}")
let units = obj(svcJSON)["units"] as? [[String: Any]] ?? []
check("службы разобраны", units.count == 2 && units[1]["isActive"] as? Bool == true && units[0]["isFailed"] as? Bool == true, svcJSON)

// MARK: Терминал
print("Терминал")
struct Snap {
    var cols = 0, rows = 0, curX = 0, curY = 0
    var cells: [[(text: String, fg: UInt32, bg: UInt32, style: UInt8, width: Int8)]] = []
    var images: [(key: UInt32, w: Int, h: Int, col: Int, row: Int, dw: Float, dh: Float, z: Int)] = []
    var defFg: UInt32 = 0, defBg: UInt32 = 0
    init(_ d: Data) {
        var o = 0
        func u8() -> UInt8 { defer { o += 1 }; return d[d.startIndex + o] }
        func u16() -> Int { Int(u8()) | Int(u8()) << 8 }
        func u32() -> UInt32 { UInt32(u8()) | UInt32(u8()) << 8 | UInt32(u8()) << 16 | UInt32(u8()) << 24 }
        func i32() -> Int { Int(Int32(bitPattern: u32())) }
        func f32() -> Float { Float(bitPattern: u32()) }
        o = 4
        cols = u16(); rows = u16(); curX = u16(); curY = u16(); _ = u8(); _ = u8()
        defFg = u32(); defBg = u32(); _ = u32()
        for _ in 0..<rows {
            _ = u8()
            var row: [(String, UInt32, UInt32, UInt8, Int8)] = []
            for _ in 0..<cols {
                let w = Int8(bitPattern: u8()); let st = u8(); let fg = u32(); let bg = u32(); let n = Int(u8())
                let t = String(decoding: d[(d.startIndex + o)..<(d.startIndex + o + n)], as: UTF8.self); o += n
                row.append((t, fg, bg, st, w))
            }
            cells.append(row)
        }
        let n = u16()
        for _ in 0..<n {
            let key = u32(); _ = u32(); let w = Int(u32()); let h = Int(u32())
            _ = i32(); _ = i32(); _ = i32(); _ = i32()
            let c = i32(); let r = i32(); _ = i32(); _ = i32(); let dw = f32(); let dh = f32(); let z = i32()
            images.append((key, w, h, c, r, dw, dh, z))
        }
    }
    func line(_ r: Int) -> String { cells[r].map { $0.text.isEmpty ? " " : $0.text }.joined() }
}

let engine = TerminalEngine(cols: 40, rows: 10, cellWidth: 10, cellHeight: 20)
var replies: [UInt8] = []
engine.onSend = { replies += $0 }
engine.feed(Array("Привет \u{1b}[1;31mRED\u{1b}[0m \u{1b}[38;2;1;2;3mTC\u{1b}[0m\r\nline2".utf8))
var s = Snap(engine.snapshot())
check("размер экрана", s.cols == 40 && s.rows == 10)
check("кириллица", s.line(0).hasPrefix("Привет RED TC"), s.line(0))
check("вторая строка", s.line(1).hasPrefix("line2"))
check("жирный красный", s.cells[0][7].style & 1 == 1 && s.cells[0][7].fg != s.defFg)
check("truecolor", s.cells[0][11].fg == 0xFF010203, String(s.cells[0][11].fg, radix: 16))
check("курсор после текста", s.curY == 1 && s.curX == 5)

engine.feed(Array("\u{1b}[c".utf8))
check("ответ на DA", !replies.isEmpty && replies.first == 0x1b, "\(replies)")

// Sixel: 1 столбец из 6 пикселей красного цвета
engine.feed(Array("\r\n\u{1b}Pq#0;2;100;0;0#0!6~\u{1b}\\".utf8))
s = Snap(engine.snapshot())
check("Sixel даёт картинку", s.images.count == 1 && s.images[0].key & 0x8000_0000 != 0, "\(s.images)")
if let k = s.images.first?.key, let px = engine.imagePixels(key: k) {
    check("Sixel пиксели RGBA", px.count == 8 + s.images[0].w * s.images[0].h * 4 && px[8] > 200 && px[9] < 60, "\(px.count)")
} else { check("Sixel пиксели", false) }

// iTerm2: PNG 1x1
let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg=="
engine.feed(Array("\u{1b}]1337;File=inline=1;width=3;height=2:\(png)\u{07}\r\n".utf8))
s = Snap(engine.snapshot())
check("iTerm2 PNG даёт картинку", s.images.count >= 2, "\(s.images.count)")

// Kitty: прямой RGBA 2x1 (a=T передать и показать)
let rgba = Data([255, 0, 0, 255, 0, 255, 0, 255]).base64EncodedString()
engine.feed(Array("\u{1b}_Ga=T,f=32,s=2,v=1,i=7;\(rgba)\u{1b}\\\r\n".utf8))
s = Snap(engine.snapshot())
check("Kitty даёт картинку", s.images.contains { $0.key == 7 }, "\(s.images.map { $0.key })")
check("пиксели Kitty", engine.imagePixels(key: 7).map { $0.count == 8 + 8 } ?? false)

engine.resize(cols: 20, rows: 5, cellWidth: 8, cellHeight: 16)
s = Snap(engine.snapshot())
check("изменение размера", s.cols == 20 && s.rows == 5)

// Пустые клетки должны иметь цвет фона терминала, а не цвет текста.
do {
    let t = TerminalEngine(cols: 10, rows: 2, cellWidth: 8, cellHeight: 16)
    t.feed(Array("a".utf8))
    let d = [UInt8](t.snapshot())
    func u32(_ o: Int) -> UInt32 { (0..<4).reduce(UInt32(0)) { $0 | UInt32(d[o + $1]) << UInt32(8 * $1) } }
    // Заголовок 26 байт, флаг строки 1; первая клетка «a» занимает 12 байт, фон второй — со смещения 6.
    let defBg = u32(18)
    check("фон пустой клетки равен фону терминала", u32(27 + 12 + 6) == defBg && defBg == 0xFF0B0E14)
}

// Раздел ИИ: реестр настольного приложения → список моделей и скрипты запуска.
do {
    let reg = """
    {"version":1,"migratedFromLegacy":true,"searchPaths":[],"endpoints":[],
     "runtimes":[{"id":"rt-1","serverID":"02171C06-31E3-4E5F-9926-185A6A97E41D","kind":"llamaCpp","name":"llama.cpp","binaryPath":"~/llama/llama-server","cliPath":"~/llama/llama-cli","detectedAt":"2026-11-17T04:33:58Z"}],
     "artifacts":[{"id":"m-1","serverID":"02171C06-31E3-4E5F-9926-185A6A97E41D","path":"/home/u/Models/A/a.gguf","format":"gguf","source":"discovered","missing":false}],
     "configs":[{"id":"cfg-1","name":"A","runtime":"llamaCpp","values":{"-c":"8192","-ngl":"3"},"extraArgs":[],"startTimeoutSeconds":240,"stopTimeoutSeconds":30}],
     "instances":[{"id":"i-abc","name":"Модель A","serverID":"02171C06-31E3-4E5F-9926-185A6A97E41D","artifactID":"m-1","configID":"cfg-1","runtimeID":"rt-1","host":"0.0.0.0","port":8081,"apiKeyFile":"~/.config/k","createdAt":"2026-11-17T09:54:52Z"}]}
    """
    func ai(_ m: String, _ a: [String: Any]) -> String { LogicAPI.call(m, String(decoding: try! JSONSerialization.data(withJSONObject: a), as: UTF8.self)) }
    let models = ai("ai.models", ["registry": reg])
    check("ИИ: модель из реестра читается", models.contains("Модель A") && !models.contains("problem"), models)
    let start = ai("ai.script", ["registry": reg, "instance": "i-abc", "action": "start"])
    check("ИИ: скрипт запуска строится", start.contains("command") && start.contains("startTimeout"), String(start.prefix(200)))
    let status = ai("ai.parseStatus", ["output": "@@begin\n@@state\nrunning|12|\n@@port\nlistening\n@@health\n200\n@@end\n"])
    check("ИИ: состояние разбирается", status.contains("\"running\":true") && status.contains("\"ready\":true"), status)
}

// Мышь в терминале: щелчок и колесо кодируются только когда программа их включила.
do {
    var sent = ""
    let t = TerminalEngine(cols: 80, rows: 24, cellWidth: 8, cellHeight: 16)
    t.onSend = { sent += String(decoding: $0, as: UTF8.self) }
    check("мышь выключена — щелчок не уходит", !t.mouse(.click, col: 4, row: 2) && sent.isEmpty, sent)
    t.feed([UInt8]("\u{1b}[?1000h\u{1b}[?1006h".utf8))
    _ = t.mouse(.click, col: 4, row: 2)
    check("щелчок: нажатие и отпускание в SGR", sent == "\u{1b}[<0;5;3M\u{1b}[<0;5;3m", sent.debugDescription)
    sent = ""; _ = t.mouse(.wheelUp, col: 0, row: 0)
    check("колесо вверх", sent == "\u{1b}[<64;1;1M", sent.debugDescription)
}

// Сжатые картинки Kitty (так их присылает MCSM): распаковка для Android.
do {
    let packed: [UInt8] = [120, 156, 99, 96, 100, 98, 102, 97, 101, 99, 231, 224, 228, 226, 102, 24, 101, 15, 59, 54, 0, 156, 55, 10, 81]
    let expected = (0..<40).flatMap { _ in (0..<12).map { UInt8($0) } }
    check("распаковка zlib", TerminalEngine.inflate(packed, limit: expected.count) == expected)
    check("распаковка: не помещается — отказ", TerminalEngine.inflate(packed, limit: 100) == nil)
}

// История терминала: сохраняется текстом и возвращается в новый сеанс.
do {
    let a = TerminalEngine(cols: 40, rows: 5, cellWidth: 8, cellHeight: 16)
    a.feed([UInt8]((1...12).map { "строка \($0)" }.joined(separator: "\r\n").utf8))
    let saved = a.historyText()
    check("история: все строки, включая ушедшие за экран", saved.hasPrefix("строка 1\n") && saved.hasSuffix("строка 12"), saved)
    let b = TerminalEngine(cols: 40, rows: 5, cellWidth: 8, cellHeight: 16)
    b.restoreHistory(saved + "\u{1B}[2J")
    check("история восстанавливается, управляющие коды не исполняются", b.historyText().hasPrefix("строка 1\n") && b.historyText().contains("[2J") && b.historyText().contains("прежний сеанс"), b.historyText())
}

// Ввод: клавиши с модификаторами и вставка кодируются по режимам программы.
do {
    var sent = ""
    let t = TerminalEngine(cols: 80, rows: 24, cellWidth: 8, cellHeight: 16)
    t.onSend = { sent += String(decoding: $0, as: UTF8.self) }
    func key(_ name: String, _ mods: Int = 0, _ expected: String, _ label: String) {
        sent = ""; t.sendKey(name, modifiers: mods)
        check(label, sent == expected, sent.debugDescription)
    }
    key("ArrowUp", 0, "\u{1b}[A", "стрелка вверх")
    key("ArrowLeft", 4, "\u{1b}[1;5D", "Ctrl+←")
    key("ArrowRight", 3, "\u{1b}[1;4C", "Shift+Alt+→")
    key("Home", 0, "\u{1b}[H", "Home")
    key("Delete", 0, "\u{1b}[3~", "Delete")
    key("Insert", 0, "\u{1b}[2~", "Insert")
    key("PageUp", 0, "\u{1b}[5~", "PageUp")
    key("F1", 0, "\u{1b}OP", "F1")
    key("F5", 0, "\u{1b}[15~", "F5")
    key("F12", 4, "\u{1b}[24;5~", "Ctrl+F12")
    key("Tab", 1, "\u{1b}[Z", "Shift+Tab")
    key("Enter", 0, "\r", "Enter")
    key("Backspace", 0, "\u{7f}", "Backspace")
    key("Escape", 0, "\u{1b}", "Esc")
    key("c", 4, "\u{3}", "Ctrl+C")
    key("d", 4, "\u{4}", "Ctrl+D")
    key("z", 4, "\u{1a}", "Ctrl+Z")
    key("x", 2, "\u{1b}x", "Alt+X")
    key("c", 6, "\u{1b}\u{3}", "Ctrl+Alt+C")
    key("я", 0, "я", "символ без модификаторов — текст")
    t.feed([UInt8]("\u{1b}[?1h".utf8))
    key("ArrowUp", 0, "\u{1b}OA", "application cursor")
    t.feed([UInt8]("\u{1b}[?1l".utf8))

    sent = ""; t.sendText("привет 👍")
    check("набор текста", sent == "привет 👍", sent.debugDescription)
    sent = ""
    check("одна строка вставляется", t.paste("ls -la") && sent == "ls -la", sent.debugDescription)
    sent = ""
    check("несколько строк без bracketed paste требуют подтверждения", !t.paste("a\nb") && sent.isEmpty, sent.debugDescription)
    check("после подтверждения строки уходят с CR", t.paste("a\r\nb", allowUnsafe: true) && sent == "a\rb", sent.debugDescription)
    t.feed([UInt8]("\u{1b}[?2004h".utf8))
    sent = ""
    check("bracketed paste", t.paste("a\nb") && sent == "\u{1b}[200~a\nb\u{1b}[201~", sent.debugDescription)
    sent = ""
    check("конец вставки внутри текста отклоняется", !t.paste("x\u{1b}[201~rm -rf /\n") && sent.isEmpty, sent.debugDescription)
    check("и вырезается даже после подтверждения", t.paste("x\u{1b}[201~y", allowUnsafe: true) && sent == "\u{1b}[200~x [201~y\u{1b}[201~", sent.debugDescription)
}

// Выделение по всей истории и поиск.
do {
    let t = TerminalEngine(cols: 20, rows: 4, cellWidth: 8, cellHeight: 16)
    let long = String(repeating: "а", count: 30)
    t.feed([UInt8](("первая строка\r\n" + long + "\r\n" + (1...10).map { "номер \($0)" }.joined(separator: "\r\n")).utf8))
    check("без выделения участков нет", t.selectionSpans == nil && t.selectionText.isEmpty)
    t.select(action: 3)
    check("всё: вся история, мягкий перенос склеен", t.selectionText.hasPrefix("первая строка\n" + long + "\nномер 1\n"), t.selectionText.debugDescription)
    t.select(action: 2)
    t.select(action: 0, col: 1, row: 3, mode: 1)
    check("выделение слова", t.selectionText == "номер", t.selectionText.debugDescription)
    t.select(action: 0, col: 2, row: 2, mode: 2)
    check("выделение строки", t.selectionText.trimmingCharacters(in: .whitespacesAndNewlines) == "номер 9", t.selectionText.debugDescription)
    t.feed([UInt8]("\r\nещё".utf8))
    check("новый вывод не сбивает выделение", t.selectionText.trimmingCharacters(in: .whitespacesAndNewlines) == "номер 9", t.selectionText.debugDescription)
    t.select(action: 2)
    let found = t.find("первая", forward: false)
    check("поиск находит за пределами экрана и прокручивает", found?.total == 1 && t.scrollOffset > 0 && t.selectionText == "первая" && t.selectionSpans?.first?[1] == 0, "\(String(describing: found)) \(t.selectionText)")
    check("поиск без совпадений", t.find("нет такого", forward: true) == nil && t.selectionSpans == nil)
    let many = t.find("номер", forward: true), next = t.find("номер", forward: true)
    check("переход между совпадениями", many?.total == 10 && next?.index != many?.index, "\(String(describing: many)) \(String(describing: next))")
}

print(failed == 0 ? "\nВсе проверки пройдены (\(total))" : "\nПровалено: \(failed) из \(total)")
exit(failed == 0 ? 0 : 1)
