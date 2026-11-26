package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"runtime"
	"strconv"
	"sync"
	"time"
)

const protocolVersion = 1

type request struct {
	ID     json.RawMessage `json:"id"`
	Method string          `json:"method"`
	Params json.RawMessage `json:"params"`
}

type rpcError struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

type Server struct {
	store *Store
	col   *Collector
	out   io.Writer
	outMu sync.Mutex
	ctx   context.Context

	subMu     sync.Mutex
	subCancel context.CancelFunc
	sem       chan struct{}
}

func (s *Server) write(v any) {
	b, err := json.Marshal(v)
	if err != nil {
		return
	}
	s.outMu.Lock()
	defer s.outMu.Unlock()
	s.out.Write(append(b, '\n'))
}

func (s *Server) event(name string, data any) {
	s.write(map[string]any{"event": name, "data": data})
}

func (s *Server) reply(id json.RawMessage, result any, err *rpcError) {
	if err != nil {
		s.write(map[string]any{"id": id, "error": err})
		return
	}
	s.write(map[string]any{"id": id, "result": result})
}

func (s *Server) helloData() map[string]any {
	return map[string]any{
		"name": "nexus-agent", "version": version, "protocol": protocolVersion, "schema": schemaVersion,
		"serverId": s.store.ServerID(), "os": runtime.GOOS, "arch": runtime.GOARCH,
	}
}

// runServe — диалог с приложением по stdin/stdout, JSON Lines. Запускается приложением
// через SSH; открытых сетевых портов у агента нет. Завершается при закрытии stdin.
func runServe(in io.Reader, out io.Writer) int {
	store, err := OpenStore(dbPath())
	if err != nil {
		json.NewEncoder(out).Encode(map[string]any{"event": "fatal", "data": map[string]string{"message": err.Error()}})
		return 1
	}
	defer store.Close()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	s := &Server{store: store, col: NewCollector(), out: out, ctx: ctx, sem: make(chan struct{}, 4)}
	s.event("hello", s.helloData())

	reader := bufio.NewReaderSize(in, 64*1024)
	var wg sync.WaitGroup
	for {
		line, tooLong, err := readLine(reader, 1<<20)
		if tooLong {
			s.reply(nil, nil, &rpcError{"bad_request", "строка запроса длиннее 1 МБ"})
		} else if len(line) > 0 {
			var req request
			if jerr := json.Unmarshal(line, &req); jerr != nil || req.Method == "" {
				s.reply(req.ID, nil, &rpcError{"bad_request", "ожидался JSON {id, method, params}"})
			} else {
				wg.Add(1)
				s.sem <- struct{}{}
				go func() {
					defer wg.Done()
					defer func() { <-s.sem }()
					defer func() {
						if r := recover(); r != nil {
							s.reply(req.ID, nil, &rpcError{"internal", "внутренняя ошибка агента"})
						}
					}()
					s.handle(req)
				}()
			}
		}
		if err != nil {
			break
		}
	}
	cancel()
	wg.Wait()
	return 0
}

// readLine читает строку до \n с ограничением длины (защита от бесконечной строки):
// слишком длинная строка отбрасывается целиком, tooLong=true.
func readLine(r *bufio.Reader, max int) (line []byte, tooLong bool, err error) {
	var buf []byte
	for {
		chunk, isPrefix, e := r.ReadLine()
		if e != nil {
			return buf, tooLong, e
		}
		if !tooLong {
			if len(buf)+len(chunk) > max {
				tooLong, buf = true, nil
			} else {
				buf = append(buf, chunk...)
			}
		}
		if !isPrefix {
			return buf, tooLong, nil
		}
	}
}

func (s *Server) handle(req request) {
	cfg := s.store.Config()
	badParams := func(err error) { s.reply(req.ID, nil, &rpcError{"invalid_params", err.Error()}) }
	dbErr := func(err error) { s.reply(req.ID, nil, &rpcError{"db_error", err.Error()}) }

	switch req.Method {
	case "ping":
		s.reply(req.ID, map[string]any{"ts": time.Now().UnixMilli()}, nil)
	case "hello":
		s.reply(req.ID, s.helloData(), nil)
	case "info":
		s.reply(req.ID, s.col.SystemInfo(), nil)
	case "status":
		s.reply(req.ID, s.status(cfg), nil)
	case "snapshot":
		ts, js, ok := s.store.Latest()
		if !ok {
			s.reply(req.ID, nil, &rpcError{"not_ready", "демон сбора ещё не записал ни одного замера"})
			return
		}
		s.reply(req.ID, map[string]any{"ts": ts, "snapshot": json.RawMessage(js)}, nil)
	case "config.get":
		s.reply(req.ID, cfg, nil)
	case "config.set":
		var c Config
		if err := json.Unmarshal(req.Params, &c); err != nil {
			badParams(err)
			return
		}
		if err := s.store.SetConfig(c); err != nil {
			badParams(err)
			return
		}
		s.reply(req.ID, c, nil)
	case "metrics":
		m, err := s.store.Metrics()
		if err != nil {
			dbErr(err)
			return
		}
		s.reply(req.ID, m, nil)
	case "history":
		var p struct {
			Metric    string `json:"metric"`
			Label     string `json:"label"`
			FromMs    int64  `json:"fromMs"`
			ToMs      int64  `json:"toMs"`
			MaxPoints int    `json:"maxPoints"`
		}
		if err := json.Unmarshal(req.Params, &p); err != nil || p.Metric == "" {
			badParams(errors.New("нужны metric, fromMs, toMs"))
			return
		}
		h, err := s.store.History(p.Metric, p.Label, p.FromMs, p.ToMs, p.MaxPoints, cfg, time.Now())
		if err != nil {
			badParams(err)
			return
		}
		s.reply(req.ID, h, nil)
	case "history.batch":
		var p struct {
			Tier  string `json:"tier"`
			After Cursor `json:"after"`
			Limit int    `json:"limit"`
		}
		if err := json.Unmarshal(req.Params, &p); err != nil {
			badParams(err)
			return
		}
		b, err := s.store.Batch(p.Tier, p.After, p.Limit)
		if err != nil {
			badParams(err)
			return
		}
		s.reply(req.ID, b, nil)
	case "export":
		var p struct {
			Format string `json:"format"`
			Metric string `json:"metric"`
			Label  string `json:"label"`
			FromMs int64  `json:"fromMs"`
			ToMs   int64  `json:"toMs"`
		}
		if err := json.Unmarshal(req.Params, &p); err != nil || p.Metric == "" {
			badParams(errors.New("нужны format, metric, fromMs, toMs"))
			return
		}
		chunks, bytes := 0, 0
		err := s.store.Export(s.ctx, p.Format, p.Metric, p.Label, p.FromMs, p.ToMs, cfg, time.Now(), func(data string) error {
			chunks++
			bytes += len(data)
			s.event("export.chunk", map[string]any{"id": req.ID, "seq": chunks, "data": data})
			return s.ctx.Err()
		})
		if err != nil {
			badParams(err)
			return
		}
		s.reply(req.ID, map[string]any{"chunks": chunks, "bytes": bytes}, nil)
	case "prune":
		r, err := s.store.Prune(cfg, time.Now())
		if err != nil {
			dbErr(err)
			return
		}
		s.reply(req.ID, r, nil)
	case "subscribe":
		var p struct {
			IntervalMs int `json:"intervalMs"`
		}
		json.Unmarshal(req.Params, &p)
		if p.IntervalMs < 200 {
			p.IntervalMs = 1000
		}
		s.subscribe(time.Duration(p.IntervalMs) * time.Millisecond)
		s.reply(req.ID, map[string]any{"subscribed": true}, nil)
	case "unsubscribe":
		s.subMu.Lock()
		if s.subCancel != nil {
			s.subCancel()
			s.subCancel = nil
		}
		s.subMu.Unlock()
		s.reply(req.ID, map[string]any{"subscribed": false}, nil)
	default:
		s.reply(req.ID, nil, &rpcError{"unknown_method", "неизвестный метод: " + req.Method})
	}
}

func (s *Server) status(cfg Config) map[string]any {
	started, _ := s.store.GetMeta("daemon_started_ms")
	pid, _ := s.store.GetMeta("daemon_pid")
	mode, _ := s.store.GetMeta("service_mode")
	ts, _, hasLatest := s.store.Latest()
	running := daemonRunning()
	d := map[string]any{"running": running, "mode": mode}
	if running {
		if v, err := strconv.ParseInt(started, 10, 64); err == nil {
			d["startedMs"] = v
		}
		if v, err := strconv.Atoi(pid); err == nil {
			d["pid"] = v
		}
	}
	if hasLatest {
		d["lastSampleMs"] = ts
	}
	return map[string]any{
		"version": version, "protocol": protocolVersion, "serverId": s.store.ServerID(),
		"daemon": d, "db": s.store.Stats(), "config": cfg, "nowMs": time.Now().UnixMilli(),
		"home": agentHome(),
	}
}

// subscribe присылает новый снимок, как только демон его записал.
func (s *Server) subscribe(every time.Duration) {
	s.subMu.Lock()
	if s.subCancel != nil {
		s.subCancel()
	}
	ctx, cancel := context.WithCancel(s.ctx)
	s.subCancel = cancel
	s.subMu.Unlock()
	go func() {
		var last int64
		poll := func() {
			if ts, js, ok := s.store.Latest(); ok && ts != last {
				last = ts
				s.event("sample", map[string]any{"ts": ts, "snapshot": json.RawMessage(js)})
			}
		}
		poll()
		t := time.NewTicker(every)
		defer t.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-t.C:
				poll()
			}
		}
	}()
}
