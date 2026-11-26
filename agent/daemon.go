package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"syscall"
	"time"
)

// agentHome — каталог данных агента. Без root: ~/.local/share/nexus-agent.
func agentHome() string {
	if v := os.Getenv("NEXUS_AGENT_HOME"); v != "" {
		return v
	}
	h, err := os.UserHomeDir()
	if err != nil || h == "" {
		h = os.TempDir()
	}
	return filepath.Join(h, ".local", "share", "nexus-agent")
}

func lockPath() string { return filepath.Join(agentHome(), "collector.lock") }
func dbPath() string   { return filepath.Join(agentHome(), "metrics.db") }

// tryLock пытается занять блокировку демона. nil — блокировка получена (демон не запущен).
func tryLock() (*os.File, error) {
	if err := os.MkdirAll(agentHome(), 0o700); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(lockPath(), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		f.Close()
		return nil, err
	}
	return f, nil
}

// daemonRunning: если блокировку занять не удалось, демон работает. Надёжнее pid-файла:
// блокировка снимается ядром при любом завершении процесса.
func daemonRunning() bool {
	f, err := tryLock()
	if err != nil {
		if _, statErr := os.Stat(lockPath()); statErr != nil {
			return false
		}
		return true
	}
	f.Close()
	return false
}

// runCollect — фоновый сбор: замер каждые IntervalSec секунд, запись в SQLite,
// свёртка в минуты и очистка. Корректно завершается по SIGTERM/SIGINT.
func runCollect() int {
	lock, err := tryLock()
	if err != nil {
		fmt.Fprintln(os.Stderr, "агент уже запущен")
		return 0
	}
	defer lock.Close()

	store, err := OpenStore(dbPath())
	if err != nil {
		fmt.Fprintln(os.Stderr, "не удалось открыть базу:", err)
		return 1
	}
	defer store.Close()
	store.SetMeta("daemon_pid", strconv.Itoa(os.Getpid()))
	store.SetMeta("daemon_started_ms", strconv.FormatInt(time.Now().UnixMilli(), 10))
	store.SetMeta("daemon_version", version)
	store.ServerID()

	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer cancel()
	return collectLoop(ctx, store)
}

// collectLoop — основной цикл демона (вынесен для проверок: завершается по ctx).
func collectLoop(ctx context.Context, store *Store) int {
	col := NewCollector()
	cfg := store.Config()
	var lastRoll, lastPrune, lastCfg time.Time
	next := time.Now()

	for ctx.Err() == nil {
		now := time.Now()
		func() {
			defer func() {
				if r := recover(); r != nil {
					fmt.Fprintln(os.Stderr, "сбой замера:", r)
				}
			}()
			snap := col.Sample(now)
			js, err := json.Marshal(snap)
			if err != nil {
				fmt.Fprintln(os.Stderr, "json:", err)
				return
			}
			if err := store.Insert(now.UnixMilli(), Flatten(snap), js); err != nil {
				fmt.Fprintln(os.Stderr, "запись:", err)
			}
		}()
		if now.Sub(lastCfg) >= 2*time.Second {
			cfg, lastCfg = store.Config(), now
		}
		if now.Sub(lastRoll) >= time.Minute {
			if _, err := store.Rollup(now); err != nil {
				fmt.Fprintln(os.Stderr, "свёртка:", err)
			}
			lastRoll = now
		}
		if now.Sub(lastPrune) >= 5*time.Minute {
			if _, err := store.Prune(cfg, now); err != nil {
				fmt.Fprintln(os.Stderr, "очистка:", err)
			}
			lastPrune = now
		}
		next = next.Add(time.Duration(cfg.IntervalSec) * time.Second)
		if d := time.Until(next); d > 0 {
			select {
			case <-ctx.Done():
			case <-time.After(d):
			}
		} else {
			next = time.Now() // отстали (приостановка/нагрузка): не пытаемся догонять
		}
	}
	store.Rollup(time.Now())
	store.db.Exec(`PRAGMA wal_checkpoint(TRUNCATE)`)
	return 0
}
