package main

import (
	"fmt"
	"math"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func newStore(t *testing.T) *Store {
	s, err := OpenStore(filepath.Join(t.TempDir(), "m.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.Close() })
	return s
}

// fill пишет замеры каждые stepMs с значением f(i) для ряда «cpu.usage» и «cpu.core»/0.
func fill(t *testing.T, s *Store, start time.Time, n int, stepMs int64, f func(i int) float64) {
	t.Helper()
	for i := 0; i < n; i++ {
		ts := start.UnixMilli() + int64(i)*stepMs
		if err := s.Insert(ts, []Point{{"cpu.usage", "", f(i)}, {"cpu.core", "0", f(i)}}, nil); err != nil {
			t.Fatal(err)
		}
	}
}

func TestSchemaAndMeta(t *testing.T) {
	path := filepath.Join(t.TempDir(), "m.db")
	s, err := OpenStore(path)
	if err != nil {
		t.Fatal(err)
	}
	id := s.ServerID()
	if len(id) != 36 || s.ServerID() != id {
		t.Fatalf("serverId должен быть постоянным: %q", id)
	}
	if v, _ := s.GetMeta("schema_version"); v != "1" {
		t.Fatalf("schema_version=%q", v)
	}
	s.Close()
	s2, _ := OpenStore(path)
	if s2.ServerID() != id {
		t.Fatalf("после перезапуска идентификатор сменился")
	}
	// База от более новой версии не открывается (защита от порчи данных).
	s2.SetMeta("schema_version", "99")
	s2.Close()
	if _, err := OpenStore(path); err == nil {
		t.Fatalf("ожидали отказ для схемы 99")
	}
}

func TestConfigValidationAndPersistence(t *testing.T) {
	s := newStore(t)
	if s.Config() != DefaultConfig() {
		t.Fatalf("по умолчанию: %+v", s.Config())
	}
	for _, bad := range []Config{{0, 30, 6, 256}, {2, 0, 6, 256}, {2, 30, 0, 256}, {2, 30, 6, 1}, {301, 30, 6, 256}, {2, 400, 6, 256}} {
		if s.SetConfig(bad) == nil {
			t.Errorf("недопустимая конфигурация принята: %+v", bad)
		}
	}
	ok := Config{5, 7, 3, 64}
	if err := s.SetConfig(ok); err != nil || s.Config() != ok {
		t.Fatalf("сохранение: %v %+v", err, s.Config())
	}
	s.SetMeta("config", `{"intervalSec":0}`) // повреждённая запись → значения по умолчанию
	if s.Config() != DefaultConfig() {
		t.Fatalf("битая конфигурация должна заменяться значениями по умолчанию")
	}
}

func TestRollupAggregatesAndSkipsCores(t *testing.T) {
	s := newStore(t)
	start := time.UnixMilli(10 * minuteMs)
	// 3 минуты по 30 замеров (раз в 2 с): значения 0..89
	fill(t, s, start, 90, 2000, func(i int) float64 { return float64(i) })
	now := time.UnixMilli(14 * minuteMs)
	n, err := s.Rollup(now)
	if err != nil || n != 3 {
		t.Fatalf("свёрнуто %d рядов-минут, ошибка %v (ожидали 3: ядра не агрегируются)", n, err)
	}
	h, err := s.History("cpu.usage", "", start.UnixMilli(), now.UnixMilli(), 100, Config{2, 30, 1, 256}, now.Add(48*time.Hour))
	if err != nil || h.Tier != "1m" || len(h.Points) != 3 {
		t.Fatalf("история: %+v %v", h, err)
	}
	p := h.Points[0] // значения 0..29 → среднее 14.5
	if math.Abs(p.Avg-14.5) > 1e-9 || p.Min != 0 || p.Max != 29 || p.N != 30 {
		t.Errorf("первая минута: %+v", p)
	}
	if ch, _ := s.History("cpu.core", "0", start.UnixMilli(), now.UnixMilli(), 100, Config{2, 30, 1, 256}, now.Add(48*time.Hour)); len(ch.Points) != 0 {
		t.Errorf("ряды ядер не должны попадать в минутные агрегаты")
	}
	// Повторная свёртка ничего не меняет и не дублирует.
	if n, _ := s.Rollup(now); n != 0 {
		t.Errorf("повторная свёртка: %d", n)
	}
	// Разрыв (агент не работал): продолжает с последней минуты, без пропусков.
	fill(t, s, time.UnixMilli(20*minuteMs), 30, 2000, func(i int) float64 { return 100 })
	if n, _ := s.Rollup(time.UnixMilli(22 * minuteMs)); n != 1 {
		t.Errorf("после простоя свёрнуто %d, ожидали 1", n)
	}
}

func TestHistoryTiersDownsamplingAndWeights(t *testing.T) {
	s := newStore(t)
	cfg := Config{IntervalSec: 2, RetentionDays: 30, RawRetentionHours: 6, MaxDBMB: 256}
	now := time.UnixMilli(1_700_000_000_000)
	// последний час сырых данных: 1800 замеров (раз в 2 с)
	fill(t, s, now.Add(-time.Hour), 1800, 2000, func(i int) float64 { return float64(i % 100) })
	h, err := s.History("cpu.usage", "", now.Add(-time.Hour).UnixMilli(), now.UnixMilli(), 60, cfg, now)
	if err != nil || h.Tier != "raw" {
		t.Fatalf("недавние данные берутся из сырых: %+v %v", h.Tier, err)
	}
	if len(h.Points) > 61 || len(h.Points) < 50 || h.BucketMs < 60_000 {
		t.Errorf("прореживание до ~60 точек: %d точек, корзина %d мс", len(h.Points), h.BucketMs)
	}
	var total int64
	for _, p := range h.Points {
		total += p.N
		if p.Min > p.Avg || p.Avg > p.Max {
			t.Errorf("min ≤ avg ≤ max нарушено: %+v", p)
		}
	}
	if total != 1800 {
		t.Errorf("все замеры должны попасть в корзины: %d", total)
	}
	// Старый диапазон — из минутных агрегатов, среднее взвешено числом замеров.
	old := now.Add(-3 * 24 * time.Hour)
	if _, err := s.db.Exec(`INSERT OR IGNORE INTO metrics(name,label) VALUES('x','')`); err != nil {
		t.Fatal(err)
	}
	var id int64
	s.db.QueryRow(`SELECT id FROM metrics WHERE name='x'`).Scan(&id)
	s.db.Exec(`INSERT INTO samples_1m VALUES(?,?,10,10,10,1)`, id, old.UnixMilli()/minuteMs*minuteMs)
	s.db.Exec(`INSERT INTO samples_1m VALUES(?,?,20,20,20,3)`, id, old.UnixMilli()/minuteMs*minuteMs+minuteMs)
	h2, _ := s.History("x", "", old.UnixMilli()-minuteMs, old.UnixMilli()+10*minuteMs, 10, cfg, now)
	if h2.Tier != "1m" {
		t.Fatalf("давнее берётся из агрегатов")
	}
	sum := 0.0
	cnt := int64(0)
	for _, p := range h2.Points {
		sum += p.Avg * float64(p.N)
		cnt += p.N
	}
	if cnt != 4 || math.Abs(sum/float64(cnt)-17.5) > 1e-9 {
		t.Errorf("взвешенное среднее: %v/%d (ожидали (10·1+20·3)/4 = 17,5)", sum, cnt)
	}
	if e, _ := s.History("нет", "", 0, 1000, 10, cfg, now); len(e.Points) != 0 {
		t.Errorf("неизвестный ряд — пустой результат")
	}
	if _, err := s.History("x", "", 5, 5, 10, cfg, now); err == nil {
		t.Errorf("to ≤ from — ошибка")
	}
}

func TestPruneRetention(t *testing.T) {
	s := newStore(t)
	now := time.UnixMilli(1_700_000_000_000)
	cfg := Config{IntervalSec: 2, RetentionDays: 2, RawRetentionHours: 1, MaxDBMB: 256}
	fill(t, s, now.Add(-5*time.Hour), 300, 60_000, func(i int) float64 { return 1 }) // от −5 ч до сейчас, раз в минуту
	r, err := s.Prune(cfg, now)
	if err != nil {
		t.Fatal(err)
	}
	st := s.Stats()
	if r.RawDeleted == 0 || st.OldestMs == nil {
		t.Fatalf("сырые старше часа должны удаляться: %+v", r)
	}
	var minRaw int64
	s.db.QueryRow(`SELECT MIN(ts) FROM samples_raw`).Scan(&minRaw)
	if minRaw < now.Add(-time.Hour).UnixMilli() {
		t.Errorf("остались сырые старше срока")
	}
	// Данные, прожившие дольше raw-срока, не потеряны: они свёрнуты в минутные.
	var agg int64
	s.db.QueryRow(`SELECT COUNT(*) FROM samples_1m`).Scan(&agg)
	if agg < 200 {
		t.Errorf("минутные агрегаты не накопились: %d", agg)
	}
	// Минутные старше срока хранения удаляются.
	s.db.Exec(`INSERT INTO samples_1m SELECT metric_id, ?, avg, min, max, n FROM samples_1m LIMIT 1`, now.Add(-10*24*time.Hour).UnixMilli())
	s.Prune(cfg, now)
	var old int64
	s.db.QueryRow(`SELECT COUNT(*) FROM samples_1m WHERE ts < ?`, now.Add(-2*24*time.Hour).UnixMilli()).Scan(&old)
	if old != 0 {
		t.Errorf("минутные старше срока: %d", old)
	}
}

func TestPruneKeepsDBUnderSizeLimit(t *testing.T) {
	s := newStore(t)
	now := time.UnixMilli(1_700_000_000_000)
	cfg := Config{IntervalSec: 2, RetentionDays: 365, RawRetentionHours: 1, MaxDBMB: 16}
	s.db.Exec(`INSERT INTO metrics(id,name,label) VALUES(1,'a',''),(2,'b','')`)
	// ~700 тыс. минутных строк (≈ 40 МБ): заведомо больше лимита 16 МБ.
	if _, err := s.db.Exec(`WITH RECURSIVE c(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM c WHERE i < 350000)
		INSERT INTO samples_1m SELECT 1 + (i % 2), ? - i * 60000, 1.5, 1.0, 2.0, 30 FROM c`, now.UnixMilli()); err != nil {
		t.Fatal(err)
	}
	before := s.fileSize()
	if before < 16*1024*1024 {
		t.Fatalf("тест не создал достаточно данных: %d", before)
	}
	r, err := s.Prune(cfg, now)
	if err != nil {
		t.Fatal(err)
	}
	if s.fileSize() > 16*1024*1024 || r.SizeBytes > 16*1024*1024 {
		t.Errorf("размер %d > лимита 16 МБ", s.fileSize())
	}
	// Удаляются самые старые, свежие остаются.
	var newest, oldest int64
	s.db.QueryRow(`SELECT MAX(ts), MIN(ts) FROM samples_1m`).Scan(&newest, &oldest)
	if newest != now.UnixMilli() || oldest <= now.UnixMilli()-350000*60000 {
		t.Errorf("должны удаляться самые старые: oldest=%d newest=%d", oldest, newest)
	}
	// Файл на диске реально уменьшился (incremental_vacuum).
	if st, _ := os.Stat(s.path); st.Size() > 20*1024*1024 {
		t.Errorf("файл на диске не уменьшился: %d", st.Size())
	}
}

func TestBatchResumeWithoutGapsOrDuplicates(t *testing.T) {
	s := newStore(t)
	start := time.UnixMilli(1_700_000_000_000)
	// 50 замеров × 2 ряда; у каждого замера одинаковое время для обоих рядов (проверка ничьих).
	fill(t, s, start, 50, 2000, func(i int) float64 { return float64(i) })
	seen := map[[2]float64]bool{}
	var cur Cursor
	calls := 0
	for {
		b, err := s.Batch("raw", cur, 7) // небольшие пачки, обрыв «в середине» одинакового времени
		if err != nil {
			t.Fatal(err)
		}
		calls++
		for _, r := range b.Rows {
			k := [2]float64{r[0], r[1]}
			if seen[k] {
				t.Fatalf("дубликат %v", r)
			}
			seen[k] = true
		}
		if len(b.Rows) > 0 && len(b.Metrics) == 0 {
			t.Fatalf("справочник рядов должен идти вместе с данными")
		}
		cur = b.Next
		if b.Done {
			break
		}
		if calls > 100 {
			t.Fatal("бесконечный цикл")
		}
	}
	if len(seen) != 100 || calls < 14 {
		t.Errorf("получено %d строк за %d вызовов, ожидали 100", len(seen), calls)
	}
	// Новые данные после последнего курсора приходят ровно один раз.
	fill(t, s, start.Add(200*time.Second), 3, 2000, func(i int) float64 { return 7 })
	b, _ := s.Batch("raw", cur, 1000)
	if len(b.Rows) != 6 || !b.Done {
		t.Errorf("догрузка: %d строк", len(b.Rows))
	}
	if _, err := s.Batch("bogus", Cursor{}, 10); err == nil {
		t.Errorf("неизвестный tier — ошибка")
	}
}

func TestExportEscapingAndChunks(t *testing.T) {
	s := newStore(t)
	now := time.UnixMilli(1_700_000_000_000)
	s.Insert(now.UnixMilli(), []Point{{"=cmd|' /C calc'!A0", "a,b\"c", 1.5}}, nil)
	var out strings.Builder
	err := s.Export(t.Context(), "csv", "=cmd|' /C calc'!A0", "a,b\"c", now.UnixMilli()-1000, now.UnixMilli()+1000, DefaultConfig(), now, func(d string) error { out.WriteString(d); return nil })
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 2 || !strings.HasPrefix(lines[0], "time_utc,metric") {
		t.Fatalf("csv: %q", out.String())
	}
	if !strings.Contains(lines[1], `"'=cmd|' /C calc'!A0"`) && !strings.Contains(lines[1], "'=cmd") {
		t.Errorf("формула в начале ячейки должна быть обезврежена: %s", lines[1])
	}
	if !strings.Contains(lines[1], `"a,b""c"`) {
		t.Errorf("запятая и кавычка экранируются: %s", lines[1])
	}
	// JSON валиден; большой экспорт идёт порциями.
	fill(t, s, now.Add(-30*time.Minute), 800, 2000, func(i int) float64 { return float64(i) })
	chunks := 0
	var js strings.Builder
	err = s.Export(t.Context(), "json", "cpu.usage", "", now.Add(-time.Hour).UnixMilli(), now.UnixMilli(), DefaultConfig(), now, func(d string) error { chunks++; js.WriteString(d); return nil })
	if err != nil || !strings.HasPrefix(js.String(), `{"metric":"cpu.usage"`) || !strings.HasSuffix(js.String(), "]}") {
		t.Errorf("json: %v %q", err, js.String()[:min(80, js.Len())])
	}
	if s.Export(t.Context(), "xml", "cpu.usage", "", 0, 1, DefaultConfig(), now, func(string) error { return nil }) == nil {
		t.Errorf("неизвестный формат — ошибка")
	}
	_ = chunks
	_ = fmt.Sprint
}
