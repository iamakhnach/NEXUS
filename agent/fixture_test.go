package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// writeFixture создаёт деревья /proc, /sys, /etc в формате Linux.
// step 0 и 1 — два момента времени, между ними 2 секунды.
func writeFixture(t *testing.T, dir string, step int) {
	t.Helper()
	w := func(rel, text string) {
		p := filepath.Join(dir, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	pick := func(a, b string) string {
		if step == 1 {
			return b
		}
		return a
	}
	w("proc/uptime", pick("1000.00 3800.00\n", "1002.00 3804.00\n"))
	w("proc/stat", fmt.Sprintf("cpu  %s\ncpu0 %s\ncpu1 %s\nintr 1\n",
		pick("1000 50 400 8000 100 0 20 0 0 0", "1100 50 440 8240 110 0 30 0 0 0"),
		pick("500 25 200 4000 50 0 10 0 0 0", "580 25 220 4090 60 0 10 0 0 0"),
		pick("500 25 200 4000 50 0 10 0 0 0", "520 25 220 4150 50 0 20 0 0 0")))
	w("proc/meminfo", "MemTotal: 16384000 kB\nMemFree: 2048000 kB\nMemAvailable: 8192000 kB\nBuffers: 512000 kB\nCached: 4096000 kB\nSReclaimable: 256000 kB\nSwapTotal: 2097152 kB\nSwapFree: 2000000 kB\n")
	w("proc/loadavg", "0.52 0.48 0.40 2/345 12345\n")
	w("proc/net/dev", fmt.Sprintf("Inter-|   Receive |  Transmit\n face |bytes packets errs drop fifo frame compressed multicast|bytes packets errs drop fifo colls carrier compressed\n"+
		"    lo: 1000 10 0 0 0 0 0 0 1000 10 0 0 0 0 0 0\n  eth0: %s 1000 1 2 0 0 0 0 %s 800 0 3 0 0 0 0\ndocker0: %s 100 0 0 0 0 0 0 %s 80 0 0 0 0 0 0\n",
		pick("1000000", "3000000"), pick("500000", "1500000"), pick("200000", "400000"), pick("100000", "200000")))
	w("proc/diskstats", fmt.Sprintf("   8 0 sda %s 0 900 1300\n   8 1 sda1 %s 0 800 1100\n 259 0 nvme0n1 %s 0 250 300\n 259 1 nvme0n1p1 999 0 99999 90 999 0 99999 190 0 240 280\n   7 0 loop0 999 0 99999 1 0 0 0 0 0 1 1\n",
		pick("1000 0 20000 500 2000 0 40000 800", "1100 0 28000 600 2200 0 48000 900"),
		pick("900 0 19000 400 1900 0 39000 700", "1900 0 99000 400 2900 0 99000 700"),
		pick("500 0 10000 100 600 0 12000 200", "600 0 14000 110 700 0 16000 210")))
	// В тестах корень файловой системы реальный: statfs("/") работает и на Linux, и на macOS.
	w("proc/mounts", "/dev/sda1 / ext4 rw 0 0\ntmpfs /dev/shm tmpfs rw 0 0\n/dev/sdb1 /nonexistent/mnt xfs rw 0 0\n")
	w("proc/net/tcp", "  sl  local rem st\n   0: 0100007F:0035 00000000:0000 0A\n   1: 0100007F:1F90 0100007F:C350 01\n   2: 0100007F:C350 0100007F:1F90 01\n")
	w("proc/net/tcp6", "  sl  local rem st\n   0: 0000:0016 0000:0000 0A\n")
	w("proc/cpuinfo", strings.Repeat("processor\t: 0\nmodel name\t: Test CPU @ 3.2GHz\nphysical id\t: 0\ncpu cores\t: 4\n\n", 8))
	w("sys/class/thermal/thermal_zone0/type", "x86_pkg_temp\n")
	w("sys/class/thermal/thermal_zone0/temp", "55000\n")
	w("sys/class/thermal/thermal_zone1/type", "acpitz\n")
	w("sys/class/thermal/thermal_zone1/temp", "27800\n")
	w("sys/class/hwmon/hwmon0/name", "coretemp\n")
	w("sys/class/hwmon/hwmon0/temp1_input", "57000\n")
	w("sys/class/hwmon/hwmon0/temp1_label", "Package id 0\n")
	w("sys/class/hwmon/hwmon1/name", "nvme\n")
	w("sys/class/hwmon/hwmon1/temp1_input", "41850\n")
	w("sys/class/hwmon/hwmon1/temp1_label", "Composite\n")
	w("sys/class/hwmon/hwmon2/name", "weird\n")
	w("sys/class/hwmon/hwmon2/temp1_input", "999999999\n")
	w("sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq", "3400000\n")
	w("sys/devices/system/cpu/cpu1/cpufreq/scaling_cur_freq", "3600000\n")
	w("sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq", "4200000\n")
	w("sys/class/net/eth0/operstate", "up\n")
	w("sys/class/net/eth0/address", "52:54:00:12:34:56\n")
	w("sys/class/net/eth0/speed", "1000\n")
	w("sys/class/net/eth0/mtu", "1500\n")
	w("etc/os-release", "PRETTY_NAME=\"Debian GNU/Linux 12 (bookworm)\"\n")
	w("etc/passwd", "root:x:0:0::/root:/bin/sh\nwww-data:x:33:33::/var/www:/usr/sbin/nologin\n")
	// Процессы: тики растут между замерами (clk=100): nginx +60 за 2 с = 30 % ядра.
	proc := func(pid int, comm string, ticks, rssPages, start int) {
		w(fmt.Sprintf("proc/%d/stat", pid), fmt.Sprintf("%d (%s) S 1 1 1 0 -1 0 0 0 0 0 %d 0 0 0 20 0 1 0 %d 1000 %d 0\n",
			pid, comm, ticks, start, rssPages))
	}
	if step == 0 {
		proc(100, "nginx", 1000, 25000, 50000)
		proc(200, "post gres (x)", 500, 100000, 60000) // скобки и пробелы в имени
	} else {
		proc(100, "nginx", 1060, 25000, 50000)
		proc(200, "post gres (x)", 510, 100000, 60000)
	}
	proc(300, "idle", 5, 10, 70000)
	w("proc/self/ignored", "x") // нечисловые имена игнорируются
}
