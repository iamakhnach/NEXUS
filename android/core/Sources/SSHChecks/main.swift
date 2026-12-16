import Foundation
import NEXUSAndroid

// Проверки SSH-слоя Android на Mac против локального sshd:
//   scripts/test-sshd.sh start <каталог>
//   NEXUS_TEST_SSH_DIR=<каталог> swift run SSHChecks            (из android/core)
//   scripts/test-sshd.sh stop <каталог>
setvbuf(stdout, nil, _IOLBF, 0)

guard let fixture = ProcessInfo.processInfo.environment["NEXUS_TEST_SSH_DIR"] else {
    print("Пропущено: задайте NEXUS_TEST_SSH_DIR (scripts/test-sshd.sh start <каталог>)")
    exit(0)
}

nonisolated(unsafe) var failed = 0
nonisolated(unsafe) var total = 0
let resultLock = NSLock()
func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    resultLock.lock(); defer { resultLock.unlock() }
    total += 1
    if ok { print("  ok  \(name)") } else { failed += 1; print("  FAIL \(name) \(detail())") }
}

/// Тот же вызов, что делает Kotlin: метод и JSON, в ответ байты.
func raw(_ method: String, _ args: [String: Any] = [:]) -> Data {
    let payload = [UInt8]((try? JSONSerialization.data(withJSONObject: args)) ?? Data("{}".utf8))
    var n = 0
    let out = method.withCString { m in payload.withUnsafeBufferPointer { nexus_call(m, $0.baseAddress, $0.count, &n) } }
    guard let out else { return Data() }
    defer { free(out) }
    return Data(bytes: out, count: n)
}
func call(_ method: String, _ args: [String: Any] = [:]) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: raw(method, args))) as? [String: Any] ?? [:]
}

let user = NSUserName()
let port = 2222
let work = fixture + "/android-checks"
try? FileManager.default.removeItem(atPath: work)
try! FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
let knownHosts = work + "/known_hosts"
let privateKey = try! String(contentsOfFile: fixture + "/key_plain", encoding: .utf8)

func connect(_ extra: [String: Any] = [:]) -> [String: Any] {
    var a: [String: Any] = ["host": "127.0.0.1", "port": port, "user": user, "knownHosts": knownHosts, "privateKey": privateKey, "timeout": 10]
    for (k, v) in extra { a[k] = v }
    return call("ssh.connect", a)
}

/// Подключение с уже подтверждённым ключом хоста.
func session() -> Int {
    let r = connect()
    guard let id = r["id"] as? Int else { print("нет соединения: \(r)"); exit(1) }
    return id
}
func exec(_ id: Int, _ command: String, timeout: Double = 15) -> [String: Any] {
    call("ssh.exec", ["id": id, "command": command, "timeout": timeout])
}

print("Подключение")
let first = connect()
check("неизвестный ключ хоста не принимается", first["code"] as? String == "hostkey.unknown", "\(first)")
_ = call("knownhosts.add", ["file": knownHosts, "host": "127.0.0.1", "port": port,
                            "keyType": first["keyType"] as? String ?? "", "key": first["key"] as? String ?? ""])
let id = session()
check("вход по ключу Ed25519 из памяти", true)
check("exec", exec(id, "echo привет")["stdout"] as? String == "привет\n")
let phrased = try! String(contentsOfFile: fixture + "/key_pass", encoding: .utf8)
check("неверная фраза-пароль", connect(["privateKey": phrased, "passphrase": "нет"])["code"] as? String == "auth.passphrase")
let withPhrase = connect(["privateKey": phrased, "passphrase": "test-passphrase-123"])
check("ключ с фразой-паролем", withPhrase["id"] is Int, "\(withPhrase)")
if let other = withPhrase["id"] as? Int { _ = call("ssh.close", ["id": other]) }

await runChannelChecks()
runSFTPChecks()

_ = call("ssh.close", ["id": id])
print(failed == 0 ? "\nВсе проверки пройдены (\(total))" : "\nОшибок: \(failed) из \(total)")
exit(failed == 0 ? 0 : 1)
