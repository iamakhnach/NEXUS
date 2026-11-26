package main

import (
	"encoding/json"
	"math"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"
)

func near(a *float64, b, eps float64) bool { return a != nil && math.Abs(*a-b) <= eps }

func newFixtureCollector(t *testing.T) (*Collector, string) {
	dir := t.TempDir()
	writeFixture(t, dir, 0)
	c := NewCollector()
	c.proc, c.sys, c.etc = dir+"/proc", dir+"/sys", dir+"/etc"
	return c, dir
}

func TestCollectorRates(t *testing.T) {
	c, dir := newFixtureCollector(t)
	t0 := time.Unix(1_700_000_000, 0)
	first := c.Sample(t0)
	if first.CPU == nil || first.CPU.Usage != nil {
		t.Fatalf("первый замер: загрузки CPU быть не должно")
	}
	if first.Network.RxRate != nil || first.Disk.ReadRate != nil {
		t.Fatalf("первый замер: скоростей быть не должно")
	}
	writeFixture(t, dir, 1)
	s := c.Sample(t0.Add(2 * time.Second))

	if !near(s.CPU.Usage, 37.5, 0.01) || !near(s.CPU.User, 25, 0.01) || !near(s.CPU.System, 12.5, 0.01) ||
		!near(s.CPU.IOWait, 2.5, 0.01) || !near(s.CPU.Idle, 60, 0.01) {
		t.Errorf("CPU: %+v", s.CPU)
	}
	if len(s.CPU.PerCore) != 2 || math.Abs(s.CPU.PerCore[0]-50) > 0.01 || math.Abs(s.CPU.PerCore[1]-25) > 0.01 {
		t.Errorf("по ядрам: %v", s.CPU.PerCore)
	}
	if !near(s.CPU.Load1, 0.52, 1e-9) || !near(s.CPU.FrequencyMHz, 3500, 1e-6) || !near(s.CPU.MaxFrequencyMHz, 4200, 1e-6) {
		t.Errorf("load/freq: %+v", s.CPU)
	}
	m := s.Memory
	if m.Total != 16384000*1024 || m.Available != 8192000*1024 || m.Cached != (4096000+256000)*1024 {
		t.Errorf("память: %+v", m)
	}
	n := s.Network
	if !near(n.RxRate, 1_000_000, 1) || !near(n.TxRate, 500_000, 1) || n.RxTotal != 3_000_000 {
		t.Errorf("сеть: rx=%v tx=%v total=%d (docker0 и lo не входят в сумму)", n.RxRate, n.TxRate, n.RxTotal)
	}
	if len(n.Interfaces) != 2 || n.Interfaces[0].Name != "docker0" || n.Interfaces[1].RxErrors != 1 {
		t.Errorf("интерфейсы: %+v", n.Interfaces)
	}
	if n.EstablishedConnections == nil || *n.EstablishedConnections != 2 || *n.ListeningSockets != 2 {
		t.Errorf("соединения")
	}
	d := s.Disk
	if !near(d.ReadRate, 3_072_000, 1) || !near(d.WriteRate, 3_072_000, 1) || !near(d.IOPS, 250, 0.01) {
		t.Errorf("диски: %+v %+v %+v (разделы и loop не считаются)", d.ReadRate, d.WriteRate, d.IOPS)
	}
	if len(d.Filesystems) != 1 || d.Filesystems[0].MountPoint != "/" || d.Filesystems[0].TotalBytes == 0 {
		t.Errorf("ФС (tmpfs и несуществующие точки пропускаются): %+v", d.Filesystems)
	}
	temps := *s.Temperatures
	hasWeird := false
	maxCPU := 0.0
	for _, x := range temps {
		if x.Label == "weird" {
			hasWeird = true
		}
		if x.Group == "cpu" {
			maxCPU = math.Max(maxCPU, x.Celsius)
		}
	}
	if hasWeird || maxCPU != 57 {
		t.Errorf("температуры: нереальные значения отбрасываются, CPU=57, получено %v / %+v", maxCPU, temps)
	}
	if s.GPUs == nil || len(*s.GPUs) != 0 {
		t.Errorf("GPU: ожидали пустой список «нет видеокарт»")
	}

	// Процессы: мгновенная загрузка по тикам.
	if s.TopCPU == nil || len(*s.TopCPU) != 3 {
		t.Fatalf("процессы: %+v", s.TopCPU)
	}
	top := (*s.TopCPU)[0]
	if top.Command != "nginx" || math.Abs(top.CPU-30) > 0.01 || top.User != strconv.Itoa(os.Getuid()) {
		t.Errorf("nginx: %+v (пользователя в passwd нет — показывается uid)", top)
	}
	if (*s.TopMemory)[0].Command != "post gres (x)" {
		t.Errorf("имя со скобками и пробелами: %+v", (*s.TopMemory)[0])
	}
	if top.ElapsedSeconds == nil || *top.ElapsedSeconds != 1002-500 {
		t.Errorf("время жизни: %v", top.ElapsedSeconds)
	}
}

func TestSnapshotJSONShape(t *testing.T) {
	c, _ := newFixtureCollector(t)
	s := c.Sample(time.Now())
	b, err := json.Marshal(s)
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	json.Unmarshal(b, &m)
	cpu := m["cpu"].(map[string]any)
	if _, has := cpu["usage"]; has {
		t.Errorf("«usage» не должен присутствовать без двух замеров (nil, а не 0)")
	}
	if _, ok := cpu["perCore"].([]any); !ok {
		t.Errorf("perCore всегда массив")
	}
	if g, ok := m["gpus"].([]any); !ok || len(g) != 0 {
		t.Errorf("gpus: пустой массив означает «видеокарт нет»")
	}
	if _, err := time.Parse(time.RFC3339, m["timestamp"].(string)); err != nil || strings.Contains(m["timestamp"].(string), ".") {
		t.Errorf("timestamp без долей секунды (формат .iso8601 приложения): %v", m["timestamp"])
	}
}

func TestSystemInfo(t *testing.T) {
	c, _ := newFixtureCollector(t)
	info := c.SystemInfo()
	if info.Distribution == nil || *info.Distribution != "Debian GNU/Linux 12 (bookworm)" {
		t.Errorf("дистрибутив: %v", info.Distribution)
	}
	if info.CPUModel == nil || *info.CPUModel != "Test CPU @ 3.2GHz" || *info.LogicalCPUs != 8 || *info.PhysicalCores != 4 {
		t.Errorf("процессор: %+v", info)
	}
	if len(info.Interfaces) != 1 || info.Interfaces[0].Name != "eth0" || *info.Interfaces[0].SpeedMbps != 1000 {
		t.Errorf("интерфейсы: %+v", info.Interfaces)
	}
	b, _ := json.Marshal(info)
	if !strings.Contains(string(b), `"addresses":[`) || !strings.Contains(string(b), `"tools":[`) {
		t.Errorf("обязательные массивы должны быть в JSON: %s", b)
	}
}

func TestFlatten(t *testing.T) {
	c, dir := newFixtureCollector(t)
	t0 := time.Unix(1_700_000_000, 0)
	c.Sample(t0)
	writeFixture(t, dir, 1)
	pts := Flatten(c.Sample(t0.Add(2 * time.Second)))
	got := map[string]float64{}
	for _, p := range pts {
		got[p.Name+"|"+p.Label] = p.Value
	}
	for k, want := range map[string]float64{"cpu.usage|": 37.5, "cpu.core|1": 25, "mem.usedPct|": 50, "net.rx|": 1_000_000,
		"disk.iops|": 250, "temp.cpu|": 57, "cpu.idle|": 60, "mem.buffers|": 512000 * 1024, "mem.cached|": 4352000 * 1024, "mem.free|": 2048000 * 1024, "net.err|": 0, "net.drop|": 0, "net.if.rx|eth0": 1_000_000, "net.conn|": 2} {
		if math.Abs(got[k]-want) > 0.01 {
			t.Errorf("%s = %v, ожидали %v", k, got[k], want)
		}
	}
	for _, p := range pts {
		if math.IsNaN(p.Value) || math.IsInf(p.Value, 0) {
			t.Errorf("недопустимое значение в %s", p.Name)
		}
	}
}

// Враждебные и битые файлы /proc не должны ронять агента.
func TestCollectorSurvivesGarbage(t *testing.T) {
	c, dir := newFixtureCollector(t)
	for _, f := range []string{"proc/stat", "proc/meminfo", "proc/net/dev", "proc/diskstats", "proc/loadavg", "proc/uptime", "proc/mounts", "proc/cpuinfo"} {
		os.WriteFile(dir+"/"+f, []byte("\x00\xff\xfe garbage 99999999999999999999999 -5 nan inf\n(((\n"), 0o644)
	}
	os.WriteFile(dir+"/proc/100/stat", []byte("1 (x"), 0o644)
	os.WriteFile(dir+"/proc/200/stat", []byte(") ) )"), 0o644)
	t0 := time.Now()
	c.Sample(t0)
	s := c.Sample(t0.Add(time.Second))
	if _, err := json.Marshal(s); err != nil {
		t.Fatal(err)
	}
	_ = Flatten(s)
	_ = c.SystemInfo()
}

func TestSanitizeAndParsers(t *testing.T) {
	if got := sanitize("a\x1b[2Jb‮c\n", 50); got != "a[2Jbc" {
		t.Errorf("sanitize: %q", got)
	}
	if got := sanitize(strings.Repeat("я", 500), 40); len([]rune(got)) != 40 {
		t.Errorf("длина")
	}
	g := parseNvidia("0, RTX, 40, 2048, 24576, 61, 120.50, 350.00, 1695, 9751\n1, T4, 0, 0, 15360, [N/A], [Not Supported], 70.00, 585, 5001\nмусор\n")
	if len(g) != 2 || g[1].Temperature != nil || g[1].PowerWatts != nil || g[1].Utilization == nil || *g[1].Utilization != 0 {
		t.Errorf("nvidia: %+v", g)
	}
	if g[0].VRAMTotal == nil || *g[0].VRAMTotal != 24576*1048576 {
		t.Errorf("VRAM")
	}
	if len(parseNvidia("0, X, -5, 1e300, nan, 1, 1, 1, 1, 1")) != 1 {
		t.Errorf("строка с мусорными числами разбирается, значения отбрасываются")
	}
}

func TestParseNvidiaQ(t *testing.T) {
	text := "GPU 00000000:01:00.0\n    Utilization\n        Gpu                               : 37 %\n        Memory                            : 12 %\n"
	v := parseNvidiaQ(text)
	if v == nil || *v != 37 {
		t.Fatalf("загрузка не разобрана: %v", v)
	}
	if parseNvidiaQ("        Gpu : N/A\n") != nil || parseNvidiaQ("мусор") != nil || parseNvidiaQ("Gpu : 150 %") != nil {
		t.Fatal("некорректные значения должны давать nil")
	}
}
