import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Процессорное время процесса в секундах.
private func cpuSeconds() -> Double {
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1_000_000
}

@MainActor
func runChannelChecks() async {
    print("Каналы")
    // Короткие команды в несколько потоков поверх одной сессии, пока открыта оболочка с большим выводом:
    // каналы постоянно открываются и освобождаются, а поток чтения их обходит.
    let id = session()
    let shell = call("shell.open", ["id": id, "cols": 80, "rows": 24, "cellW": 8, "cellH": 16, "command": "yes | head -c 3000000; sleep 1"])
    check("оболочка открыта", shell["shell"] is Int, "\(shell)")
    let good = await withTaskGroup(of: Int.self) { group in
        for worker in 0..<4 {
            group.addTask {
                await withCheckedContinuation { done in
                    Thread.detachNewThread {
                        var ok = 0
                        for i in 0..<60 where exec(id, "printf '%s' \(worker)-\(i)")["stdout"] as? String == "\(worker)-\(i)" { ok += 1 }
                        done.resume(returning: ok)
                    }
                }
            }
        }
        return await group.reduce(0, +)
    }
    check("240 команд параллельно с выводом в оболочку", good == 240, "успешно \(good)")

    // Закрытие соединения, пока команды ещё выполняются, не должно обращаться к освобождённой памяти.
    for _ in 0..<10 {
        let victim = session()
        let group = DispatchGroup()
        for _ in 0..<3 {
            group.enter()
            Thread.detachNewThread { _ = exec(victim, "sleep 0.2; echo x", timeout: 5); group.leave() }
        }
        Thread.sleep(forTimeInterval: 0.05)
        _ = call("ssh.close", ["id": victim])
        group.wait()
    }
    check("закрытие во время выполнения команд", true)
    _ = call("ssh.close", ["id": id])

    // Сервер пропал: соединение должно быть признано потерянным без действий приложения.
    let dropped = session()
    _ = exec(dropped, "kill $PPID", timeout: 5)
    var alive = true
    for _ in 0..<100 where alive {
        alive = call("ssh.state", ["id": dropped])["alive"] as? Bool ?? false
        Thread.sleep(forTimeInterval: 0.05)
    }
    check("обрыв со стороны сервера замечен", !alive)
    _ = call("ssh.close", ["id": dropped])

    // Соединение без открытых каналов не должно крутить процессор.
    let idle = session()
    _ = exec(idle, "true")
    Thread.sleep(forTimeInterval: 9)   // дождаться keepalive и ответа сервера на него
    let before = cpuSeconds()
    Thread.sleep(forTimeInterval: 3)
    let used = cpuSeconds() - before
    check("простой без каналов не занимает процессор", used < 0.3, String(format: "%.2f с процессора за 3 с", used))
    _ = call("ssh.close", ["id": idle])
}
