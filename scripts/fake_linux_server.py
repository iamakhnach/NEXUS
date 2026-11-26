#!/usr/bin/env python3
"""Симулятор Linux-сервера для разработки и демонстрации (НЕ часть приложения).

Раз в секунду переписывает файлы в формате /proc, /sys, /etc и поддельные утилиты
(uname, nvidia-smi, ps, df…) в каталоге <dir>. sshd, запущенный scripts/fake-linux-sshd.sh,
подставляет этот каталог в сессии через SetEnv, поэтому Dashboard получает «сервер Linux»
с живыми меняющимися счётчиками по настоящему SSH.

Использование: fake_linux_server.py <каталог>
"""
import math, os, random, signal, sys, time

root = sys.argv[1]
random.seed(7)
running = True
signal.signal(signal.SIGTERM, lambda *_: globals().update(running=False))
signal.signal(signal.SIGINT, lambda *_: globals().update(running=False))


def put(rel, text, exe=False):
    path = os.path.join(root, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(text)
    if exe:
        os.chmod(tmp, 0o755)
    os.replace(tmp, path)  # атомарно: читатель не увидит половину файла


# ---- статические части ----
put("etc/os-release", 'PRETTY_NAME="Debian GNU/Linux 12 (bookworm) [демо]"\nNAME="Debian GNU/Linux"\nID=debian\n')
put("bin/uname", '#!/bin/sh\ncase "$1" in -s) echo Linux;; -r) echo 6.1.0-18-amd64;; -m) echo x86_64;; esac\n', True)
put("bin/hostname", "#!/bin/sh\necho demo-linux\n", True)
put("bin/id", "#!/bin/sh\necho 1000\n", True)
put("bin/lscpu", '#!/bin/sh\necho "CPU(s): 8"\necho "Thread(s) per core: 2"\necho "Core(s) per socket: 4"\necho "Socket(s): 1"\necho "Model name: AMD Ryzen 7 5800X (демо)"\n', True)
put("bin/ip", '#!/bin/sh\necho "2: eth0    inet 10.20.30.40/24 brd 10.20.30.255 scope global eth0\\       valid_lft forever"\n', True)
put("bin/df", """#!/bin/sh
echo "Filesystem     1024-blocks      Used Available Capacity Mounted on"
echo "/dev/nvme0n1p2   488378368 213000000 275378368      44% /"
echo "/dev/sda1       3906228224 3200000000 706228224     82% /mnt/storage"
echo "tmpfs             16384000         0  16384000       0% /dev/shm"
""", True)
put("proc/mounts", "/dev/nvme0n1p2 / ext4 rw 0 0\n/dev/sda1 /mnt/storage xfs rw 0 0\ntmpfs /dev/shm tmpfs rw 0 0\n")
put("proc/cpuinfo", "".join(
    f"processor\t: {i}\nmodel name\t: AMD Ryzen 7 5800X (демо)\nphysical id\t: 0\ncpu cores\t: 8\n\n" for i in range(8)))
put("proc/net/tcp", "  sl  local_address rem_address   st\n" + "".join(
    f"   {i}: 0100007F:1F90 0100007F:C350 01\n" for i in range(34)) + "   99: 00000000:0016 00000000:0000 0A\n")
put("proc/net/tcp6", "  sl  local_address rem_address   st\n   0: 0000:0016 0000:0000 0A\n")
put("sys/class/net/eth0/operstate", "up\n")
put("sys/class/net/eth0/address", "52:54:00:de:ad:01\n")
put("sys/class/net/eth0/speed", "2500\n")
put("sys/class/net/eth0/mtu", "1500\n")
put("sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq", "4850000\n")

put("etc/passwd", f"demo:x:{os.getuid()}:{os.getuid()}::/home/demo:/bin/sh\nroot:x:0:0::/root:/bin/sh\n")
PROCS = [(1840, "nginx", 0.18, 100000), (2210, "postgres", 0.12, 900000), (3150, "node", 0.09, 300000), (911, "dockerd", 0.03, 60000)]
proc_ticks = {pid: 1000 for pid, *_ in PROCS}

# ---- динамика ----
t0 = time.time()
base_up = 5 * 86400 + 4000
cpu = [[0] * 8 for _ in range(8)]            # user nice system idle iowait irq softirq steal
rx = 8_000_000_000; tx = 2_000_000_000
rd_sec = 900_000_000; wr_sec = 600_000_000; rd_io = 40_000_000; wr_io = 30_000_000
gpu_util = 20.0
HZ = 100
mem_used_kb = 6_800_000

while running:
    t = time.time() - t0
    base = 0.30 + 0.22 * math.sin(t / 25) + 0.08 * math.sin(t / 7)
    lines = []
    tot = [0] * 8
    for i in range(8):
        load = min(0.97, max(0.02, base + random.uniform(-0.15, 0.25) * (1 if i % 3 == 0 else 0.4)))
        busy = int(HZ * load)
        user = int(busy * 0.72); system = busy - user
        wait = int(HZ * random.uniform(0, 0.03)); steal = 0
        idle = max(0, HZ - busy - wait)
        d = [user, 0, system, idle, wait, 0, int(busy * 0.04), steal]
        cpu[i] = [a + b for a, b in zip(cpu[i], d)]
        tot = [a + b for a, b in zip(tot, cpu[i])]
        lines.append(f"cpu{i} " + " ".join(map(str, cpu[i])) + " 0 0")
    put("proc/stat", "cpu  " + " ".join(map(str, tot)) + " 0 0\n" + "\n".join(lines) + "\nintr 1\n")

    up = base_up + t
    put("proc/uptime", f"{up:.2f} {up * 7.2:.2f}\n")
    put("proc/loadavg", f"{base * 8:.2f} {base * 7.5:.2f} {base * 6:.2f} 3/412 9999\n")

    mem_used_kb = max(4_000_000, min(14_000_000, mem_used_kb + random.randint(-30_000, 35_000)))
    total = 32_768_000
    put("proc/meminfo", f"MemTotal: {total} kB\nMemFree: {total - mem_used_kb - 9_000_000} kB\n"
        f"MemAvailable: {total - mem_used_kb} kB\nBuffers: 700000 kB\nCached: 8000000 kB\nSReclaimable: 300000 kB\n"
        f"SwapTotal: 8388604 kB\nSwapFree: 8100000 kB\n")

    spike = 12_000_000 if random.random() < 0.06 else 0
    rx += int(900_000 + 700_000 * (1 + math.sin(t / 12)) + spike + random.randint(0, 200_000))
    tx += int(350_000 + 250_000 * (1 + math.sin(t / 17)) + random.randint(0, 80_000))
    put("proc/net/dev",
        "Inter-|   Receive                                                |  Transmit\n"
        " face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed\n"
        f"    lo: 5000000 1000 0 0 0 0 0 0 5000000 1000 0 0 0 0 0 0\n"
        f"  eth0: {rx} {rx // 900} 0 0 0 0 0 0 {tx} {tx // 800} 0 0 0 0 0 0\n")

    burst = 1 + (8 if random.random() < 0.1 else 0)
    rd_sec += random.randint(200, 3000) * burst; wr_sec += random.randint(500, 6000) * burst
    rd_io += random.randint(5, 60) * burst; wr_io += random.randint(10, 90) * burst
    put("proc/diskstats",
        f"   8  0 sda {rd_io} 0 {rd_sec} 1000 {wr_io} 0 {wr_sec} 2000 0 3000 4000\n"
        f"   8  1 sda1 {rd_io} 0 {rd_sec} 1000 {wr_io} 0 {wr_sec} 2000 0 3000 4000\n"
        f" 259  0 nvme0n1 {rd_io * 2} 0 {rd_sec * 2} 1000 {wr_io * 2} 0 {wr_sec * 2} 2000 0 3000 4000\n"
        f"   7  0 loop0 1 0 2 0 0 0 0 0 0 0 0\n")

    for pid, comm, share, rss in PROCS:
        proc_ticks[pid] += int(HZ * 8 * share * (0.6 + 0.8 * base))   # ~8 ядер, доля процесса
        put(f"proc/{pid}/stat", f"{pid} ({comm}) S 1 1 1 0 -1 0 0 0 0 0 {proc_ticks[pid]} {proc_ticks[pid] // 5} 0 0 20 0 1 0 5000 1000 {rss} 0\n")

    pkg = 38 + 30 * min(1, base) + random.uniform(-1, 1)
    put("sys/class/thermal/thermal_zone0/type", "x86_pkg_temp\n")
    put("sys/class/thermal/thermal_zone0/temp", f"{int(pkg * 1000)}\n")
    put("sys/class/hwmon/hwmon0/name", "k10temp\n")
    put("sys/class/hwmon/hwmon0/temp1_input", f"{int((pkg + 3) * 1000)}\n")
    put("sys/class/hwmon/hwmon0/temp1_label", "Tctl\n")
    put("sys/class/hwmon/hwmon1/name", "nvme\n")
    put("sys/class/hwmon/hwmon1/temp1_input", f"{int((38 + 6 * base) * 1000)}\n")
    put("sys/class/hwmon/hwmon1/temp1_label", "Composite\n")
    put("sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq", f"{int((2200 + 2400 * base) * 1000)}\n")
    put("sys/devices/system/cpu/cpu1/cpufreq/scaling_cur_freq", f"{int((2200 + 2200 * base) * 1000)}\n")

    gpu_util = max(0, min(100, gpu_util + random.uniform(-12, 14)))
    put("gpu.csv", f"0, NVIDIA GeForce RTX 4080, {gpu_util:.0f}, {4000 + gpu_util * 90:.0f}, 16376, {45 + gpu_util * 0.3:.0f}, "
        f"{40 + gpu_util * 2.2:.1f}, 320.00, {1200 + gpu_util * 12:.0f}, 11200\n")
    put("bin/nvidia-smi", f'#!/bin/sh\ncat "{root}/gpu.csv"\n', True)

    c = lambda base_, k: base_ * (0.7 + 0.6 * random.random()) if k else base_
    put("ps.cpu", "".join([
        f" 1840 www-data  {c(18 * base, 1):.1f}  2.1 1048576 98000 S   nginx\n",
        f" 2210 postgres  {c(12 * base, 1):.1f} 11.4 3700000 98000 Ssl postgres\n",
        f" 3150 deploy    {c(9 * base, 1):.1f}  4.0 1300000 40000 Sl  node\n",
        f"  911 root      {c(2.5 * base, 1):.1f}  0.4  120000 500000 Ssl dockerd\n",
        f"    1 root       0.1  0.1   16000 500000 Ss  systemd\n"]))
    put("ps.mem", "".join([
        " 2210 postgres   8.0 11.4 3700000 98000 Ssl postgres\n",
        " 3150 deploy     6.0  4.0 1300000 40000 Sl  node\n",
        " 1840 www-data   3.0  2.1 1048576 98000 S   nginx\n",
        "  911 root       1.0  0.4  120000 500000 Ssl dockerd\n"]))
    put("bin/ps", f'#!/bin/sh\ncase "$*" in *--sort=-pcpu*) cat "{root}/ps.cpu";; *--sort=-rss*) cat "{root}/ps.mem";; esac\n', True)

    time.sleep(1)
