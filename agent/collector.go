package main

import (
	"bufio"
	"context"
	"math"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unicode"
)

// Collector читает /proc и /sys напрямую (без внешних утилит, кроме nvidia-smi) и
// считает скорости по точным интервалам между замерами. Пути можно переопределить
// NEXUS_PROC / NEXUS_SYS / NEXUS_ETC — для проверок на фикстурах и демонстрации.
type Collector struct {
	proc, sys, etc string
	prev           *rawState
	users          map[uint32]string
	usersLoaded    bool
	gpuAt          time.Time
	gpuCache       []GPUMetrics
	gpuNote        *string
	gpuMinPeriod   time.Duration
	gpuSeen        bool
}

type cpuCounters struct{ user, nice, system, idle, iowait, irq, softirq, steal uint64 }

func (c cpuCounters) total() uint64 {
	return c.user + c.nice + c.system + c.idle + c.iowait + c.irq + c.softirq + c.steal
}

type netCounters struct{ rx, tx, rxErr, txErr, rxDrop, txDrop uint64 }
type diskCounters struct{ reads, writes, secRead, secWritten uint64 }

type rawState struct {
	at    time.Time
	up    float64
	cpu   *cpuCounters
	cores []cpuCounters
	net   map[string]netCounters
	disk  *diskCounters
	procs map[int]uint64
}

func NewCollector() *Collector {
	env := func(k, d string) string {
		if v := os.Getenv(k); v != "" {
			return v
		}
		return d
	}
	return &Collector{
		proc: env("NEXUS_PROC", "/proc"), sys: env("NEXUS_SYS", "/sys"), etc: env("NEXUS_ETC", "/etc"),
		gpuMinPeriod: 2 * time.Second,
	}
}

func (c *Collector) read(path string) (string, bool) {
	b, err := os.ReadFile(path)
	if err != nil {
		return "", false
	}
	return string(b), true
}

func (c *Collector) readTrim(path string) (string, bool) {
	s, ok := c.read(path)
	return strings.TrimSpace(s), ok
}

// ---------- безопасные преобразования ----------

func parseU(s string) (uint64, bool) {
	v, err := strconv.ParseUint(strings.TrimSpace(s), 10, 64)
	return v, err == nil
}

func parseF(s string) (float64, bool) {
	v, err := strconv.ParseFloat(strings.TrimSpace(s), 64)
	if err != nil || math.IsNaN(v) || math.IsInf(v, 0) {
		return 0, false
	}
	return v, true
}

// sanitize убирает управляющие символы и ограничивает длину (вывод ядра/процессов недоверенный).
func sanitize(s string, max int) string {
	var b strings.Builder
	n := 0
	for _, r := range s {
		if unicode.IsControl(r) || unicode.Is(unicode.Cf, r) {
			continue
		}
		b.WriteRune(r)
		if n++; n >= max {
			break
		}
	}
	return strings.TrimSpace(b.String())
}

// ---------- CPU ----------

func parseStat(text string) (total *cpuCounters, cores []cpuCounters) {
	for _, line := range strings.Split(text, "\n") {
		f := strings.Fields(line)
		if len(f) < 5 || !strings.HasPrefix(f[0], "cpu") {
			continue
		}
		v := make([]uint64, 8)
		for i := 0; i < 8 && i+1 < len(f); i++ {
			v[i], _ = parseU(f[i+1])
		}
		cc := cpuCounters{v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7]}
		if f[0] == "cpu" {
			t := cc
			total = &t
		} else if _, err := strconv.Atoi(f[0][3:]); err == nil {
			cores = append(cores, cc)
		}
	}
	return
}

type cpuShare struct{ usage, user, system, iowait, steal, idle float64 }

func shares(p, c cpuCounters) (cpuShare, bool) {
	d := func(a, b uint64) (uint64, bool) { return b - a, b >= a }
	var v [8]uint64
	pairs := [8][2]uint64{{p.user, c.user}, {p.nice, c.nice}, {p.system, c.system}, {p.idle, c.idle},
		{p.iowait, c.iowait}, {p.irq, c.irq}, {p.softirq, c.softirq}, {p.steal, c.steal}}
	var total uint64
	for i, pr := range pairs {
		x, ok := d(pr[0], pr[1])
		if !ok {
			return cpuShare{}, false
		}
		v[i] = x
		total += x
	}
	if total == 0 {
		return cpuShare{}, false
	}
	t := float64(total)
	idle, wait := float64(v[3])/t*100, float64(v[4])/t*100
	return cpuShare{
		usage: math.Max(0, 100-idle-wait), user: float64(v[0]+v[1]) / t * 100,
		system: float64(v[2]+v[5]+v[6]) / t * 100, iowait: wait, steal: float64(v[7]) / t * 100, idle: idle,
	}, true
}

// ---------- сеть / диски ----------

func parseNetDev(text string) map[string]netCounters {
	out := map[string]netCounters{}
	lines := strings.Split(text, "\n")
	if len(lines) <= 2 {
		return out
	}
	for _, line := range lines[2:] {
		i := strings.Index(line, ":")
		if i < 0 {
			continue
		}
		name := strings.TrimSpace(line[:i])
		f := strings.Fields(line[i+1:])
		if name == "" || len(f) < 12 {
			continue
		}
		n := func(k int) uint64 { v, _ := parseU(f[k]); return v }
		out[sanitize(name, 32)] = netCounters{n(0), n(8), n(2), n(10), n(3), n(11)}
	}
	return out
}

var wholeDisk = regexp.MustCompile(`^(sd[a-z]+|vd[a-z]+|xvd[a-z]+|hd[a-z]+|nvme\d+n\d+|mmcblk\d+)$`)

func parseDiskstats(text string) *diskCounters {
	var d diskCounters
	any := false
	for _, line := range strings.Split(text, "\n") {
		f := strings.Fields(line)
		if len(f) < 10 || !wholeDisk.MatchString(f[2]) {
			continue
		}
		rd, ok1 := parseU(f[3])
		sr, ok2 := parseU(f[5])
		wr, ok3 := parseU(f[7])
		sw, ok4 := parseU(f[9])
		if !(ok1 && ok2 && ok3 && ok4) {
			continue
		}
		d.reads += rd
		d.secRead += sr
		d.writes += wr
		d.secWritten += sw
		any = true
	}
	if !any {
		return nil
	}
	return &d
}

func isVirtualIface(n string) bool {
	if n == "lo" {
		return true
	}
	for _, p := range []string{"veth", "docker", "br-", "virbr", "cni", "flannel", "cali", "lxc", "tap", "vnet"} {
		if strings.HasPrefix(n, p) {
			return true
		}
	}
	return false
}

// ---------- файловые системы ----------

var pseudoFS = map[string]bool{
	"tmpfs": true, "devtmpfs": true, "squashfs": true, "proc": true, "sysfs": true, "cgroup": true, "cgroup2": true,
	"devpts": true, "securityfs": true, "debugfs": true, "tracefs": true, "configfs": true, "fusectl": true,
	"pstore": true, "bpf": true, "autofs": true, "mqueue": true, "hugetlbfs": true, "efivarfs": true, "ramfs": true,
	"binfmt_misc": true, "nsfs": true, "overlay": true, "iso9660": true, "fuse.lxcfs": true, "fuse.gvfsd-fuse": true,
}

func unescapeMount(s string) string {
	return strings.NewReplacer(`\040`, " ", `\011`, "\t", `\134`, `\`).Replace(s)
}

func (c *Collector) filesystems() []FilesystemUsage {
	text, ok := c.read(filepath.Join(c.proc, "mounts"))
	if !ok {
		return nil
	}
	byDevice := map[string]FilesystemUsage{}
	var order []string
	var pseudoOrOther []FilesystemUsage
	for _, line := range strings.Split(text, "\n") {
		f := strings.Fields(line)
		if len(f) < 3 {
			continue
		}
		dev, mp, typ := f[0], unescapeMount(f[1]), f[2]
		root := mp == "/" && typ == "overlay"
		if pseudoFS[typ] && !root {
			continue
		}
		real := strings.HasPrefix(dev, "/") || root || map[string]bool{"zfs": true, "btrfs": true, "nfs": true, "nfs4": true, "cifs": true, "ceph": true}[typ]
		if !real {
			continue
		}
		var st syscall.Statfs_t
		if syscall.Statfs(mp, &st) != nil || st.Blocks == 0 {
			continue
		}
		bs := uint64(st.Bsize)
		fs := FilesystemUsage{
			Device: sanitize(dev, 80), MountPoint: sanitize(mp, 120), Type: sp(sanitize(typ, 24)),
			TotalBytes: uint64(st.Blocks) * bs, AvailableBytes: uint64(st.Bavail) * bs,
			UsedBytes: (uint64(st.Blocks) - uint64(st.Bfree)) * bs,
		}
		if !strings.HasPrefix(dev, "/") {
			pseudoOrOther = append(pseudoOrOther, fs)
			continue
		}
		if ex, ok := byDevice[dev]; ok {
			// Одно устройство в нескольких местах (bind): показываем кратчайший путь.
			if len(fs.MountPoint) < len(ex.MountPoint) {
				byDevice[dev] = fs
			}
		} else {
			byDevice[dev] = fs
			order = append(order, dev)
		}
	}
	out := make([]FilesystemUsage, 0, len(order)+len(pseudoOrOther))
	for _, d := range order {
		out = append(out, byDevice[d])
	}
	return append(out, pseudoOrOther...)
}

// ---------- температуры ----------

func tempFromMilli(v float64) (float64, bool) {
	c := v / 1000
	return c, c >= -40 && c <= 150
}

func classifyTemp(chip, label string) string {
	c, l := strings.ToLower(chip), strings.ToLower(label)
	for _, g := range []string{"nouveau", "amdgpu", "radeon", "nvidia"} {
		if strings.Contains(c, g) {
			return "gpu"
		}
	}
	for _, g := range []string{"coretemp", "k10temp", "zenpower", "x86_pkg_temp", "cpu-thermal", "cpu_thermal", "soc_thermal", "soc-thermal", "cpu"} {
		if strings.Contains(c, g) {
			return "cpu"
		}
	}
	for _, g := range []string{"package", "tctl", "tdie", "cpu"} {
		if strings.Contains(l, g) {
			return "cpu"
		}
	}
	return "other"
}

func (c *Collector) temperatures() *[]TemperatureReading {
	out := []TemperatureReading{}
	seen := false
	zones, _ := filepath.Glob(filepath.Join(c.sys, "class/thermal/thermal_zone*"))
	for _, z := range zones {
		raw, ok := c.readTrim(filepath.Join(z, "temp"))
		if !ok {
			continue
		}
		seen = true
		typ, _ := c.readTrim(filepath.Join(z, "type"))
		if v, ok := parseF(raw); ok {
			if t, ok := tempFromMilli(v); ok {
				label := sanitize(typ, 40)
				if label == "" {
					label = "thermal"
				}
				out = append(out, TemperatureReading{label, t, classifyTemp(label, "")})
			}
		}
	}
	hw, _ := filepath.Glob(filepath.Join(c.sys, "class/hwmon/hwmon*"))
	for _, h := range hw {
		name, _ := c.readTrim(filepath.Join(h, "name"))
		inputs, _ := filepath.Glob(filepath.Join(h, "temp*_input"))
		sort.Strings(inputs)
		for _, in := range inputs {
			raw, ok := c.readTrim(in)
			if !ok {
				continue
			}
			seen = true
			label, _ := c.readTrim(strings.TrimSuffix(in, "_input") + "_label")
			if v, ok := parseF(raw); ok {
				if t, ok := tempFromMilli(v); ok {
					chip, lb := sanitize(name, 32), sanitize(label, 32)
					full := chip
					if lb != "" {
						full = chip + " " + lb
					}
					out = append(out, TemperatureReading{full, t, classifyTemp(chip, lb)})
				}
			}
		}
	}
	if !seen {
		return nil
	}
	return &out
}

// ---------- GPU ----------

func numOrNil(s string) *float64 {
	s = strings.TrimSpace(s)
	if strings.HasPrefix(s, "[") {
		return nil
	}
	if v, ok := parseF(s); ok {
		return &v
	}
	return nil
}

// parseNvidiaQ достаёт загрузку из «Gpu : 17 %» (вывод nvidia-smi -q -d UTILIZATION).
func parseNvidiaQ(text string) *float64 {
	for _, line := range strings.Split(text, "\n") {
		t := strings.TrimSpace(line)
		if !strings.HasPrefix(t, "Gpu") {
			continue
		}
		i := strings.Index(t, ":")
		if i < 0 {
			continue
		}
		f := strings.Fields(strings.TrimSpace(t[i+1:]))
		if len(f) == 0 {
			continue
		}
		if v, ok := parseF(strings.TrimSuffix(f[0], "%")); ok && v >= 0 && v <= 100 {
			return &v
		}
	}
	return nil
}

// nvidiaUtilizationFallback: если табличный запрос дал [N/A], берём загрузку из подробного отчёта.
func nvidiaUtilizationFallback(path string, list []GPUMetrics) {
	for i := range list {
		if list[i].Utilization != nil {
			continue
		}
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		cmd := exec.CommandContext(ctx, path, "-q", "-d", "UTILIZATION", "-i", strconv.Itoa(list[i].Index))
		cmd.Env = append(os.Environ(), "LC_ALL=C")
		out, err := cmd.Output()
		cancel()
		if err == nil {
			list[i].Utilization = parseNvidiaQ(string(out))
		}
	}
}

func mibToBytes(f *float64) *uint64 {
	if f == nil || *f < 0 || *f > 1e12 {
		return nil
	}
	return up(uint64(*f * 1048576))
}

func parseNvidia(text string) []GPUMetrics {
	var out []GPUMetrics
	for _, line := range strings.Split(text, "\n") {
		p := strings.Split(line, ",")
		if len(p) < 10 {
			continue
		}
		idx, err := strconv.Atoi(strings.TrimSpace(p[0]))
		if err != nil {
			continue
		}
		out = append(out, GPUMetrics{
			Index: idx, Vendor: "NVIDIA", Name: sanitize(p[1], 80), Utilization: numOrNil(p[2]),
			VRAMUsed: mibToBytes(numOrNil(p[3])), VRAMTotal: mibToBytes(numOrNil(p[4])),
			Temperature: numOrNil(p[5]), PowerWatts: numOrNil(p[6]), PowerLimitWatts: numOrNil(p[7]),
			ClockMHz: numOrNil(p[8]), MemoryClockMHz: numOrNil(p[9]),
		})
	}
	return out
}

func (c *Collector) amdGPUs(start int) []GPUMetrics {
	var out []GPUMetrics
	cards, _ := filepath.Glob(filepath.Join(c.sys, "class/drm/card[0-9]*"))
	for _, card := range cards {
		d := filepath.Join(card, "device")
		busy, ok := c.readTrim(filepath.Join(d, "gpu_busy_percent"))
		if !ok {
			continue
		}
		g := GPUMetrics{Index: start + len(out), Vendor: "AMD", Name: "AMD GPU (" + sanitize(filepath.Base(card), 16) + ")"}
		g.Utilization = numOrNil(busy)
		if s, ok := c.readTrim(filepath.Join(d, "mem_info_vram_used")); ok {
			if v, ok := parseU(s); ok {
				g.VRAMUsed = up(v)
			}
		}
		if s, ok := c.readTrim(filepath.Join(d, "mem_info_vram_total")); ok {
			if v, ok := parseU(s); ok {
				g.VRAMTotal = up(v)
			}
		}
		if m, _ := filepath.Glob(filepath.Join(d, "hwmon/hwmon*/temp1_input")); len(m) > 0 {
			if s, ok := c.readTrim(m[0]); ok {
				if v, ok := parseF(s); ok {
					if t, ok := tempFromMilli(v); ok {
						g.Temperature = &t
					}
				}
			}
		}
		if m, _ := filepath.Glob(filepath.Join(d, "hwmon/hwmon*/power1_average")); len(m) > 0 {
			if s, ok := c.readTrim(m[0]); ok {
				if v, ok := parseF(s); ok {
					w := v / 1e6
					g.PowerWatts = &w
				}
			}
		}
		out = append(out, g)
	}
	return out
}

// gpus возвращает nil, если узнать не удалось, и пустой срез, если видеокарт нет.
func (c *Collector) gpus(now time.Time) (*[]GPUMetrics, *string) {
	if !c.gpuAt.IsZero() && now.Sub(c.gpuAt) < c.gpuMinPeriod && c.gpuSeen {
		if c.gpuCache == nil && c.gpuNote != nil {
			return nil, c.gpuNote
		}
		cp := append([]GPUMetrics{}, c.gpuCache...)
		return &cp, c.gpuNote
	}
	var list []GPUMetrics
	var note *string
	if path, err := exec.LookPath("nvidia-smi"); err == nil {
		ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
		cmdQ := exec.CommandContext(ctx, path,
			"--query-gpu=index,name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw,power.limit,clocks.sm,clocks.mem",
			"--format=csv,noheader,nounits")
		cmdQ.Env = append(os.Environ(), "LC_ALL=C") // десятичная точка вне зависимости от локали пользователя
		out, err := cmdQ.Output()
		cancel()
		if err != nil {
			note = sp("nvidia-smi завершился с ошибкой")
		} else {
			list = parseNvidia(string(out))
			nvidiaUtilizationFallback(path, list)
		}
	}
	list = append(list, c.amdGPUs(len(list))...)
	c.gpuAt, c.gpuSeen = now, true
	c.gpuCache, c.gpuNote = list, note
	if note != nil && len(list) == 0 {
		return nil, note
	}
	if list == nil {
		list = []GPUMetrics{}
	}
	return &list, note
}

// ---------- процессы ----------

func (c *Collector) userName(uid uint32) string {
	if !c.usersLoaded {
		c.usersLoaded = true
		c.users = map[uint32]string{}
		if text, ok := c.read(filepath.Join(c.etc, "passwd")); ok {
			for _, line := range strings.Split(text, "\n") {
				f := strings.Split(line, ":")
				if len(f) >= 3 {
					if id, err := strconv.ParseUint(f[2], 10, 32); err == nil {
						if _, dup := c.users[uint32(id)]; !dup {
							c.users[uint32(id)] = sanitize(f[0], 32)
						}
					}
				}
			}
		}
	}
	if n, ok := c.users[uid]; ok {
		return n
	}
	return strconv.FormatUint(uint64(uid), 10)
}

type procRow struct {
	pid   int
	ticks uint64
	e     ProcessEntry
}

// processes считает мгновенную загрузку CPU по приращению тиков процесса.
func (c *Collector) processes(dt float64, upSec float64, memTotal uint64, cur map[int]uint64) (cpuTop, memTop *[]ProcessEntry) {
	entries, err := os.ReadDir(c.proc)
	if err != nil {
		return nil, nil
	}
	const clk = 100.0
	page := uint64(os.Getpagesize())
	var rows []ProcessEntry
	any := false
	for _, en := range entries {
		pid, err := strconv.Atoi(en.Name())
		if err != nil {
			continue
		}
		raw, ok := c.read(filepath.Join(c.proc, en.Name(), "stat"))
		if !ok {
			continue
		}
		// comm может содержать пробелы и скобки: берём последнюю «)».
		l, r := strings.Index(raw, "("), strings.LastIndex(raw, ")")
		if l < 0 || r < l {
			continue
		}
		comm := sanitize(raw[l+1:r], 80)
		f := strings.Fields(raw[r+1:])
		if len(f) < 22 {
			continue
		}
		ut, _ := parseU(f[11])
		st, _ := parseU(f[12])
		start, _ := parseU(f[19])
		rss, _ := parseU(f[21])
		ticks := ut + st
		cur[pid] = ticks
		any = true
		var pcpu float64
		if prev, ok := c.prev.procTicks(pid); ok && dt >= 0.2 && ticks >= prev {
			pcpu = float64(ticks-prev) / clk / dt * 100
		}
		var uid uint32
		if info, err := os.Stat(filepath.Join(c.proc, en.Name())); err == nil {
			if s, ok := info.Sys().(*syscall.Stat_t); ok {
				uid = s.Uid
			}
		}
		var elapsed *int
		if e := upSec - float64(start)/clk; e >= 0 && e < 1e9 {
			elapsed = ip(int(e))
		}
		var mem float64
		if memTotal > 0 {
			mem = float64(rss*page) / float64(memTotal) * 100
		}
		state := ""
		if len(f) > 0 {
			state = sanitize(f[0], 4)
		}
		rows = append(rows, ProcessEntry{PID: pid, User: c.userName(uid), CPU: pcpu, Memory: mem,
			RSSBytes: rss * page, ElapsedSeconds: elapsed, State: state, Command: comm})
	}
	if !any {
		return nil, nil
	}
	byCPU := append([]ProcessEntry{}, rows...)
	sort.SliceStable(byCPU, func(i, j int) bool { return byCPU[i].CPU > byCPU[j].CPU })
	byMem := append([]ProcessEntry{}, rows...)
	sort.SliceStable(byMem, func(i, j int) bool { return byMem[i].RSSBytes > byMem[j].RSSBytes })
	top := func(s []ProcessEntry) *[]ProcessEntry {
		if len(s) > 15 {
			s = s[:15]
		}
		return &s
	}
	return top(byCPU), top(byMem)
}

func (s *rawState) procTicks(pid int) (uint64, bool) {
	if s == nil {
		return 0, false
	}
	v, ok := s.procs[pid]
	return v, ok
}

// ---------- основной замер ----------

func (c *Collector) Sample(now time.Time) *Snapshot {
	s := &Snapshot{Timestamp: now.UTC().Truncate(time.Second).Format(time.RFC3339)}
	cur := &rawState{at: now, net: map[string]netCounters{}, procs: map[int]uint64{}}
	dt := 0.0
	if c.prev != nil {
		dt = now.Sub(c.prev.at).Seconds()
	}
	haveDt := dt >= 0.2

	if t, ok := c.readTrim(filepath.Join(c.proc, "uptime")); ok {
		if f := strings.Fields(t); len(f) > 0 {
			if v, ok := parseF(f[0]); ok {
				cur.up = v
				s.Uptime = fp(v)
			}
		}
	}

	// CPU
	var cpu *CPUMetrics
	if text, ok := c.read(filepath.Join(c.proc, "stat")); ok {
		total, cores := parseStat(text)
		cur.cpu, cur.cores = total, cores
		cpu = &CPUMetrics{PerCore: []float64{}}
		if haveDt && total != nil && c.prev.cpu != nil {
			if sh, ok := shares(*c.prev.cpu, *total); ok {
				cpu.Usage, cpu.User, cpu.System, cpu.IOWait, cpu.Steal, cpu.Idle =
					fp(sh.usage), fp(sh.user), fp(sh.system), fp(sh.iowait), fp(sh.steal), fp(sh.idle)
			}
			if len(c.prev.cores) == len(cores) {
				for i := range cores {
					if sh, ok := shares(c.prev.cores[i], cores[i]); ok {
						cpu.PerCore = append(cpu.PerCore, sh.usage)
					} else {
						cpu.PerCore = append(cpu.PerCore, 0)
					}
				}
			}
		}
	}
	if t, ok := c.readTrim(filepath.Join(c.proc, "loadavg")); ok {
		if f := strings.Fields(t); len(f) >= 3 {
			a, ok1 := parseF(f[0])
			b, ok2 := parseF(f[1])
			d, ok3 := parseF(f[2])
			if ok1 && ok2 && ok3 {
				if cpu == nil {
					cpu = &CPUMetrics{PerCore: []float64{}}
				}
				cpu.Load1, cpu.Load5, cpu.Load15 = &a, &b, &d
			}
		}
	}
	if cpu != nil {
		freqs, _ := filepath.Glob(filepath.Join(c.sys, "devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq"))
		var sum float64
		n := 0
		for _, p := range freqs {
			if t, ok := c.readTrim(p); ok {
				if v, ok := parseF(t); ok && v > 0 {
					sum += v
					n++
				}
			}
		}
		if n > 0 {
			cpu.FrequencyMHz = fp(sum / float64(n) / 1000)
		}
		if t, ok := c.readTrim(filepath.Join(c.sys, "devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq")); ok {
			if v, ok := parseF(t); ok && v > 0 {
				cpu.MaxFrequencyMHz = fp(v / 1000)
			}
		}
		s.CPU = cpu
	}

	// Память
	var memTotal uint64
	if text, ok := c.read(filepath.Join(c.proc, "meminfo")); ok {
		m := map[string]uint64{}
		for _, line := range strings.Split(text, "\n") {
			f := strings.Fields(line)
			if len(f) >= 2 {
				if v, ok := parseU(f[1]); ok {
					m[strings.TrimSuffix(f[0], ":")] = v * 1024
				}
			}
		}
		if total, ok := m["MemTotal"]; ok {
			memTotal = total
			cached := m["Cached"] + m["SReclaimable"]
			avail, has := m["MemAvailable"]
			if !has {
				avail = m["MemFree"] + m["Buffers"] + cached
				if avail > total {
					avail = total
				}
			}
			s.Memory = &MemoryMetrics{Total: total, Free: m["MemFree"], Available: avail, Buffers: m["Buffers"],
				Cached: cached, SwapTotal: m["SwapTotal"], SwapFree: m["SwapFree"]}
		}
	}

	// Сеть
	if text, ok := c.read(filepath.Join(c.proc, "net/dev")); ok {
		cur.net = parseNetDev(text)
		names := make([]string, 0, len(cur.net))
		for n := range cur.net {
			if n != "lo" {
				names = append(names, n)
			}
		}
		sort.Strings(names)
		nm := &NetworkMetrics{Interfaces: []InterfaceRate{}}
		errSum, dropSum, haveErr := 0.0, 0.0, false
		for _, n := range names {
			cn := cur.net[n]
			row := InterfaceRate{Name: n, RxBytes: cn.rx, TxBytes: cn.tx, RxErrors: cn.rxErr, TxErrors: cn.txErr,
				RxDropped: cn.rxDrop, TxDropped: cn.txDrop}
			if haveDt {
				if pv, ok := c.prev.net[n]; ok {
					if cn.rx >= pv.rx {
						row.RxRate = fp(float64(cn.rx-pv.rx) / dt)
					}
					if cn.tx >= pv.tx {
						row.TxRate = fp(float64(cn.tx-pv.tx) / dt)
					}
				}
			}
			nm.Interfaces = append(nm.Interfaces, row)
			if !isVirtualIface(n) {
				if pv, ok := c.prev.netOrNil()[n]; ok && haveDt {
					if cn.rxErr+cn.txErr >= pv.rxErr+pv.txErr {
						errSum += float64(cn.rxErr+cn.txErr-pv.rxErr-pv.txErr) / dt
						haveErr = true
					}
					if cn.rxDrop+cn.txDrop >= pv.rxDrop+pv.txDrop {
						dropSum += float64(cn.rxDrop+cn.txDrop-pv.rxDrop-pv.txDrop) / dt
					}
				}
				nm.RxTotal += cn.rx
				nm.TxTotal += cn.tx
				if row.RxRate != nil {
					nm.RxRate = fp(valueOr(nm.RxRate) + *row.RxRate)
				}
				if row.TxRate != nil {
					nm.TxRate = fp(valueOr(nm.TxRate) + *row.TxRate)
				}
			}
		}
		est, lis, okc := 0, 0, false
		for _, f := range []string{"net/tcp", "net/tcp6"} {
			if t, ok := c.read(filepath.Join(c.proc, f)); ok {
				okc = true
				sc := bufio.NewScanner(strings.NewReader(t))
				sc.Buffer(make([]byte, 64*1024), 4*1024*1024)
				first := true
				for sc.Scan() {
					if first {
						first = false
						continue
					}
					if fs := strings.Fields(sc.Text()); len(fs) >= 4 {
						switch fs[3] {
						case "01":
							est++
						case "0A":
							lis++
						}
					}
				}
			}
		}
		if okc {
			nm.EstablishedConnections, nm.ListeningSockets = ip(est), ip(lis)
		}
		s.Network = nm
		if haveErr {
			s.setDerived("net.err", errSum)
			s.setDerived("net.drop", dropSum)
		}
	}

	// Диски
	var disk *DiskMetrics
	if text, ok := c.read(filepath.Join(c.proc, "diskstats")); ok {
		cur.disk = parseDiskstats(text)
	}
	if fsl := c.filesystems(); fsl != nil || cur.disk != nil {
		if fsl == nil {
			fsl = []FilesystemUsage{}
		}
		disk = &DiskMetrics{Filesystems: fsl}
		if haveDt && cur.disk != nil && c.prev.disk != nil {
			p, d := c.prev.disk, cur.disk
			if d.secRead >= p.secRead {
				disk.ReadRate = fp(float64(d.secRead-p.secRead) * 512 / dt)
			}
			if d.secWritten >= p.secWritten {
				disk.WriteRate = fp(float64(d.secWritten-p.secWritten) * 512 / dt)
			}
			if d.reads >= p.reads && d.writes >= p.writes {
				disk.IOPS = fp(float64(d.reads-p.reads+d.writes-p.writes) / dt)
			}
		}
		s.Disk = disk
	}

	s.Temperatures = c.temperatures()
	s.GPUs, s.GPUNote = c.gpus(now)
	s.TopCPU, s.TopMemory = c.processes(dt, cur.up, memTotal, cur.procs)

	c.prev = cur
	return s
}

func (s *Snapshot) setDerived(name string, v float64) {
	if s.derived == nil {
		s.derived = map[string]float64{}
	}
	s.derived[name] = v
}

func (r *rawState) netOrNil() map[string]netCounters {
	if r == nil {
		return nil
	}
	return r.net
}

func valueOr(p *float64) float64 {
	if p == nil {
		return 0
	}
	return *p
}

// ---------- статическая информация ----------

func (c *Collector) SystemInfo() SystemInfo {
	info := SystemInfo{OS: "Linux", Addresses: []string{}, Tools: []string{}, Interfaces: []NetworkInterfaceInfo{}}
	if osn, rel, arch := unameInfo(); osn != "" {
		info.OS = sanitize(osn, 32)
		info.Kernel = sp(sanitize(rel, 64))
		info.Architecture = sp(sanitize(arch, 32))
	}
	if h, err := os.Hostname(); err == nil {
		info.Hostname = sp(sanitize(h, 64))
	}
	if t, ok := c.read(filepath.Join(c.etc, "os-release")); ok {
		rel := map[string]string{}
		for _, line := range strings.Split(t, "\n") {
			if i := strings.Index(line, "="); i > 0 {
				rel[line[:i]] = strings.Trim(strings.TrimSpace(line[i+1:]), `"'`)
			}
		}
		if v := rel["PRETTY_NAME"]; v != "" {
			info.Distribution = sp(sanitize(v, 120))
		} else if v := rel["NAME"]; v != "" {
			info.Distribution = sp(sanitize(v, 120))
		}
	}
	if t, ok := c.read(filepath.Join(c.proc, "cpuinfo")); ok {
		procs, cores := 0, 0
		phys := map[string]bool{}
		for _, line := range strings.Split(t, "\n") {
			i := strings.Index(line, ":")
			if i < 0 {
				continue
			}
			k, v := strings.TrimSpace(line[:i]), strings.TrimSpace(line[i+1:])
			switch k {
			case "processor":
				procs++
			case "model name", "Model", "Hardware":
				if info.CPUModel == nil {
					info.CPUModel = sp(sanitize(v, 120))
				}
			case "physical id":
				phys[v] = true
			case "cpu cores":
				if n, err := strconv.Atoi(v); err == nil {
					cores = n
				}
			}
		}
		if procs > 0 {
			info.LogicalCPUs = ip(procs)
		}
		if cores > 0 {
			n := len(phys)
			if n == 0 {
				n = 1
			}
			info.PhysicalCores = ip(cores * n)
		}
	}
	if _, err := os.Stat("/run/systemd/system"); err == nil {
		info.HasSystemd = true
	}
	root := os.Getuid() == 0
	info.IsRoot = &root
	for _, t := range []string{"tmux", "docker", "nvidia-smi", "sensors", "journalctl", "systemctl"} {
		if _, err := exec.LookPath(t); err == nil {
			info.Tools = append(info.Tools, t)
		}
	}
	addrs := map[string][]string{}
	var all []string
	if ifs, err := net.Interfaces(); err == nil {
		for _, ifc := range ifs {
			if ifc.Flags&net.FlagLoopback != 0 {
				continue
			}
			as, _ := ifc.Addrs()
			for _, a := range as {
				ipn, _, err := net.ParseCIDR(a.String())
				if err != nil || ipn.IsLinkLocalUnicast() || ipn.IsLoopback() {
					continue
				}
				addrs[ifc.Name] = append(addrs[ifc.Name], ipn.String())
				all = append(all, ipn.String())
			}
		}
	}
	sort.SliceStable(all, func(i, j int) bool { return !strings.Contains(all[i], ":") && strings.Contains(all[j], ":") })
	info.Addresses = all
	dirs, _ := filepath.Glob(filepath.Join(c.sys, "class/net/*"))
	sort.Strings(dirs)
	for _, d := range dirs {
		n := NetworkInterfaceInfo{Name: sanitize(filepath.Base(d), 32), Addresses: addrs[filepath.Base(d)]}
		if n.Addresses == nil {
			n.Addresses = []string{}
		}
		if v, ok := c.readTrim(filepath.Join(d, "operstate")); ok && v != "" {
			n.State = sp(sanitize(v, 16))
		}
		if v, ok := c.readTrim(filepath.Join(d, "address")); ok && v != "" {
			n.MAC = sp(sanitize(v, 32))
		}
		if v, ok := c.readTrim(filepath.Join(d, "speed")); ok {
			if sp2, err := strconv.Atoi(v); err == nil && sp2 > 0 {
				n.SpeedMbps = ip(sp2)
			}
		}
		if v, ok := c.readTrim(filepath.Join(d, "mtu")); ok {
			if m, err := strconv.Atoi(v); err == nil {
				n.MTU = ip(m)
			}
		}
		info.Interfaces = append(info.Interfaces, n)
	}
	return info
}

// ---------- плоский вид для хранения ----------

type Point struct {
	Name  string
	Label string
	Value float64
}

// Flatten превращает снимок в набор числовых рядов для SQLite.
func Flatten(s *Snapshot) []Point {
	var p []Point
	add := func(name, label string, v *float64) {
		if v != nil && !math.IsNaN(*v) && !math.IsInf(*v, 0) {
			p = append(p, Point{name, label, *v})
		}
	}
	addf := func(name, label string, v float64) { add(name, label, &v) }
	if c := s.CPU; c != nil {
		add("cpu.usage", "", c.Usage)
		add("cpu.user", "", c.User)
		add("cpu.system", "", c.System)
		add("cpu.iowait", "", c.IOWait)
		add("cpu.steal", "", c.Steal)
		add("cpu.idle", "", c.Idle)
		for i, v := range c.PerCore {
			addf("cpu.core", strconv.Itoa(i), v)
		}
		add("load.1", "", c.Load1)
		add("load.5", "", c.Load5)
		add("load.15", "", c.Load15)
		add("cpu.freq", "", c.FrequencyMHz)
	}
	if m := s.Memory; m != nil && m.Total > 0 {
		used := m.Total - minU(m.Available, m.Total)
		addf("mem.used", "", float64(used))
		addf("mem.usedPct", "", float64(used)/float64(m.Total)*100)
		addf("mem.available", "", float64(m.Available))
		addf("mem.free", "", float64(m.Free))
		addf("mem.buffers", "", float64(m.Buffers))
		addf("mem.cached", "", float64(m.Cached))
		addf("swap.used", "", float64(m.SwapTotal-minU(m.SwapFree, m.SwapTotal)))
	}
	if n := s.Network; n != nil {
		add("net.rx", "", n.RxRate)
		add("net.tx", "", n.TxRate)
		for _, i := range n.Interfaces {
			add("net.if.rx", i.Name, i.RxRate)
			add("net.if.tx", i.Name, i.TxRate)
		}
		if n.EstablishedConnections != nil {
			addf("net.conn", "", float64(*n.EstablishedConnections))
		}
	}
	if d := s.Disk; d != nil {
		add("disk.read", "", d.ReadRate)
		add("disk.write", "", d.WriteRate)
		add("disk.iops", "", d.IOPS)
		for _, f := range d.Filesystems {
			if f.TotalBytes > 0 {
				addf("fs.usedPct", f.MountPoint, float64(f.UsedBytes)/float64(f.TotalBytes)*100)
			}
		}
	}
	if s.GPUs != nil {
		for _, g := range *s.GPUs {
			l := strconv.Itoa(g.Index)
			add("gpu.util", l, g.Utilization)
			if g.VRAMUsed != nil {
				addf("gpu.vramUsed", l, float64(*g.VRAMUsed))
			}
			if g.VRAMUsed != nil && g.VRAMTotal != nil && *g.VRAMTotal > 0 {
				addf("gpu.vramPct", l, float64(*g.VRAMUsed)/float64(*g.VRAMTotal)*100)
			}
			add("gpu.clock", l, g.ClockMHz)
			add("gpu.temp", l, g.Temperature)
			add("gpu.power", l, g.PowerWatts)
		}
	}
	for _, k := range []string{"net.err", "net.drop"} {
		if v, ok := s.derived[k]; ok {
			addf(k, "", v)
		}
	}
	if s.Temperatures != nil {
		cpuMax, gpuMax := math.Inf(-1), math.Inf(-1)
		for _, t := range *s.Temperatures {
			addf("temp.sensor", t.Label, t.Celsius)
			switch t.Group {
			case "cpu":
				cpuMax = math.Max(cpuMax, t.Celsius)
			case "gpu":
				gpuMax = math.Max(gpuMax, t.Celsius)
			}
		}
		if !math.IsInf(cpuMax, -1) {
			addf("temp.cpu", "", cpuMax)
		}
		if !math.IsInf(gpuMax, -1) {
			addf("temp.gpu", "", gpuMax)
		}
	}
	return p
}

func minU(a, b uint64) uint64 {
	if a < b {
		return a
	}
	return b
}
