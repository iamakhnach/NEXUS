package main

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"strings"
	"sync"
	"testing"
	"time"
)

type client struct {
	t      *testing.T
	in     *io.PipeWriter
	lines  chan map[string]any
	done   chan int
	nextID int
}

func startServe(t *testing.T) *client {
	t.Helper()
	t.Setenv("NEXUS_AGENT_HOME", t.TempDir())
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	c := &client{t: t, in: inW, lines: make(chan map[string]any, 256), done: make(chan int, 1)}
	go func() { c.done <- runServe(inR, outW); outW.Close() }()
	go func() {
		sc := bufio.NewScanner(outR)
		sc.Buffer(make([]byte, 1<<20), 16<<20)
		for sc.Scan() {
			var m map[string]any
			if err := json.Unmarshal(sc.Bytes(), &m); err != nil {
				t.Errorf("агент вывел не JSON: %q", sc.Text())
				continue
			}
			c.lines <- m
		}
		close(c.lines)
	}()
	t.Cleanup(func() { inW.Close() })
	return c
}

func (c *client) next(timeout time.Duration) map[string]any {
	select {
	case m, ok := <-c.lines:
		if !ok {
			c.t.Fatal("поток агента закрыт")
		}
		return m
	case <-time.After(timeout):
		c.t.Fatal("нет ответа агента")
	}
	return nil
}

// call отправляет запрос и возвращает ответ, собирая события по пути.
func (c *client) call(method string, params any) (resp map[string]any, events []map[string]any) {
	c.nextID++
	id := c.nextID
	b, _ := json.Marshal(map[string]any{"id": id, "method": method, "params": params})
	c.in.Write(append(b, '\n'))
	for {
		m := c.next(5 * time.Second)
		if m["event"] != nil {
			events = append(events, m)
			continue
		}
		if m["id"] != nil && int(m["id"].(float64)) == id {
			return m, events
		}
	}
}

func (c *client) result(method string, params any) map[string]any {
	r, _ := c.call(method, params)
	if r["error"] != nil {
		c.t.Fatalf("%s: %v", method, r["error"])
	}
	res, _ := r["result"].(map[string]any)
	return res
}

func errCode(r map[string]any) string {
	if e, ok := r["error"].(map[string]any); ok {
		return e["code"].(string)
	}
	return ""
}

func TestServeProtocol(t *testing.T) {
	c := startServe(t)
	hello := c.next(5 * time.Second)
	hd := hello["data"].(map[string]any)
	if hello["event"] != "hello" || hd["protocol"].(float64) != protocolVersion || len(hd["serverId"].(string)) != 36 {
		t.Fatalf("hello: %v", hello)
	}

	if r := c.result("ping", nil); r["ts"] == nil {
		t.Errorf("ping")
	}
	st := c.result("status", nil)
	daemon := st["daemon"].(map[string]any)
	if daemon["running"] != false || st["db"].(map[string]any)["schemaVersion"].(float64) != 1 {
		t.Errorf("status: %v", st)
	}
	if r, _ := c.call("nope", nil); errCode(r) != "unknown_method" {
		t.Errorf("неизвестный метод: %v", r)
	}
	if r, _ := c.call("config.set", map[string]any{"intervalSec": 0}); errCode(r) != "invalid_params" {
		t.Errorf("недопустимая конфигурация должна отклоняться: %v", r)
	}
	cfg := c.result("config.set", Config{IntervalSec: 5, RetentionDays: 10, RawRetentionHours: 2, MaxDBMB: 64})
	if cfg["intervalSec"].(float64) != 5 || c.result("config.get", nil)["maxDbMb"].(float64) != 64 {
		t.Errorf("config: %v", cfg)
	}
	if r, _ := c.call("history", map[string]any{"fromMs": 1}); errCode(r) != "invalid_params" {
		t.Errorf("history без metric: %v", r)
	}

	// Битый ввод не ломает сессию.
	c.in.Write([]byte("это не json\n"))
	if m := c.next(5 * time.Second); errCode(m) != "bad_request" {
		t.Errorf("битая строка: %v", m)
	}
	c.in.Write([]byte(strings.Repeat("x", 2<<20) + "\n"))
	if m := c.next(5 * time.Second); errCode(m) != "bad_request" {
		t.Errorf("слишком длинная строка: %v", m)
	}
	if r := c.result("ping", nil); r["ts"] == nil {
		t.Errorf("после мусора сессия должна работать")
	}

	// snapshot до первого замера — понятная ошибка.
	if r, _ := c.call("snapshot", nil); errCode(r) != "not_ready" {
		t.Errorf("snapshot: %v", r)
	}
	// Подготовим данные напрямую в той же базе.
	st2, err := OpenStore(dbPath())
	if err != nil {
		t.Fatal(err)
	}
	defer st2.Close()
	now := time.Now()
	for i := 0; i < 20; i++ {
		ts := now.Add(-time.Duration(20-i) * 2 * time.Second).UnixMilli()
		st2.Insert(ts, []Point{{"cpu.usage", "", float64(i)}}, []byte(`{"timestamp":"2026-01-01T00:00:00Z","cpu":{"usage":12.5,"perCore":[]}}`))
	}
	snap := c.result("snapshot", nil)
	if snap["snapshot"].(map[string]any)["cpu"].(map[string]any)["usage"].(float64) != 12.5 {
		t.Errorf("snapshot: %v", snap)
	}
	ms := c.result("history", map[string]any{"metric": "cpu.usage", "fromMs": now.Add(-time.Minute).UnixMilli(), "toMs": now.UnixMilli() + 1000, "maxPoints": 100})
	var total float64
	for _, p := range ms["points"].([]any) {
		total += p.(map[string]any)["n"].(float64)
	}
	// Интервал в конфигурации 5 с, поэтому корзины не мельче 5 с; все 20 замеров учтены.
	if ms["tier"] != "raw" || total != 20 || ms["bucketMs"].(float64) < 5000 {
		t.Errorf("history: %v", ms)
	}
	b := c.result("history.batch", map[string]any{"tier": "raw", "limit": 8})
	if len(b["rows"].([]any)) != 8 || b["done"] != false || len(b["metrics"].(map[string]any)) != 1 {
		t.Errorf("batch: %v", b)
	}
	// Экспорт: события-порции + итог.
	r, ev := c.call("export", map[string]any{"format": "csv", "metric": "cpu.usage", "fromMs": now.Add(-time.Minute).UnixMilli(), "toMs": now.UnixMilli() + 1000})
	if r["error"] != nil || len(ev) < 1 || ev[0]["event"] != "export.chunk" || !strings.HasPrefix(ev[0]["data"].(map[string]any)["data"].(string), "time_utc") {
		t.Errorf("export: %v %v", r, ev)
	}

	// Подписка: событие с новым снимком, затем отписка.
	if r := c.result("subscribe", map[string]any{"intervalMs": 200}); r["subscribed"] != true {
		t.Errorf("subscribe")
	}
	got := false
	deadline := time.After(3 * time.Second)
	for !got {
		select {
		case m := <-c.lines:
			if m["event"] == "sample" {
				got = true
			}
		case <-deadline:
			t.Fatal("нет события sample")
		}
	}
	st2.Insert(time.Now().UnixMilli(), nil, []byte(`{"timestamp":"2026-01-01T00:00:05Z","cpu":{"usage":99,"perCore":[]}}`))
	fresh := false
	deadline = time.After(3 * time.Second)
	for !fresh {
		select {
		case m := <-c.lines:
			if m["event"] == "sample" && m["data"].(map[string]any)["snapshot"].(map[string]any)["cpu"].(map[string]any)["usage"].(float64) == 99 {
				fresh = true
			}
		case <-deadline:
			t.Fatal("новый снимок не доставлен")
		}
	}
	c.result("unsubscribe", nil)

	// Закрытие stdin (обрыв SSH) завершает агента.
	c.in.Close()
	select {
	case code := <-c.done:
		if code != 0 {
			t.Errorf("код выхода %d", code)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("агент не завершился после закрытия stdin")
	}
}

func TestServeConcurrentRequests(t *testing.T) {
	c := startServe(t)
	c.next(5 * time.Second)
	var wg sync.WaitGroup
	for i := 1; i <= 40; i++ {
		b, _ := json.Marshal(map[string]any{"id": i, "method": "ping"})
		c.in.Write(append(b, '\n'))
	}
	got := map[int]bool{}
	deadline := time.After(5 * time.Second)
	for len(got) < 40 {
		select {
		case m := <-c.lines:
			if m["id"] != nil {
				got[int(m["id"].(float64))] = true
			}
		case <-deadline:
			t.Fatalf("получено %d ответов из 40", len(got))
		}
	}
	wg.Wait()
}

func TestDaemonLoopWritesAndLocks(t *testing.T) {
	home := t.TempDir()
	fx := t.TempDir()
	writeFixture(t, fx, 0)
	t.Setenv("NEXUS_AGENT_HOME", home)
	t.Setenv("NEXUS_PROC", fx+"/proc")
	t.Setenv("NEXUS_SYS", fx+"/sys")
	t.Setenv("NEXUS_ETC", fx+"/etc")

	if daemonRunning() {
		t.Fatal("демон не должен считаться запущенным")
	}
	store, err := OpenStore(dbPath())
	if err != nil {
		t.Fatal(err)
	}
	lock, err := tryLock()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := tryLock(); err == nil {
		t.Fatal("вторая блокировка должна не получиться (только один демон)")
	}
	if !daemonRunning() {
		t.Fatal("при занятой блокировке демон считается запущенным")
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan int)
	go func() { done <- collectLoop(ctx, store) }()
	time.Sleep(3500 * time.Millisecond)
	writeFixture(t, fx, 1)
	time.Sleep(2200 * time.Millisecond)
	cancel()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("демон не завершился по сигналу")
	}
	lock.Close()
	if daemonRunning() {
		t.Fatal("после выхода блокировка снята")
	}
	st := store.Stats()
	if st.RawRows < 20 {
		t.Errorf("за ~6 с при интервале 2 с ожидали ≥3 замера с рядами: %+v", st)
	}
	_, js, ok := store.Latest()
	var snap map[string]any
	if !ok || json.Unmarshal([]byte(js), &snap) != nil || snap["cpu"] == nil {
		t.Errorf("последний снимок: %v", js)
	}
	cpu := snap["cpu"].(map[string]any)
	if cpu["usage"] == nil {
		t.Errorf("после второго замера загрузка CPU должна быть: %v", cpu)
	}
	store.Close()
}
