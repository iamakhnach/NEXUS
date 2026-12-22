import Foundation
import NEXUSKit

/// Выполняет команды локально через /bin/sh с подменой окружения: так проверяются настоящие скрипты,
/// которые на сервере запускаются через SSH (/proc, systemctl, crontab и sudo заменены фикстурами).
final class LocalShellExecutor: RemoteExecutor, @unchecked Sendable {
    var env: [String: String]
    var isReadyForCommands: Bool { true }
    private(set) var commands: [String] = []

    init(env: [String: String]) { self.env = env }

    func exec(_ command: String, timeout: TimeInterval) async throws -> ExecResult {
        try await exec(command, input: nil, timeout: timeout)
    }

    func exec(_ command: String, input: Data?, timeout: TimeInterval) async throws -> ExecResult {
        commands.append(command)
        let r = try await ProcessRunner.run(executable: "/bin/sh", arguments: ["-c", command], environment: env, input: input,
                                            timeout: timeout, maxOutput: 8 << 20)
        return ExecResult(stdout: r.stdout, stderr: r.stderr, exitCode: r.exitCode)
    }

    func openStream(_ command: String) async throws -> AgentTransport { throw SSHError.failed("нет") }
}

struct AdminFixture {
    let root: URL
    var proc: String { root.appendingPathComponent("proc").path }
    var etc: String { root.appendingPathComponent("etc").path }
    var bin: String { root.appendingPathComponent("bin").path }
    var home: String { root.appendingPathComponent("home").path }
    var unitDir: String { root.appendingPathComponent("units").path }
    var runSystemd: String { root.appendingPathComponent("run-systemd").path }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-adm-\(UUID().uuidString)")
        for d in ["proc", "etc/cron.d", "bin", "home", "units", "state"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true)
        }
    }

    func write(_ rel: String, _ text: String, executable: Bool = false) throws {
        let url = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
    }

    func read(_ rel: String) -> String { (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? "" }

    var env: [String: String] {
        [
            "PATH": "\(bin):/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home,
            "NEXUS_PROC": proc, "NEXUS_ETC": etc, "NEXUS_HOME": home,
            "NEXUS_SYSTEMCTL": "\(bin)/systemctl", "NEXUS_JOURNALCTL": "\(bin)/journalctl", "NEXUS_CRONTAB": "\(bin)/crontab",
            "NEXUS_UNIT_DIR": unitDir, "NEXUS_RUN_SYSTEMD": runSystemd, "NEXUS_PASSWD": "\(bin)/passwd",
            "FAKE_STATE": root.appendingPathComponent("state").path, "FAKE_CRON_FILE": root.appendingPathComponent("state/cron").path,
        ]
    }

    func installTools() throws {
        try write("bin/sudo", """
        #!/bin/sh
        pw=0
        while [ $# -gt 0 ]; do
          case "$1" in -n) shift;; -S) pw=1; shift;; -p) shift 2;; *) break;; esac
        done
        if [ $pw = 1 ]; then
          read -r p
          [ "$p" = "secret" ] || { echo "sudo: 1 incorrect password attempt" >&2; exit 1; }
        elif [ "${FAKE_SUDO_NEEDPW:-0}" = 1 ]; then
          echo "sudo: a password is required" >&2; exit 1
        fi
        echo "$@" >> "$FAKE_STATE/sudo.log"
        exec "$@"

        """, executable: true)
        try write("bin/crontab", """
        #!/bin/sh
        F="$FAKE_CRON_FILE"
        case "$1" in
          -l) if [ -f "$F" ]; then cat "$F"; else echo "no crontab for test" >&2; exit 1; fi;;
          -) cat > "$F";;
        esac

        """, executable: true)
        try write("bin/systemctl", """
        #!/bin/sh
        S="$FAKE_STATE"
        echo "$@" >> "$S/systemctl.log"
        case "$1" in
          list-units)
            case "$2" in
              *service*) cat <<'EOF'
        ssh.service loaded active running OpenBSD Secure Shell server
        nginx.service loaded failed failed A high performance web server
        cron.service loaded inactive dead Regular background program processing daemon
        EOF
              ;;
              *) cat <<'EOF'
        apt-daily.timer loaded active waiting Daily apt download activities
        EOF
              ;;
            esac;;
          list-unit-files) cat <<'EOF'
        ssh.service enabled enabled
        nginx.service enabled enabled
        cron.service disabled enabled
        rarely.service static -
        getty@.service enabled enabled
        EOF
          ;;
          show) case "$2" in
            nexus-*.timer) if [ -f "$S/timer-on" ]; then echo ActiveState=active; echo UnitFileState=enabled; echo "NextElapseUSecRealtime=Sat 2026-11-14 03:00:00 UTC"; else echo ActiveState=inactive; echo UnitFileState=disabled; fi;;
            *) echo "Id=$2"; echo "Description=Test unit"; echo "ActiveState=active"; echo "SubState=running"; echo "UnitFileState=enabled"; echo "MainPID=123"; echo "StateChangeTimestamp=Fri 2026-11-13 08:00:00 UTC";;
          esac;;
          cat) echo "# /lib/systemd/system/$2"; echo "[Service]"; echo "ExecStart=/usr/bin/true";;
          enable) case "$3" in nexus-*) touch "$S/timer-on";; esac;;
          disable) case "$3" in nexus-*) rm -f "$S/timer-on";; esac;;
          start|stop|restart|daemon-reload) ;;
        esac

        """, executable: true)
        try write("bin/journalctl", "#!/bin/sh\necho '2026-11-13T08:00:00+0000 host test[1]: started'\n", executable: true)
        try write("bin/passwd", "#!/bin/sh\necho 'root P 2024-01-01 0 99999 7 -1'\necho 'ivan L 2024-01-01 0 99999 7 -1'\necho 'guest NP 2024-01-01 0 99999 7 -1'\n", executable: true)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

private func hasPrefix(_ s: String, _ p: String) -> Bool { s.hasPrefix(p) }

@MainActor
func runAdminChecks() async {
    print("\n— Администрирование: процессы, сеть, службы, пользователи, планировщик —")

    await test("Локализация: динамически собираемые ключи администрирования существуют") {
        var keys: [String] = []
        keys += ConnectionStateFilter.allCases.map { "net.state.\($0.rawValue)" }
        keys += UsersStore.Tab.allCases.map { "users.tab.\($0.rawValue)" }
        keys += ["active", "locked", "noPassword", "unknown"].map { "users.status.\($0)" }
        keys += ScheduleSpec.Kind.allCases.map { "sched.kind.\($0.rawValue)" }
        keys += (1...7).flatMap { ["sched.day.short.\($0)", "sched.day.dat.\($0)"] }
        keys += ServiceAction.allCases.flatMap { ["services.action.\($0.rawValue)", "services.confirm.\($0.rawValue)"] }
        keys += ServiceFilter.allCases.map { "services.filter.\($0.rawValue)" }
        keys += ["on", "off", "none"].map { "services.autostart.\($0)" }
        keys += ["R", "S", "D", "Z", "T", "I", "X"].map { "proc.state.\($0)" }
        keys += TaskMechanism.allCases.map { "sched.mech.\($0.rawValue)" }
        let missing = keys.filter { L10n.t($0) == $0 }
        check(missing.isEmpty, "нет перевода: \(missing)")
    }

    await test("Безопасная подстановка: кавычки, имена служб и пользователей, пути") {
        check(ShellQuote.quote("a b") == "'a b'")
        check(ShellQuote.quote("it's") == "'it'\\''s'")
        check(ShellQuote.quote("$(rm -rf /); `x`") == "'$(rm -rf /); `x`'")
        check(ShellQuote.isUnitName("nginx.service") && ShellQuote.isUnitName("getty@tty1.service") && ShellQuote.isUnitName("systemd-resolved.service"))
        check(!ShellQuote.isUnitName("") && !ShellQuote.isUnitName("a b") && !ShellQuote.isUnitName("a;b") && !ShellQuote.isUnitName("-rf") && !ShellQuote.isUnitName("a$(x)"))
        check(ShellQuote.isAccountName("ivan") && ShellQuote.isAccountName("_apt") && ShellQuote.isAccountName("web-user1"))
        check(!ShellQuote.isAccountName("Ivan") && !ShellQuote.isAccountName("-x") && !ShellQuote.isAccountName("a b") && !ShellQuote.isAccountName("a:b")
              && !ShellQuote.isAccountName("") && !ShellQuote.isAccountName(String(repeating: "a", count: 33)) && !ShellQuote.isAccountName("иван"))
        check(ShellQuote.isSafePath("/bin/zsh") && !ShellQuote.isSafePath("bin/zsh") && !ShellQuote.isSafePath("/bin/a:b") && !ShellQuote.isSafePath("/bin/a\nb"))
        let s = Sections.parse("@@a\n1\n2\n@@b\n3\n")
        check(s["a"] == "1\n2" && s["b"] == "3\n")
    }

    await test("sudo: классификация отказов") {
        check(AdminRunner.classifySudo(stderr: "sudo: a password is required", exitCode: 1) == .needsPassword)
        check(AdminRunner.classifySudo(stderr: "sudo: no tty present and no askpass program specified", exitCode: 1) == .needsPassword)
        check(AdminRunner.classifySudo(stderr: "sudo: 1 incorrect password attempt", exitCode: 1) == .wrongPassword)
        check(AdminRunner.classifySudo(stderr: "ivan is not in the sudoers file.  This incident will be reported.", exitCode: 1) == .notAllowed)
        check(AdminRunner.classifySudo(stderr: "sh: 1: sudo: not found", exitCode: 127) == .noSudo)
        check(AdminRunner.classifySudo(stderr: "useradd: user 'x' already exists", exitCode: 9) == nil)
        let c = AdminRunner.sudoCommand("echo привет", usePassword: true)
        check(!c.contains("привет") && !c.contains("echo "), "скрипт не виден в команде открытым текстом (base64)")
        check(c.hasPrefix("sh -c '") && c.hasSuffix("'"))
    }

    await test("sudo на практике: без пароля, с паролем, неверный пароль, отказ; пароль не попадает в команду") {
        let fx = try AdminFixture()
        defer { fx.cleanup() }
        try fx.installTools()
        let ex = LocalShellExecutor(env: fx.env)
        let admin = AdminRunner(executor: ex)
        let marker = fx.root.appendingPathComponent("state/ran").path
        let script = "echo привет > \(ShellQuote.quote(marker)); echo done"

        let r = try await admin.runPrivileged(script)
        check(r.ok && r.stdout.contains("done") && fx.read("state/ran").contains("привет"), "sudo -n работает")

        ex.env["FAKE_SUDO_NEEDPW"] = "1"
        do { _ = try await admin.runPrivileged(script); check(false, "ожидался запрос пароля") } catch { check((error as? AdminError) == .needsPassword, "\(error)") }
        do { _ = try await admin.runPrivileged(script, password: "wrong"); check(false) } catch { check((error as? AdminError) == .wrongPassword, "\(error)") }
        try? FileManager.default.removeItem(atPath: marker)
        let ok = try await admin.runPrivileged(script, password: "secret")
        check(ok.ok && fx.read("state/ran").contains("привет"), "с паролем: \(ok)")
        check(!ex.commands.contains { $0.contains("secret") || $0.contains("wrong") }, "пароль нигде не попал в командную строку")
        check(!fx.read("state/sudo.log").contains("secret"), "пароль не передан целевой команде")

        let root = AdminRunner(executor: ex, assumeRoot: true)
        let direct = try await root.runPrivileged("echo прямо")
        check(direct.stdout.contains("прямо"))
    }

    await test("sudo: запомненный пароль подставляется сам, отвергнутый забывается") {
        let fx = try AdminFixture()
        defer { fx.cleanup() }
        try fx.installTools()
        let ex = LocalShellExecutor(env: fx.env)
        ex.env["FAKE_SUDO_NEEDPW"] = "1"
        let store = InMemorySecretStore()
        let id = UUID()
        let admin = AdminRunner(executor: ex, secrets: store, serverID: id)

        try admin.rememberPassword("secret")
        let ok = try await admin.runPrivileged("echo done")
        check(ok.ok && ok.stdout.contains("done"), "без повторного вопроса: \(ok)")
        check(!ex.commands.contains { $0.contains("secret") }, "пароль не в командной строке")

        // Слова про отказ в выводе самой команды не стирают пароль и не запускают её повторно.
        let noisy = try await admin.runPrivileged("echo authentication failure >&2; exit 1")
        check(noisy.exitCode == 1 && (try? store.get(account: SecretAccount.sudo(id))) == "secret", "пароль на месте")

        try admin.rememberPassword("stale")
        do { _ = try await admin.runPrivileged("echo done"); check(false, "ожидался запрос пароля") }
        catch { check((error as? AdminError) == .needsPassword, "\(error)") }
        check(((try? store.get(account: SecretAccount.sudo(id))) ?? nil) == nil, "отвергнутый пароль удалён")
    }

    // MARK: Процессы

    func statLine(_ pid: Int, _ comm: String, _ state: String, _ ppid: Int, utime: Int, stime: Int, threads: Int, start: Int, rss: Int) -> String {
        "\(pid) (\(comm)) \(state) \(ppid) \(pid) \(pid) 0 -1 4194560 100 0 0 0 \(utime) \(stime) 0 0 20 0 \(threads) 0 \(start) 10000000 \(rss) 18446744073709551615 1 1 0 0 0 0 0 0 0 0 0 0 17 0 0 0 0 0 0"
    }

    await test("Процессы: разбор, загрузка CPU по двум замерам, память, пользователи, цепочка сеанса") {
        // Заголовки stat могут содержать пробелы и скобки в имени.
        let a = [statLine(1, "systemd", "S", 0, utime: 100, stime: 50, threads: 1, start: 100, rss: 2000),
                 statLine(200, "my (weird) proc", "R", 1, utime: 1000, stime: 0, threads: 4, start: 40000, rss: 25000),
                 statLine(300, "sshd", "S", 1, utime: 10, stime: 5, threads: 1, start: 4000, rss: 1500)].joined(separator: "\n")
        let b = [statLine(1, "systemd", "S", 0, utime: 100, stime: 50, threads: 1, start: 100, rss: 2000),
                 statLine(200, "my (weird) proc", "R", 1, utime: 1100, stime: 0, threads: 4, start: 40000, rss: 25000),
                 statLine(300, "sshd", "S", 1, utime: 10, stime: 5, threads: 1, start: 4000, rss: 1500),
                 statLine(400, "new", "D", 1, utime: 0, stime: 0, threads: 1, start: 49999, rss: 100)].joined(separator: "\n")
        let out = """
        @@begin
        @@self
        300
        1
        @@ncpu
        2
        @@hz
        100
        @@pagesize
        4096
        @@memtotal
        MemTotal:        8000000 kB
        @@uptime
        500.00 900.00
        @@cpu1
        cpu  1000 0 400 8000 100 0 20 0 0 0
        @@stat1
        \(a)
        @@cpu2
        cpu  1100 0 450 8250 100 0 20 0 0 0
        @@stat2
        \(b)
        @@uids
        /proc/1/status:Uid:\t0\t0\t0\t0
        /proc/200/status:Uid:\t1000\t1000\t1000\t1000
        /proc/300/status:Uid:\t0\t0\t0\t0
        /proc/400/status:Uid:\t4242\t4242\t4242\t4242
        @@passwd
        root:0
        ivan:1000
        @@end
        """
        guard let snap = ProcessParser.parse(out) else { check(false, "не разобрано"); return }
        check(snap.rows.count == 4 && snap.cpuCount == 2 && snap.memTotalBytes == 8_000_000 * 1024)
        let w = snap.rows.first { $0.pid == 200 }!
        check(w.name == "my (weird) proc" && w.user == "ivan" && w.state == "R" && w.threads == 4, "\(w)")
        // Процесс прибавил 100 тиков; всего по системе 400 тиков, 2 ядра → 100/400*2*100 = 50 %.
        check(abs(w.cpu - 50) < 0.01, "cpu \(w.cpu)")
        check(snap.rows.first { $0.pid == 1 }?.cpu == 0)
        check(w.rssBytes == 25000 * 4096)
        check(abs(snap.memoryPercent(w) - Double(25000 * 4096) / Double(8_000_000 * 1024) * 100) < 0.001)
        check(snap.rows.first { $0.pid == 400 }?.user == "4242", "неизвестный uid остаётся числом")
        check(abs((w.elapsed ?? 0) - (500 - 400)) < 0.01, "время работы \(String(describing: w.elapsed))")
        check(snap.sessionPIDs == [300, 1])
        check(ProcessParser.parse("мусор") == nil)
    }

    await test("Процессы: настоящий скрипт на фикстуре /proc") {
        let fx = try AdminFixture()
        defer { fx.cleanup() }
        try fx.write("proc/stat", "cpu  1000 0 400 8000 100 0 20 0 0 0\ncpu0 500 0 200 4000 50 0 10 0 0 0\n")
        try fx.write("proc/cpuinfo", "processor\t: 0\nprocessor\t: 1\n")
        try fx.write("proc/meminfo", "MemTotal:        4000000 kB\nMemFree: 1 kB\n")
        try fx.write("proc/uptime", "5000.00 9000.00\n")
        try fx.write("proc/1/stat", statLine(1, "init", "S", 0, utime: 1, stime: 1, threads: 1, start: 10, rss: 100) + "\n")
        try fx.write("proc/1/status", "Name:\tinit\nUid:\t0\t0\t0\t0\n")
        try fx.write("proc/77/stat", statLine(77, "worker one", "S", 1, utime: 5, stime: 5, threads: 2, start: 20, rss: 300) + "\n")
        try fx.write("proc/77/status", "Name:\tworker one\nUid:\t1000\t1000\t1000\t1000\n")
        try fx.write("etc/passwd", "root:x:0:0:root:/root:/bin/bash\nivan:x:1000:1000::/home/ivan:/bin/zsh\n")
        let admin = AdminRunner(executor: LocalShellExecutor(env: fx.env))
        let r = try await admin.run(ProcessScript.snapshot(gapSeconds: 0.2), timeout: 20)
        guard let snap = ProcessParser.parse(r.stdout) else { check(false, "скрипт не дал разбираемого вывода: \(r.stdout) \(r.stderr)"); return }
        check(snap.rows.count == 2 && snap.cpuCount == 2, "\(snap.rows.count)")
        check(snap.rows.first { $0.pid == 77 }?.user == "ivan" && snap.rows.first { $0.pid == 77 }?.name == "worker one")
        check(ProcessScript.kill(pid: 42, force: false) == "kill -s TERM -- 42" && ProcessScript.kill(pid: 42, force: true) == "kill -s KILL -- 42")
    }

    await test("Процессы: подробности, служба из cgroup") {
        let out = """
        @@begin
        @@cmdline
        /usr/sbin/nginx -g daemon off;\u{20}
        @@exe
        /usr/sbin/nginx
        @@cwd
        /
        @@status
        Name:\tnginx
        State:\tS (sleeping)
        Uid:\t0\t0\t0\t0
        VmRSS:\t   5000 kB
        @@cgroup
        0::/system.slice/nginx.service
        @@fds
        7
        @@end
        """
        let d = ProcessParser.parseDetails(out, pid: 99)
        check(d?.service == "nginx.service" && d?.userService == nil && d?.executable == "/usr/sbin/nginx" && d?.openFiles == 7, "\(String(describing: d))")
        check(d?.status["State"] == "S (sleeping)" && d?.commandLine.hasPrefix("/usr/sbin/nginx") == true)
        let u = ProcessParser.serviceFromCgroup("0::/user.slice/user-1000.slice/user@1000.service/app.slice/foo.service\n")
        check(u.system == nil && u.user == "foo.service")
        let v1 = ProcessParser.serviceFromCgroup("12:memory:/system.slice/ssh.service\n1:name=systemd:/system.slice/ssh.service\n")
        check(v1.system == "ssh.service")
        let session = ProcessParser.serviceFromCgroup("0::/user.slice/user-1000.slice/session-5.scope\n")
        check(session.system == nil && session.user == nil)
        check(ProcessParser.parseDetails("@@begin\n@@status\n@@end", pid: 1) == nil, "процесс уже завершился")
    }

    // MARK: Сеть

    await test("Сеть: адреса IPv4/IPv6 из /proc/net, состояния, владельцы сокетов") {
        check(NetworkParser.ipv4(hex: "0100007F") == "127.0.0.1" && NetworkParser.ipv4(hex: "0500A8C0") == "192.168.0.5")
        check(NetworkParser.ipv6(hex: "00000000000000000000000001000000") == "::1")
        check(NetworkParser.ipv6(hex: "00000000000000000000000000000000") == "::")
        check(NetworkParser.ipv6(hex: "0000000000000000FFFF00000100007F") == "::ffff:127.0.0.1")
        check(NetworkParser.ipv6(hex: "B80D0120000000000000000001000000") == "2001:db8::1")
        let tcp = """
          sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
           0: 00000000:0016 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 11111 1 0000000000000000 100 0 0 10 0
           1: 0500A8C0:0016 0A00A8C0:C350 01 00000000:00000000 02:000A7B08 00000000     0        0 22222 2 0000000000000000 20 4 30 10 -1
           2: 0500A8C0:C351 5DB8D822:01BB 06 00000000:00000000 03:00000A22 00000000     0        0 0 3 0000000000000000
        """
        let udp = """
          sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode ref pointer drops
          5: 0100007F:0035 00000000:0000 07 00000000:00000000 00:00000000 00000000   101        0 33333 2 0000000000000000 0
        """
        let tcp6 = """
          sl  local_address                         remote_address                        st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
           0: 00000000000000000000000000000000:0050 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000    33        0 44444 1 0000000000000000 100 0 0 10 0
        """
        let out = """
        @@begin
        @@dev1
        Inter-|   Receive                                                |  Transmit
         face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
            lo:    1000      10    0    0    0     0          0         0     1000      10    0    0    0     0       0          0
          eth0: 1000000    5000    2    0    0     0          0         0   500000    4000    1    0    0     0       0          0
        @@dev2
        Inter-|   Receive                                                |  Transmit
         face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
            lo:    1000      10    0    0    0     0          0         0     1000      10    0    0    0     0       0          0
          eth0: 1200000    5100    2    0    0     0          0         0   600000    4100    1    0    0     0       0          0
        @@ifaces
        lo|unknown|00:00:00:00:00:00||65536
        eth0|up|aa:bb:cc:dd:ee:ff|1000|1500
        wlan0|down|11:22:33:44:55:66|-1|1500
        @@addr
        1: lo    inet 127.0.0.1/8 scope host lo\\       valid_lft forever preferred_lft forever
        2: eth0    inet 192.168.0.5/24 brd 192.168.0.255 scope global eth0\\       valid_lft forever preferred_lft forever
        2: eth0    inet6 fe80::1/64 scope link \\       valid_lft forever preferred_lft forever
        @@tcp
        \(tcp)
        @@tcp6
        \(tcp6)
        @@udp
        \(udp)
        @@udp6
        @@sockets
        /proc/812/fd:
        lrwx------ 1 root root 64 Nov 13 10:00 3 -> socket:[11111]
        lrwx------ 1 root root 64 Nov 13 10:00 4 -> socket:[22222]
        lr-x------ 1 root root 64 Nov 13 10:00 0 -> /dev/null
        /proc/900/fd:
        lrwx------ 1 root root 64 Nov 13 10:00 3 -> socket:[33333]
        @@comm
        /proc/812/comm:sshd
        /proc/900/comm:dnsmasq
        @@end
        """
        guard let snap = NetworkParser.parse(out, gapSeconds: 2) else { check(false, "не разобрано"); return }
        let eth = snap.interfaces.first { $0.name == "eth0" }!
        check(eth.ipv4 == ["192.168.0.5/24"] && eth.ipv6 == ["fe80::1/64"] && eth.mac == "aa:bb:cc:dd:ee:ff" && eth.speedMbps == 1000 && eth.mtu == 1500)
        check(eth.rxRate == 100_000 && eth.txRate == 50_000, "скорости \(String(describing: eth.rxRate)) \(String(describing: eth.txRate))")
        check(eth.rxBytes == 1_200_000 && eth.txBytes == 600_000 && eth.rxErrors == 2)
        check(snap.interfaces.first { $0.name == "lo" }?.mac == nil && snap.interfaces.last?.name == "lo", "lo в конце, без MAC")
        check(snap.interfaces.first { $0.name == "wlan0" }?.speedMbps == nil, "скорость -1 → нет данных")
        check(snap.connections.count == 5, "соединений \(snap.connections.count)")
        let listen = snap.connections.first { $0.localPort == 22 && $0.proto == .tcp && !$0.ipv6 }!
        check(listen.state == "LISTEN" && listen.process == "sshd" && listen.pid == 812 && listen.isListening && listen.localAddress == "0.0.0.0")
        let est = snap.connections.first { $0.state == "ESTABLISHED" }!
        check(est.remoteAddress == "192.168.0.10" && est.remotePort == 50000 && est.localAddress == "192.168.0.5", "\(est)")
        check(snap.connections.first { $0.state == "TIME_WAIT" }?.remoteAddress == "34.216.184.93" && snap.connections.first { $0.state == "TIME_WAIT" }?.pid == nil)
        let dns = snap.connections.first { $0.proto == .udp }!
        check(dns.state == "UNCONN" && dns.process == "dnsmasq" && dns.uid == 101 && dns.isListening)
        check(snap.connections.first { $0.ipv6 }?.localPort == 80 && snap.ownersAvailable)
    }

    // MARK: Службы

    await test("Службы: список (с учётом неактивных и шаблонов), фильтры, подробности") {
        let out = """
        @@begin
        @@systemd
        yes
        @@units
        ssh.service loaded active running OpenBSD Secure Shell server
        ● nginx.service loaded failed failed A high performance web server
        cron.service loaded inactive dead Regular background program processing daemon
        @@files
        ssh.service enabled enabled
        nginx.service enabled enabled
        cron.service disabled enabled
        rarely.service static -
        getty@.service enabled enabled
        masked.service masked -
        @@end
        """
        guard let l = ServicesParser.parseList(out) else { check(false); return }
        check(l.systemd && l.units.map(\.name) == ["cron.service", "masked.service", "nginx.service", "rarely.service", "ssh.service"], "\(l.units.map(\.name))")
        let ssh = l.units.first { $0.name == "ssh.service" }!
        check(ssh.isActive && ssh.autostart == true && ssh.description == "OpenBSD Secure Shell server" && ssh.shortName == "ssh")
        check(l.units.first { $0.name == "nginx.service" }!.isFailed)
        check(l.units.first { $0.name == "rarely.service" }!.autostart == nil, "static: автозапуск не настраивается")
        check(l.units.first { $0.name == "masked.service" }!.isMasked)
        check(ServiceFilter.active.matches(ssh) && !ServiceFilter.inactive.matches(ssh) && ServiceFilter.failed.matches(l.units[2]) && ServiceFilter.inactive.matches(l.units[0]))
        check(ServicesParser.parseList("@@begin\n@@systemd\nno\n@@end")?.systemd == false)
        check(ServiceAction.stop.needsConfirmation && !ServiceAction.start.needsConfirmation)
        check(ServicesScript.action(.restart, unit: "a b.service").hasSuffix("restart 'a b.service'"), "имя в кавычках")
        let det = ServicesParser.parseDetails("@@begin\n@@show\nId=ssh.service\nMainPID=0\nDescription=x\nFragmentPath=\n@@cat\n# /lib/x\n[Service]\n@@end")
        check(det?.value("Id") == "ssh.service" && det?.value("FragmentPath") == nil && det?.value("MainPID") == "0" && det?.config.contains("[Service]") == true)
    }

    await test("Службы: настоящий скрипт с поддельным systemctl, действия через sudo") {
        let fx = try AdminFixture()
        defer { fx.cleanup() }
        try fx.installTools()
        let ex = LocalShellExecutor(env: fx.env)
        let admin = AdminRunner(executor: ex)
        let none = try await admin.run(ServicesScript.list())
        check(ServicesParser.parseList(none.stdout)?.systemd == false, "без /run/systemd/system служба недоступна")
        try fx.write("run-systemd/.keep", "")
        let r = try await admin.run(ServicesScript.list())
        let l = ServicesParser.parseList(r.stdout)
        check(l?.systemd == true && l?.units.count == 4, "\(r.stdout) \(r.stderr)")
        let d = ServicesParser.parseDetails(try await admin.run(ServicesScript.details(unit: "ssh.service")).stdout)
        check(d?.value("ActiveState") == "active" && d?.config.contains("ExecStart") == true)
        let j = try await admin.run(ServicesScript.journal(unit: "ssh.service", lines: 50))
        check(j.stdout.contains("started"))
        _ = try await admin.runPrivileged(ServicesScript.action(.restart, unit: "ssh.service"))
        check(fx.read("state/systemctl.log").contains("restart ssh.service"), "перезапуск дошёл до systemctl")
        check(fx.read("state/sudo.log").contains("systemctl"), "действие выполнено через sudo")
    }

    // MARK: Пользователи

    await test("Пользователи: разбор passwd/group, группы, статус; опасные имена отвергаются") {
        let out = """
        @@begin
        @@passwd
        root:x:0:0:root:/root:/bin/bash
        daemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin
        ivan:x:1000:1000:Иван Петров,,,:/home/ivan:/bin/zsh
        nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin
        broken line
        @@group
        root:x:0:
        sudo:x:27:ivan
        docker:x:998:ivan,root
        ivan:x:1000:
        @@shells
        /bin/sh
        /bin/zsh
        @@end
        """
        guard let l = UsersParser.parse(out, statusOutput: "root P 2024-01-01 0 99999 7 -1\nivan L 2024-01-01 0 99999 7 -1\nnobody NP 2024-01-01\n") else { check(false); return }
        check(l.users.map(\.name) == ["root", "daemon", "ivan", "nobody"] && l.groups.count == 4)
        let ivan = l.users.first { $0.name == "ivan" }!
        check(ivan.primaryGroup == "ivan" && ivan.groups == ["docker", "sudo"] && ivan.comment == "Иван Петров" && ivan.shell == "/bin/zsh" && ivan.status == .locked)
        check(l.users[0].status == .active && l.users[3].status == .noPassword && l.users[1].status == .unknown && l.statusKnown)
        check(l.users[1].isSystem && !l.users[1].canLogin && ivan.canLogin && !ivan.isSystem && !l.users[0].isSystem && l.users[3].isSystem)
        check(l.shells == ["/bin/sh", "/bin/zsh"])
        check(UsersScript.create(name: "newuser", shell: "/bin/bash", groups: ["sudo", "docker"], home: true, comment: "Имя: тест")! ==
              "useradd -m -s '/bin/bash' -G 'sudo,docker' -c 'Имя тест' 'newuser'")
        check(UsersScript.create(name: "x; rm -rf /", shell: "/bin/sh", groups: [], home: true, comment: "") == nil)
        check(UsersScript.create(name: "ok", shell: "/bin/sh", groups: ["a b"], home: true, comment: "") == nil)
        check(UsersScript.create(name: "ok", shell: "sh", groups: [], home: true, comment: "") == nil, "оболочка — только абсолютный путь")
        check(UsersScript.delete(name: "root", removeHome: true) == nil, "root удалить нельзя")
        check(UsersScript.delete(name: "bob", removeHome: true) == "userdel -r 'bob'" && UsersScript.delete(name: "bob", removeHome: false) == "userdel 'bob'")
        check(UsersScript.lock(name: "bob") == "usermod -L -e 1 'bob'" && UsersScript.unlock(name: "bob") == "usermod -U -e '' 'bob'")
        check(UsersScript.setGroups(name: "bob", groups: ["a", "b"]) == "usermod -G 'a,b' 'bob'" && UsersScript.setGroups(name: "bob", groups: ["a$(x)"]) == nil)
        check(UsersScript.setShell(name: "bob", shell: "/bin/zsh") == "usermod -s '/bin/zsh' 'bob'" && UsersScript.setShell(name: "-x", shell: "/bin/zsh") == nil)
        check(!UsersScript.list().contains("shadow") && !UsersScript.status().contains("shadow"), "файлы с паролями не читаются")
    }

    await test("Пользователи: настоящий скрипт на фикстуре /etc") {
        let fx = try AdminFixture()
        defer { fx.cleanup() }
        try fx.installTools()
        try fx.write("etc/passwd", "root:x:0:0:root:/root:/bin/bash\nivan:x:1000:1000::/home/ivan:/bin/zsh\n")
        try fx.write("etc/group", "root:x:0:\nivan:x:1000:\nsudo:x:27:ivan\n")
        try fx.write("etc/shells", "# list\n/bin/sh\n/bin/zsh\n")
        let admin = AdminRunner(executor: LocalShellExecutor(env: fx.env), assumeRoot: true)
        let r = try await admin.run(UsersScript.list())
        let st = try await admin.runPrivileged(UsersScript.status())
        let l = UsersParser.parse(r.stdout, statusOutput: st.stdout)
        check(l?.users.count == 2 && l?.shells == ["/bin/sh", "/bin/zsh"] && l?.users.first { $0.name == "ivan" }?.status == .locked && l?.users.first { $0.name == "ivan" }?.groups == ["sudo"])
    }

    // MARK: Планировщик

    await test("Расписание: cron, OnCalendar, описание на русском, проверка выражений") {
        let daily = ScheduleSpec(kind: .daily, minute: 0, hour: 3)
        check(daily.cronExpression == "0 3 * * *" && daily.onCalendar == "*-*-* 03:00:00" && daily.humanDescription == "Каждый день в 03:00", daily.humanDescription)
        let every = ScheduleSpec(kind: .everyMinutes, interval: 5)
        check(every.cronExpression == "*/5 * * * *" && every.onCalendar == "*-*-* *:0/5:00" && every.humanDescription == "Каждые 5 минут")
        check(ScheduleSpec(kind: .everyMinutes, interval: 1).humanDescription == "Каждую минуту" && ScheduleSpec(kind: .everyMinutes, interval: 22).humanDescription == "Каждые 22 минуты"
              && ScheduleSpec(kind: .everyMinutes, interval: 11).humanDescription == "Каждые 11 минут")
        let hourly = ScheduleSpec(kind: .hourly, minute: 15)
        check(hourly.cronExpression == "15 * * * *" && hourly.onCalendar == "*-*-* *:15:00" && hourly.humanDescription == "Каждый час, на 15-й минуте")
        let weekly = ScheduleSpec(kind: .weekly, minute: 30, hour: 9, weekdays: [1, 3, 5])
        check(weekly.cronExpression == "30 9 * * 1,3,5" && weekly.onCalendar == "Mon,Wed,Fri *-*-* 09:30:00" && weekly.humanDescription == "По понедельникам, средам и пятницам в 09:30", weekly.humanDescription)
        check(ScheduleSpec(kind: .weekly, minute: 0, hour: 8, weekdays: [1, 2, 3, 4, 5]).humanDescription == "По будням в 08:00")
        check(ScheduleSpec(kind: .weekly, minute: 0, hour: 8, weekdays: [6, 7]).humanDescription == "По выходным в 08:00")
        check(ScheduleSpec(kind: .weekly, minute: 0, hour: 8, weekdays: [7]).cronExpression == "0 8 * * 0", "воскресенье → 0")
        let monthly = ScheduleSpec(kind: .monthly, minute: 0, hour: 4, dayOfMonth: 15)
        check(monthly.cronExpression == "0 4 15 * *" && monthly.onCalendar == "*-*-15 04:00:00" && monthly.humanDescription == "Каждый месяц, 15-го числа в 04:00", monthly.humanDescription)
        check(ScheduleSpec(kind: .daily, minute: 61, hour: 3).cronExpression == nil && ScheduleSpec(kind: .daily, minute: 0, hour: 24).validationError != nil)
        check(ScheduleSpec(kind: .weekly, weekdays: []).validationError != nil && ScheduleSpec(kind: .monthly, dayOfMonth: 32).validationError != nil && ScheduleSpec(kind: .everyMinutes, interval: 0).validationError != nil)

        check(CronExpression.validate("*/15 9-17 * * mon-fri") == nil && CronExpression.validate("0 0 1 jan *") == nil && CronExpression.validate("@daily") == nil)
        check(CronExpression.validate("* * * *") != nil && CronExpression.validate("60 * * * *") != nil && CronExpression.validate("* * 32 * *") != nil
              && CronExpression.validate("*/0 * * * *") != nil && CronExpression.validate("5-1 * * * *") != nil && CronExpression.validate("a b c d e") != nil && CronExpression.validate("* * * * * rm -rf /") != nil)
        check(ScheduleSpec(kind: .custom, custom: "@hourly").cronExpression == "0 * * * *")
        check(CronExpression.parse("*/10 * * * *")?.kind == .everyMinutes && CronExpression.parse("*/10 * * * *")?.interval == 10)
        check(CronExpression.parse("30 2 * * *") == ScheduleSpec(kind: .daily, minute: 30, hour: 2))
        check(CronExpression.parse("0 9 * * 1-5")?.weekdays == [1, 2, 3, 4, 5] && CronExpression.parse("0 9 * * 0")?.weekdays == [7])
        check(CronExpression.parse("0 4 15 * *")?.kind == .monthly && CronExpression.parse("5 4 * 6 *")?.kind == .custom)
        check(ScheduleSpec(kind: .custom, custom: "5 4 * 6 *").humanDescription.contains("5 4 * 6 *"))
        check(CronExpression.onCalendar("0 9 * * 1-5") == "Mon..Fri *-*-* 9:0:00" || CronExpression.onCalendar("0 9 * * 1-5") == "Mon..Fri *-*-* 09:00:00" || CronExpression.onCalendar("0 9 * * 1-5")!.hasPrefix("Mon..Fri"),
              "\(String(describing: CronExpression.onCalendar("0 9 * * 1-5")))")
        check(CronExpression.onCalendar("*/15 * * * *")!.hasSuffix("*:0/15:00") || CronExpression.onCalendar("*/15 * * * *")!.contains("0/15"), "\(String(describing: CronExpression.onCalendar("*/15 * * * *")))")
    }

    await test("Следующий запуск cron") {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let base = cal.date(from: DateComponents(year: 2026, month: 11, day: 13, hour: 10, minute: 20, second: 17))!
        func next(_ e: String) -> String {
            guard let d = CronNext.next(after: base, expression: e, calendar: cal) else { return "nil" }
            let c = cal.dateComponents([.year, .month, .day, .hour, .minute], from: d)
            return String(format: "%04d-%02d-%02d %02d:%02d", c.year!, c.month!, c.day!, c.hour!, c.minute!)
        }
        check(next("*/15 * * * *") == "2026-11-13 10:30")
        check(next("* * * * *") == "2026-11-13 10:21")
        check(next("0 3 * * *") == "2026-11-14 03:00")
        check(next("30 4 1 * *") == "2026-12-01 04:30")
        check(next("0 9 * * 1-5") == "2026-11-16 09:00", next("0 9 * * 1-5"))
        check(next("0 12 * * 0") == "2026-11-15 12:00", next("0 12 * * 0"))
        check(next("0 0 29 2 *") == "nil" || next("0 0 29 2 *") == "2028-02-29 00:00", "29 февраля")
        check(next("bad") == "nil")
        check(next("@hourly") == "2026-11-13 11:00")
    }

    await test("crontab: свои строки меняются, чужие сохраняются как есть") {
        let original = "# комментарий\nMAILTO=me@example.com\n*/5 * * * * /usr/bin/foo --bar   # мой кронjob\n@reboot /opt/start.sh\n"
        var t = CronTable(text: original)
        check(t.text == original, "круговой разбор без потерь")
        check(t.foreignEntries.map(\.command) == ["/usr/bin/foo --bar   # мой кронjob", "/opt/start.sh"] && t.foreignEntries.map(\.schedule) == ["*/5 * * * *", "@reboot"])
        t = t.upserting(id: "abc123def4", expression: "0 3 * * *", scriptPath: "/home/i van/.local/share/nexus-tasks/abc123def4.sh", enabled: true)
        check(t.contains(id: "abc123def4") && t.isEnabled(id: "abc123def4") == true && t.expression(id: "abc123def4") == "0 3 * * *")
        check(t.lines.last == "0 3 * * * /bin/sh '/home/i van/.local/share/nexus-tasks/abc123def4.sh' # nexus:abc123def4", t.lines.last ?? "")
        check(t.foreignEntries.count == 2, "наша строка не считается чужой")
        t = t.upserting(id: "abc123def4", expression: "5 4 * * *", scriptPath: "/x.sh", enabled: false)
        check(t.isEnabled(id: "abc123def4") == false && t.expression(id: "abc123def4") == "5 4 * * *" && t.lines.count == original.split(separator: "\n").count + 1)
        check(t.foreignEntries.count == 2, "приостановленная строка не показывается как чужая")
        let back = t.removing(id: "abc123def4")
        check(back.text == original, "после удаления файл идентичен исходному")
        check(CronTable(text: "").text == "" && CronTable(text: "").removing(id: "x").text == "")
    }

    await test("Задачи на практике: создание, запуск, история и результат, пауза, правка, удаление; чужое не меняется") {
        let fx = try AdminFixture()
        defer { fx.cleanup() }
        try fx.installTools()
        try fx.write("state/cron", "# чужая\n*/10 * * * * /usr/bin/foreign-job\n")
        try fx.write("etc/crontab", "# system\nSHELL=/bin/sh\n17 * * * * root cd / && run-parts /etc/cron.hourly\n@daily root /usr/local/bin/x\n")
        try fx.write("etc/cron.d/backup", "30 2 * * * backup /usr/bin/backup --all\n")
        let ex = LocalShellExecutor(env: fx.env)
        let admin = AdminRunner(executor: ex, assumeRoot: true)
        func list() async throws -> SchedulerListing {
            let r = try await admin.run(SchedulerScript.list())
            guard let l = SchedulerParser.parse(r.stdout) else { throw AdminError.failed("не разобрано: \(r.stdout) \(r.stderr)") }
            return l
        }
        var l = try await list()
        check(l.cronAvailable && !l.systemd && l.tasks.isEmpty && l.home == fx.home)
        check(l.foreign.contains { $0.command == "/usr/bin/foreign-job" && $0.source == .userCron }
              && l.foreign.contains { $0.source == .systemCron && $0.command.contains("run-parts") }
              && l.foreign.contains { $0.source == .systemCron && $0.schedule == "@daily" }
              && l.foreign.contains { $0.source == .systemCron && $0.command.contains("backup --all") }, "\(l.foreign.map(\.command))")

        // Создание: файлы + строка crontab.
        let id = "task000001"
        let cmd = "echo 'вывод задачи'; echo \"ошибка\" >&2; exit 3"
        let meta = ManagedTaskMeta(id: id, name: "Очистка временных файлов", mechanism: .cron, schedule: ScheduleSpec(kind: .daily, minute: 0, hour: 3), command: cmd, created: Date(timeIntervalSince1970: 1_700_000_000))
        let w = try await admin.run(try SchedulerScript.writeFiles(meta: meta, home: l.home))
        check(w.ok && w.stdout.contains("ok"), "\(w.stderr)")
        let table = CronTable(text: fx.read("state/cron")).upserting(id: id, expression: meta.schedule.cronExpression!, scriptPath: "\(l.home)/\(SchedulerScript.directory)/\(id).sh", enabled: true)
        let wc = try await admin.run(SchedulerScript.writeCrontab(table, expectChecksum: l.crontabChecksum))
        check(wc.ok, "запись crontab: \(wc.stderr)")
        check(fx.read("state/cron").contains("*/10 * * * * /usr/bin/foreign-job"), "чужая строка на месте")
        check(fx.read("home/.local/share/nexus-tasks/crontab.backup").contains("foreign-job"), "резервная копия crontab сделана")

        // Устаревшая контрольная сумма: запись отклоняется, ничего не меняется.
        let stale = try await admin.run(SchedulerScript.writeCrontab(CronTable(text: "ничего\n"), expectChecksum: "12345"))
        check(stale.exitCode == 3 && stale.stderr.contains("изменился"), "\(stale)")
        check(fx.read("state/cron").contains("nexus:\(id)"), "crontab не тронут при несовпадении суммы")

        l = try await list()
        let task = l.tasks.first
        check(l.tasks.count == 1 && task?.meta == meta && task?.enabled == true && task?.driftNote == nil && task?.nextRun != nil && task?.runs.isEmpty == true, "\(l.tasks)")
        check(!l.foreign.contains { $0.command.contains(id) }, "своя задача не показана как чужая")

        // Запуск и история.
        let run = try await admin.run(SchedulerScript.runNow(id: id, home: l.home)!)
        check(run.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "3", "код возврата задачи \(run.stdout)")
        _ = try await admin.run(SchedulerScript.runNow(id: id, home: l.home)!)
        l = try await list()
        check(l.tasks[0].runs.count == 2 && l.tasks[0].lastRun?.exitCode == 3 && l.tasks[0].lastRun?.ok == false)
        let out = try await admin.run(SchedulerScript.lastOutput(id: id, home: l.home)!)
        check(out.stdout.contains("вывод задачи") && out.stdout.contains("ошибка"), "результат: \(out.stdout)")

        // Пауза / возобновление.
        var t2 = CronTable(text: fx.read("state/cron")).upserting(id: id, expression: "0 3 * * *", scriptPath: "\(l.home)/\(SchedulerScript.directory)/\(id).sh", enabled: false)
        _ = try await admin.run(SchedulerScript.writeCrontab(t2, expectChecksum: l.crontabChecksum))
        l = try await list()
        check(l.tasks[0].enabled == false && l.tasks[0].nextRun == nil)
        check(!l.foreign.contains { $0.command.contains("nexus") })
        t2 = CronTable(text: fx.read("state/cron")).upserting(id: id, expression: "0 3 * * *", scriptPath: "\(l.home)/\(SchedulerScript.directory)/\(id).sh", enabled: true)
        _ = try await admin.run(SchedulerScript.writeCrontab(t2, expectChecksum: l.crontabChecksum))

        // Кто-то поменял расписание вручную: приложение замечает и сообщает.
        let hand = fx.read("state/cron").replacingOccurrences(of: "0 3 * * * /bin/sh", with: "9 9 * * * /bin/sh")
        try fx.write("state/cron", hand)
        l = try await list()
        check(l.tasks[0].driftNote != nil && l.tasks[0].driftNote!.contains("9 9 * * *"), "\(String(describing: l.tasks[0].driftNote))")

        // Удаление: строка и файлы; чужое остаётся.
        let rm = try await admin.run(SchedulerScript.removeFiles(id: id, home: l.home)!)
        check(rm.ok)
        let after = CronTable(text: fx.read("state/cron")).removing(id: id)
        _ = try await admin.run(SchedulerScript.writeCrontab(after, expectChecksum: l.crontabChecksum))
        l = try await list()
        check(l.tasks.isEmpty && l.foreign.contains { $0.command == "/usr/bin/foreign-job" } && !fx.read("state/cron").contains("nexus"))
        check(!FileManager.default.fileExists(atPath: "\(fx.home)/.local/share/nexus-tasks/\(id).sh"), "файлы задачи удалены")
        check(SchedulerScript.removeFiles(id: "../../etc", home: fx.home) == nil && SchedulerScript.runNow(id: "bad id", home: fx.home) == nil, "id проверяется")
    }

    await test("Задачи systemd-таймеры: unit-файлы, включение, пауза, удаление") {
        let fx = try AdminFixture()
        defer { fx.cleanup() }
        try fx.installTools()
        try fx.write("run-systemd/.keep", "")
        let ex = LocalShellExecutor(env: fx.env)
        let admin = AdminRunner(executor: ex, assumeRoot: true)
        let id = "timer00001"
        let meta = ManagedTaskMeta(id: id, name: "Бэкап", mechanism: .timer, schedule: ScheduleSpec(kind: .weekly, minute: 30, hour: 2, weekdays: [1, 4]), command: "echo backup", created: Date(timeIntervalSince1970: 1_700_000_100))
        _ = try await admin.run(try SchedulerScript.writeFiles(meta: meta, home: fx.home))
        let inst = SchedulerScript.installTimer(meta: meta, home: fx.home, login: "ivan", enabled: true)
        check(inst != nil)
        let r = try await admin.runPrivileged(inst!)
        check(r.ok, "\(r.stderr)")
        let timer = fx.read("units/nexus-\(id).timer"), service = fx.read("units/nexus-\(id).service")
        check(timer.contains("OnCalendar=Mon,Thu *-*-* 02:30:00") && timer.contains("Persistent=true"), timer)
        check(service.contains("User=ivan") && service.contains("ExecStart=/bin/sh '\(fx.home)/.local/share/nexus-tasks/\(id).sh'") && service.contains("Type=oneshot"), service)
        check(fx.read("state/systemctl.log").contains("enable --now nexus-\(id).timer"))
        var l = SchedulerParser.parse(try await admin.run(SchedulerScript.list()).stdout)
        check(l?.systemd == true && l?.tasks.count == 1 && l?.tasks[0].enabled == true && l?.tasks[0].nextRun != nil, "\(String(describing: l?.tasks))")
        check(l?.foreign.contains { $0.source == .timer && $0.schedule == "apt-daily.timer" } == true && l?.foreign.contains { $0.schedule.hasPrefix("nexus-") } == false)
        _ = try await admin.runPrivileged(SchedulerScript.setTimerEnabled(id: id, enabled: false)!)
        l = SchedulerParser.parse(try await admin.run(SchedulerScript.list()).stdout)
        check(l?.tasks[0].enabled == false)
        _ = try await admin.runPrivileged(SchedulerScript.removeTimer(id: id)!)
        check(!FileManager.default.fileExists(atPath: "\(fx.unitDir)/nexus-\(id).timer") && !FileManager.default.fileExists(atPath: "\(fx.unitDir)/nexus-\(id).service"))
        check(SchedulerScript.installTimer(meta: ManagedTaskMeta(id: id, name: "x", mechanism: .timer, schedule: ScheduleSpec(kind: .daily, minute: 99), command: "x"), home: fx.home, login: "ivan", enabled: true) == nil, "неверное расписание не устанавливается")
        check(SchedulerScript.installTimer(meta: meta, home: fx.home, login: "iv an; x", enabled: true) == nil, "имя пользователя проверяется")
    }
}
