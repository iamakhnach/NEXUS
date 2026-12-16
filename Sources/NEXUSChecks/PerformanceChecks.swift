import Foundation
import NEXUSKit

/// Нагрузочные проверки на больших данных. Пороги заданы для debug-сборки (в release быстрее в разы).
@MainActor
func runPerformanceChecks() async {
    print("\n— Производительность на больших данных —")

    func measure(_ body: () throws -> Void) rethrows -> Double {
        let t = Date()
        try body()
        return Date().timeIntervalSince(t)
    }

    await test("Процессы: разбор 8000 процессов") {
        func stat(_ pid: Int, _ ticks: Int) -> String { "\(pid) (proc \(pid)) S 1 1 1 0 -1 0 0 0 0 0 \(ticks) 5 0 0 20 0 2 0 \(pid) 10000000 \(pid % 5000) 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0" }
        let a = (1...8000).map { stat($0, 100) }.joined(separator: "\n"), b = (1...8000).map { stat($0, 140) }.joined(separator: "\n")
        let uids = (1...8000).map { "/proc/\($0)/status:Uid:\t\($0 % 3 == 0 ? 0 : 1000)\t0\t0\t0" }.joined(separator: "\n")
        let out = "@@begin\n@@ncpu\n8\n@@hz\n100\n@@pagesize\n4096\n@@memtotal\nMemTotal: 16000000 kB\n@@uptime\n90000.0 1\n@@cpu1\ncpu 100 0 100 100 0 0 0\n@@stat1\n\(a)\n@@cpu2\ncpu 200 0 200 200 0 0 0\n@@stat2\n\(b)\n@@uids\n\(uids)\n@@passwd\nroot:0\nivan:1000\n@@end"
        var rows = 0
        let t = measure { rows = ProcessParser.parse(out)?.rows.count ?? 0 }
        check(rows == 8000 && t < 3.0, "\(rows) строк за \(t) с")
        print("    8000 процессов: \(String(format: "%.2f", t)) с")
    }

    await test("Сеть: разбор 30000 соединений и 5000 сокетов процессов") {
        let tcpLines: [String] = (1...30000).map { (i: Int) -> String in
            let localPort: Int = 1024 + i % 60000
            let remotePort: Int = 80 + i % 1000
            let inode: Int = 1000 + i
            return String(format: "%4d: 0100007F:%04X 0A00A8C0:%04X 01 00000000:00000000 00:00000000 00000000  1000 0 %d 1 0",
                          i, localPort, remotePort, inode)
        }
        let tcp: String = "  sl  local_address rem_address   st\n" + tcpLines.joined(separator: "\n")
        // Выражение разбито на части: одним куском компилятор на GitHub не успевает вывести типы.
        func socketList(_ p: Int) -> String {
            let lines: [String] = (1...10).map { (fd: Int) -> String in
                let inode: Int = 1000 + p * 10 + fd
                return "lrwx------ 1 u g 64 Nov 13 10:00 \(fd) -> socket:[\(inode)]"
            }
            return "/proc/\(p)/fd:\n" + lines.joined(separator: "\n")
        }
        let sockets = (1...500).map(socketList).joined(separator: "\n")
        let out = "@@begin\n@@tcp\n\(tcp)\n@@sockets\n\(sockets)\n@@end"
        var n = 0
        let t = measure { n = NetworkParser.parse(out)?.connections.count ?? 0 }
        check(n == 30000 && t < 5.0, "\(n) за \(t) с")
        print("    30000 соединений: \(String(format: "%.2f", t)) с")
    }

    await test("Редактор: подсветка 550 КБ (JSON, YAML, shell) укладывается в бюджет, больше предела — пропускается") {
        let json = "{\n" + (0..<9000).map { "  \"ключ\($0)\": [\($0), true, \"значение \($0)\"]," }.joined(separator: "\n") + "\n  \"end\": null\n}"
        check(json.utf16.count <= SyntaxHighlighter.maxLength, "размер \(json.utf16.count)")
        var count = 0
        let t = measure { count = SyntaxHighlighter.tokens(in: json, format: .json).count }
        check(count > 20000 && t < 6.0, "\(count) токенов за \(t) с")
        let yaml = (0..<12000).map { "key\($0): value # комментарий \($0)" }.joined(separator: "\n")
        let ty = measure { _ = SyntaxHighlighter.tokens(in: yaml, format: .yaml) }
        check(ty < 6.0, "yaml за \(ty) с")
        print("    JSON \(json.utf16.count / 1024) КБ: \(String(format: "%.2f", t)) с; YAML: \(String(format: "%.2f", ty)) с")
        check(SyntaxHighlighter.tokens(in: String(repeating: "a: 1\n", count: 200_000), format: .yaml).isEmpty, "огромный файл не подсвечивается")
    }

    await test("Файлы: сортировка и фильтр 60000 записей каталога") {
        var list: [SFTPEntry] = []
        list.reserveCapacity(60000)
        for i in 0..<60000 {
            let k: UInt32 = i % 7 == 0 ? 0o040755 : 0o100644
            list.append(SFTPEntry(name: "файл \(60000 - i).txt", path: "/d/файл \(60000 - i).txt", attributes: SFTPAttributes(size: UInt64(i * 13), permissions: k, modifyTime: Date(timeIntervalSince1970: Double(i * 10)))))
        }
        var first = ""
        let t = measure { first = FilesStore.sorted(list, key: .name, ascending: true).first?.name ?? "" }
        check(!first.isEmpty && t < 8.0, "сортировка за \(t) с")
        let t2 = measure { _ = FilesStore.sorted(list, key: .size, ascending: false) }
        print("    60000 записей: по имени \(String(format: "%.2f", t)) с, по размеру \(String(format: "%.2f", t2)) с")
    }

    await test("Сценарий: 400 шагов выполняются без накладных расходов, журнал ограничен") {
        let steps = (0..<400).map { ScenarioStep(title: "шаг \($0)", text: "echo \($0)") }
        let s = Scenario(name: "Большой", steps: steps)
        let ex = ScriptedExecutor([:])
        let t = Date()
        let r = await ScenarioEngine.run(s, serverID: UUID(), serverName: "т", executor: ex, sleep: { _ in })
        let dt = Date().timeIntervalSince(t)
        check(r.status == .ok && r.logs.count == 400 && dt < 5.0, "\(r.status) \(r.logs.count) за \(dt) с")
        let loud = ScriptedExecutor(["echo 0": [StepOutput(exitCode: 0, output: String(repeating: "x", count: 500_000))]])
        let r2 = await ScenarioEngine.run(Scenario(name: "Громкий", steps: [steps[0]]), serverID: UUID(), serverName: "т", executor: loud, sleep: { _ in })
        check(r2.logs[0].output.count <= 60_000, "вывод шага ограничен: \(r2.logs[0].output.count)")
    }

    await test("Метрики: статистика и сегменты по 200 000 точек") {
        let pts = (0..<200_000).map { i in AgentHistoryPoint(t: Int64(i) * 1000, v: Double(i % 100), min: 0, max: 100, n: 1) }
        var st: Any?
        let t = measure { st = MetricsAnalysis.stats(pts) }
        let t2 = measure { _ = MetricsAnalysis.segments(pts, bucketMs: 1000) }
        let t3 = measure { _ = MetricsAnalysis.highLoad(pts, threshold: 90, bucketMs: 1000) }
        check(st != nil && t < 2.0 && t2 < 3.0 && t3 < 3.0, "\(t) \(t2) \(t3)")
        print("    200000 точек: stats \(String(format: "%.2f", t)), segments \(String(format: "%.2f", t2)), highLoad \(String(format: "%.2f", t3)) с")
    }
}
