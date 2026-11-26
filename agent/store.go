package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

const schemaVersion = 1

// Config — настройки сбора и хранения (меняются из приложения).
type Config struct {
	IntervalSec       int `json:"intervalSec"`
	RetentionDays     int `json:"retentionDays"`
	RawRetentionHours int `json:"rawRetentionHours"`
	MaxDBMB           int `json:"maxDbMb"`
}

func DefaultConfig() Config {
	return Config{IntervalSec: 2, RetentionDays: 30, RawRetentionHours: 6, MaxDBMB: 256}
}

func (c Config) Validate() error {
	switch {
	case c.IntervalSec < 1 || c.IntervalSec > 300:
		return errors.New("intervalSec: допустимо 1…300")
	case c.RetentionDays < 1 || c.RetentionDays > 365:
		return errors.New("retentionDays: допустимо 1…365")
	case c.RawRetentionHours < 1 || c.RawRetentionHours > 48:
		return errors.New("rawRetentionHours: допустимо 1…48")
	case c.MaxDBMB < 16 || c.MaxDBMB > 4096:
		return errors.New("maxDbMb: допустимо 16…4096")
	}
	return nil
}

type Store struct {
	db      *sql.DB
	path    string
	ids     map[string]int64
	nowFunc func() time.Time
}

func OpenStore(path string) (*Store, error) {
	_, statErr := os.Stat(path)
	fresh := os.IsNotExist(statErr)
	dsn := "file:" + path + "?_pragma=busy_timeout(8000)&_pragma=journal_mode(WAL)&_pragma=synchronous(NORMAL)&_pragma=auto_vacuum(2)"
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(4)
	s := &Store{db: db, path: path, ids: map[string]int64{}, nowFunc: time.Now}
	if err := s.migrate(fresh); err != nil {
		db.Close()
		return nil, err
	}
	return s, nil
}

func (s *Store) Close() error { return s.db.Close() }

func (s *Store) migrate(fresh bool) error {
	_ = fresh // auto_vacuum=INCREMENTAL задан в DSN: действует до создания таблиц на любом соединении пула
	stmts := []string{
		`CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)`,
		`CREATE TABLE IF NOT EXISTS metrics (
			id INTEGER PRIMARY KEY, name TEXT NOT NULL, label TEXT NOT NULL DEFAULT '', UNIQUE(name, label))`,
		`CREATE TABLE IF NOT EXISTS samples_raw (
			metric_id INTEGER NOT NULL, ts INTEGER NOT NULL, value REAL NOT NULL,
			PRIMARY KEY (metric_id, ts)) WITHOUT ROWID`,
		`CREATE INDEX IF NOT EXISTS idx_raw_ts ON samples_raw(ts, metric_id)`,
		`CREATE TABLE IF NOT EXISTS samples_1m (
			metric_id INTEGER NOT NULL, ts INTEGER NOT NULL, avg REAL NOT NULL, min REAL NOT NULL,
			max REAL NOT NULL, n INTEGER NOT NULL, PRIMARY KEY (metric_id, ts)) WITHOUT ROWID`,
		`CREATE INDEX IF NOT EXISTS idx_1m_ts ON samples_1m(ts, metric_id)`,
		`CREATE TABLE IF NOT EXISTS latest (id INTEGER PRIMARY KEY CHECK (id = 1), ts INTEGER NOT NULL, snapshot TEXT NOT NULL)`,
	}
	for _, q := range stmts {
		if _, err := s.db.Exec(q); err != nil {
			return fmt.Errorf("migrate: %w", err)
		}
	}
	var v string
	err := s.db.QueryRow(`SELECT value FROM meta WHERE key='schema_version'`).Scan(&v)
	switch {
	case errors.Is(err, sql.ErrNoRows):
		if _, err := s.db.Exec(`INSERT INTO meta(key,value) VALUES('schema_version', ?)`, strconv.Itoa(schemaVersion)); err != nil {
			return err
		}
	case err != nil:
		return err
	default:
		if n, _ := strconv.Atoi(v); n > schemaVersion {
			return fmt.Errorf("база создана более новой версией агента (схема %d)", n)
		}
	}
	s.db.Exec(`INSERT OR IGNORE INTO meta(key,value) VALUES('created_ms', ?)`, strconv.FormatInt(s.nowFunc().UnixMilli(), 10))
	return nil
}

// ---------- meta ----------

func (s *Store) GetMeta(key string) (string, bool) {
	var v string
	if err := s.db.QueryRow(`SELECT value FROM meta WHERE key=?`, key).Scan(&v); err != nil {
		return "", false
	}
	return v, true
}

func (s *Store) SetMeta(key, value string) error {
	_, err := s.db.Exec(`INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value`, key, value)
	return err
}

// ServerID — постоянный идентификатор этой установки агента.
func (s *Store) ServerID() string {
	if v, ok := s.GetMeta("server_id"); ok {
		return v
	}
	id := newUUID()
	s.db.Exec(`INSERT OR IGNORE INTO meta(key,value) VALUES('server_id', ?)`, id)
	v, _ := s.GetMeta("server_id")
	return v
}

func (s *Store) Config() Config {
	cfg := DefaultConfig()
	if v, ok := s.GetMeta("config"); ok {
		var c Config
		if json.Unmarshal([]byte(v), &c) == nil && c.Validate() == nil {
			cfg = c
		}
	}
	return cfg
}

func (s *Store) SetConfig(c Config) error {
	if err := c.Validate(); err != nil {
		return err
	}
	b, _ := json.Marshal(c)
	return s.SetMeta("config", string(b))
}

// ---------- запись ----------

func (s *Store) metricID(tx *sql.Tx, name, label string) (int64, error) {
	key := name + "\x00" + label
	if id, ok := s.ids[key]; ok {
		return id, nil
	}
	if _, err := tx.Exec(`INSERT OR IGNORE INTO metrics(name,label) VALUES(?,?)`, name, label); err != nil {
		return 0, err
	}
	var id int64
	if err := tx.QueryRow(`SELECT id FROM metrics WHERE name=? AND label=?`, name, label).Scan(&id); err != nil {
		return 0, err
	}
	s.ids[key] = id
	return id, nil
}

// Insert пишет один замер: все ряды и «последний снимок» — одной транзакцией.
func (s *Store) Insert(tsMs int64, points []Point, snapshotJSON []byte) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	stmt, err := tx.Prepare(`INSERT OR REPLACE INTO samples_raw(metric_id, ts, value) VALUES(?,?,?)`)
	if err != nil {
		return err
	}
	defer stmt.Close()
	for _, p := range points {
		id, err := s.metricID(tx, p.Name, p.Label)
		if err != nil {
			return err
		}
		if _, err := stmt.Exec(id, tsMs, p.Value); err != nil {
			return err
		}
	}
	if snapshotJSON != nil {
		if _, err := tx.Exec(`INSERT INTO latest(id,ts,snapshot) VALUES(1,?,?) ON CONFLICT(id) DO UPDATE SET ts=excluded.ts, snapshot=excluded.snapshot`,
			tsMs, string(snapshotJSON)); err != nil {
			return err
		}
	}
	if err := tx.Commit(); err != nil {
		// Откат транзакции мог отменить регистрацию метрик: сбрасываем кэш.
		s.ids = map[string]int64{}
		return err
	}
	return nil
}

func (s *Store) Latest() (ts int64, snapshot string, ok bool) {
	if err := s.db.QueryRow(`SELECT ts, snapshot FROM latest WHERE id=1`).Scan(&ts, &snapshot); err != nil {
		return 0, "", false
	}
	return ts, snapshot, true
}

// ---------- свёртка и очистка ----------

const minuteMs = 60_000

// Rollup сворачивает завершённые минуты сырых данных в samples_1m. Работает и после простоя:
// продолжает с последней обработанной минуты. Построчные ряды ядер в агрегаты не попадают.
func (s *Store) Rollup(now time.Time) (int, error) {
	end := now.UnixMilli() / minuteMs * minuteMs
	startStr, ok := s.GetMeta("rollup_done_ms")
	var start int64
	if ok {
		start, _ = strconv.ParseInt(startStr, 10, 64)
	} else {
		var first sql.NullInt64
		s.db.QueryRow(`SELECT MIN(ts) FROM samples_raw`).Scan(&first)
		if !first.Valid {
			return 0, nil
		}
		start = first.Int64 / minuteMs * minuteMs
	}
	total := 0
	for start < end {
		chunkEnd := start + 60*minuteMs
		if chunkEnd > end {
			chunkEnd = end
		}
		res, err := s.db.Exec(`
			INSERT OR REPLACE INTO samples_1m(metric_id, ts, avg, min, max, n)
			SELECT r.metric_id, (r.ts / ?) * ?, AVG(r.value), MIN(r.value), MAX(r.value), COUNT(*)
			FROM samples_raw r JOIN metrics m ON m.id = r.metric_id
			WHERE r.ts >= ? AND r.ts < ? AND m.name != 'cpu.core'
			GROUP BY r.metric_id, r.ts / ?`, minuteMs, minuteMs, start, chunkEnd, minuteMs)
		if err != nil {
			return total, err
		}
		n, _ := res.RowsAffected()
		total += int(n)
		start = chunkEnd
		if err := s.SetMeta("rollup_done_ms", strconv.FormatInt(start, 10)); err != nil {
			return total, err
		}
	}
	return total, nil
}

func (s *Store) fileSize() int64 {
	var pages, size int64
	s.db.QueryRow(`PRAGMA page_count`).Scan(&pages)
	s.db.QueryRow(`PRAGMA page_size`).Scan(&size)
	return pages * size
}

type PruneResult struct {
	RawDeleted int64 `json:"rawDeleted"`
	AggDeleted int64 `json:"aggDeleted"`
	SizeBytes  int64 `json:"sizeBytes"`
}

// Prune удаляет устаревшее и держит базу в пределах MaxDBMB (сначала самые старые минутные ряды).
// Сырые данные, ещё не свёрнутые в минуты, не удаляются, пока не истёк их срок.
func (s *Store) Prune(cfg Config, now time.Time) (PruneResult, error) {
	var r PruneResult
	if _, err := s.Rollup(now); err != nil {
		return r, err
	}
	rawCut := now.Add(-time.Duration(cfg.RawRetentionHours) * time.Hour).UnixMilli()
	aggCut := now.Add(-time.Duration(cfg.RetentionDays) * 24 * time.Hour).UnixMilli()
	res, err := s.db.Exec(`DELETE FROM samples_raw WHERE ts < ?`, rawCut)
	if err != nil {
		return r, err
	}
	r.RawDeleted, _ = res.RowsAffected()
	res, err = s.db.Exec(`DELETE FROM samples_1m WHERE ts < ?`, aggCut)
	if err != nil {
		return r, err
	}
	r.AggDeleted, _ = res.RowsAffected()

	limit := int64(cfg.MaxDBMB) * 1024 * 1024
	for i := 0; i < 12; i++ {
		s.reclaim()
		if s.fileSize() <= limit {
			break
		}
		// Над пределом: удаляем самую старую десятую часть минутных рядов, затем сырых.
		deleted := s.trimOldest("samples_1m")
		if deleted == 0 {
			deleted = s.trimOldest("samples_raw")
		}
		r.AggDeleted += deleted
		if deleted == 0 {
			break
		}
	}
	s.reclaim()
	r.SizeBytes = s.fileSize()
	return r, nil
}

// reclaim возвращает освободившееся место файловой системе.
func (s *Store) reclaim() {
	s.db.Exec(`PRAGMA wal_checkpoint(TRUNCATE)`)
	var mode int
	s.db.QueryRow(`PRAGMA auto_vacuum`).Scan(&mode)
	if mode == 2 {
		s.db.Exec(`PRAGMA incremental_vacuum`)
	} else {
		// База создана без auto_vacuum (старая версия): полный VACUUM, редко и только над лимитом.
		s.db.Exec(`VACUUM`)
	}
	s.db.Exec(`PRAGMA wal_checkpoint(TRUNCATE)`)
}

func (s *Store) trimOldest(table string) int64 {
	var n int64
	s.db.QueryRow(`SELECT COUNT(*) FROM ` + table).Scan(&n)
	if n < 10 {
		return 0
	}
	var cut int64
	if s.db.QueryRow(`SELECT ts FROM `+table+` ORDER BY ts LIMIT 1 OFFSET ?`, n/10).Scan(&cut) != nil {
		return 0
	}
	res, err := s.db.Exec(`DELETE FROM `+table+` WHERE ts < ?`, cut)
	if err != nil {
		return 0
	}
	d, _ := res.RowsAffected()
	return d
}

// ---------- статистика ----------

type DBStats struct {
	SizeBytes     int64  `json:"sizeBytes"`
	RawRows       int64  `json:"rawRows"`
	AggRows       int64  `json:"aggRows"`
	Metrics       int64  `json:"metrics"`
	OldestMs      *int64 `json:"oldestMs,omitempty"`
	NewestMs      *int64 `json:"newestMs,omitempty"`
	SchemaVersion int    `json:"schemaVersion"`
}

func (s *Store) Stats() DBStats {
	st := DBStats{SizeBytes: s.fileSize(), SchemaVersion: schemaVersion}
	s.db.QueryRow(`SELECT COUNT(*) FROM samples_raw`).Scan(&st.RawRows)
	s.db.QueryRow(`SELECT COUNT(*) FROM samples_1m`).Scan(&st.AggRows)
	s.db.QueryRow(`SELECT COUNT(*) FROM metrics`).Scan(&st.Metrics)
	var oldest, newest sql.NullInt64
	s.db.QueryRow(`SELECT MIN(t) FROM (SELECT MIN(ts) t FROM samples_raw UNION ALL SELECT MIN(ts) FROM samples_1m)`).Scan(&oldest)
	s.db.QueryRow(`SELECT MAX(t) FROM (SELECT MAX(ts) t FROM samples_raw UNION ALL SELECT MAX(ts) FROM samples_1m)`).Scan(&newest)
	if oldest.Valid {
		st.OldestMs = &oldest.Int64
	}
	if newest.Valid {
		st.NewestMs = &newest.Int64
	}
	return st
}

type MetricInfo struct {
	ID    int64  `json:"id"`
	Name  string `json:"name"`
	Label string `json:"label"`
}

func (s *Store) Metrics() ([]MetricInfo, error) {
	rows, err := s.db.Query(`SELECT id, name, label FROM metrics ORDER BY name, label`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []MetricInfo{}
	for rows.Next() {
		var m MetricInfo
		if err := rows.Scan(&m.ID, &m.Name, &m.Label); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

// ---------- чтение истории ----------

type HistPoint struct {
	T   int64   `json:"t"`
	Avg float64 `json:"v"`
	Min float64 `json:"min"`
	Max float64 `json:"max"`
	N   int64   `json:"n"`
}

type HistResult struct {
	Tier     string      `json:"tier"`
	BucketMs int64       `json:"bucketMs"`
	Points   []HistPoint `json:"points"`
}

// History возвращает ряд, прореженный до maxPoints. Источник выбирается автоматически:
// недавнее — из сырых данных, остальное — из минутных агрегатов.
func (s *Store) History(name, label string, fromMs, toMs int64, maxPoints int, cfg Config, now time.Time) (HistResult, error) {
	if toMs <= fromMs {
		return HistResult{}, errors.New("to должно быть больше from")
	}
	if maxPoints < 10 {
		maxPoints = 10
	}
	if maxPoints > 5000 {
		maxPoints = 5000
	}
	var id int64
	if err := s.db.QueryRow(`SELECT id FROM metrics WHERE name=? AND label=?`, name, label).Scan(&id); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return HistResult{Tier: "raw", Points: []HistPoint{}}, nil
		}
		return HistResult{}, err
	}
	rawFrom := now.Add(-time.Duration(cfg.RawRetentionHours) * time.Hour).UnixMilli()
	tier, res := "raw", int64(cfg.IntervalSec)*1000
	if fromMs < rawFrom {
		tier, res = "1m", minuteMs
	}
	bucket := (toMs - fromMs) / int64(maxPoints)
	if bucket < res {
		bucket = res
	}
	bucket = (bucket + res - 1) / res * res
	var q string
	if tier == "raw" {
		q = `SELECT (ts / ?) * ?, AVG(value), MIN(value), MAX(value), COUNT(*) FROM samples_raw
			 WHERE metric_id = ? AND ts >= ? AND ts <= ? GROUP BY ts / ? ORDER BY 1`
	} else {
		q = `SELECT (ts / ?) * ?, SUM(avg * n) / SUM(n), MIN(min), MAX(max), SUM(n) FROM samples_1m
			 WHERE metric_id = ? AND ts >= ? AND ts <= ? GROUP BY ts / ? ORDER BY 1`
	}
	rows, err := s.db.Query(q, bucket, bucket, id, fromMs, toMs, bucket)
	if err != nil {
		return HistResult{}, err
	}
	defer rows.Close()
	out := HistResult{Tier: tier, BucketMs: bucket, Points: []HistPoint{}}
	for rows.Next() {
		var p HistPoint
		if err := rows.Scan(&p.T, &p.Avg, &p.Min, &p.Max, &p.N); err != nil {
			return HistResult{}, err
		}
		out.Points = append(out.Points, p)
	}
	return out, rows.Err()
}

// ---------- пакетная передача ----------

type Cursor struct {
	Ts       int64 `json:"ts"`
	MetricID int64 `json:"metricId"`
}

type BatchRow [4]float64 // metricId, ts, value, n (для агрегатов — среднее и число замеров)

type BatchResult struct {
	Tier    string                `json:"tier"`
	Rows    [][]float64           `json:"rows"` // [metricId, ts, value, min, max, n]
	Metrics map[string]MetricInfo `json:"metrics"`
	Next    Cursor                `json:"next"`
	Done    bool                  `json:"done"`
}

// Batch отдаёт данные пачками после курсора. После обрыва SSH клиент продолжает
// с последнего полученного курсора — повторов и пропусков нет.
func (s *Store) Batch(tier string, after Cursor, limit int) (BatchResult, error) {
	if limit < 1 || limit > 20000 {
		limit = 5000
	}
	var q string
	switch tier {
	case "raw":
		q = `SELECT metric_id, ts, value, value, value, 1 FROM samples_raw
			 WHERE ts > ? OR (ts = ? AND metric_id > ?) ORDER BY ts, metric_id LIMIT ?`
	case "1m":
		q = `SELECT metric_id, ts, avg, min, max, n FROM samples_1m
			 WHERE ts > ? OR (ts = ? AND metric_id > ?) ORDER BY ts, metric_id LIMIT ?`
	default:
		return BatchResult{}, errors.New("tier: raw или 1m")
	}
	rows, err := s.db.Query(q, after.Ts, after.Ts, after.MetricID, limit)
	if err != nil {
		return BatchResult{}, err
	}
	defer rows.Close()
	res := BatchResult{Tier: tier, Rows: [][]float64{}, Metrics: map[string]MetricInfo{}, Next: after}
	used := map[int64]bool{}
	for rows.Next() {
		var id, ts, n int64
		var v, mn, mx float64
		if err := rows.Scan(&id, &ts, &v, &mn, &mx, &n); err != nil {
			return BatchResult{}, err
		}
		res.Rows = append(res.Rows, []float64{float64(id), float64(ts), v, mn, mx, float64(n)})
		used[id] = true
		res.Next = Cursor{Ts: ts, MetricID: id}
	}
	if err := rows.Err(); err != nil {
		return BatchResult{}, err
	}
	res.Done = len(res.Rows) < limit
	for id := range used {
		var m MetricInfo
		if s.db.QueryRow(`SELECT id, name, label FROM metrics WHERE id=?`, id).Scan(&m.ID, &m.Name, &m.Label) == nil {
			res.Metrics[strconv.FormatInt(id, 10)] = m
		}
	}
	return res, nil
}

// ---------- экспорт ----------

// Export пишет ряд в CSV или JSON порциями через emit (память не растёт с размером выгрузки).
func (s *Store) Export(ctx context.Context, format, name, label string, fromMs, toMs int64, cfg Config, now time.Time, emit func(string) error) error {
	h, err := s.History(name, label, fromMs, toMs, 5000, cfg, now)
	if err != nil {
		return err
	}
	var sb strings.Builder
	flush := func(force bool) error {
		if sb.Len() >= 32*1024 || (force && sb.Len() > 0) {
			err := emit(sb.String())
			sb.Reset()
			return err
		}
		return nil
	}
	switch format {
	case "csv":
		sb.WriteString("time_utc,metric,label,avg,min,max,samples\n")
		for _, p := range h.Points {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			fmt.Fprintf(&sb, "%s,%s,%s,%s,%s,%s,%d\n", time.UnixMilli(p.T).UTC().Format(time.RFC3339),
				csvEscape(name), csvEscape(label), fmtNum(p.Avg), fmtNum(p.Min), fmtNum(p.Max), p.N)
			if err := flush(false); err != nil {
				return err
			}
		}
	case "json":
		fmt.Fprintf(&sb, `{"metric":%s,"label":%s,"tier":%q,"bucketMs":%d,"points":[`, jsonStr(name), jsonStr(label), h.Tier, h.BucketMs)
		for i, p := range h.Points {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			if i > 0 {
				sb.WriteByte(',')
			}
			fmt.Fprintf(&sb, `{"t":%d,"v":%s,"min":%s,"max":%s,"n":%d}`, p.T, fmtNum(p.Avg), fmtNum(p.Min), fmtNum(p.Max), p.N)
			if err := flush(false); err != nil {
				return err
			}
		}
		sb.WriteString("]}")
	default:
		return errors.New("format: csv или json")
	}
	return flush(true)
}

func fmtNum(v float64) string { return strconv.FormatFloat(v, 'g', -1, 64) }

func jsonStr(s string) string { b, _ := json.Marshal(s); return string(b) }

// csvEscape защищает от CSV-инъекций (формулы в Excel) и ломающих запятых.
func csvEscape(s string) string {
	if s == "" {
		return s
	}
	if strings.ContainsAny(s[:1], "=+-@\t\r") {
		s = "'" + s
	}
	if strings.ContainsAny(s, ",\"\n\r") {
		s = `"` + strings.ReplaceAll(s, `"`, `""`) + `"`
	}
	return s
}
