package main

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// Управление фоновым сбором. Агент работает без root: предпочтительно служба systemd --user,
// иначе — отсоединённый процесс (не переживёт перезагрузку; об этом сообщается).

func unitPath() string {
	h, _ := os.UserHomeDir()
	return filepath.Join(h, ".config", "systemd", "user", "nexus-agent.service")
}

func userSystemctl(args ...string) ([]byte, error) {
	cmd := exec.Command("systemctl", append([]string{"--user"}, args...)...)
	env := os.Environ()
	if os.Getenv("XDG_RUNTIME_DIR") == "" {
		dir := fmt.Sprintf("/run/user/%d", os.Getuid())
		if _, err := os.Stat(dir); err == nil {
			env = append(env, "XDG_RUNTIME_DIR="+dir)
		}
	}
	cmd.Env = env
	return cmd.CombinedOutput()
}

func systemdUserAvailable() bool {
	if _, err := exec.LookPath("systemctl"); err != nil {
		return false
	}
	_, err := userSystemctl("show-environment")
	return err == nil
}

func printJSON(v any) { b, _ := json.Marshal(v); fmt.Println(string(b)) }

func spawnDetached() error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	if err := os.MkdirAll(agentHome(), 0o700); err != nil {
		return err
	}
	logPath := filepath.Join(agentHome(), "agent.log")
	if st, err := os.Stat(logPath); err == nil && st.Size() > 1<<20 {
		os.Truncate(logPath, 0)
	}
	logf, err := os.OpenFile(logPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return err
	}
	defer logf.Close()
	cmd := exec.Command(exe, "collect")
	cmd.Stdin = nil
	cmd.Stdout, cmd.Stderr = logf, logf
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return err
	}
	return cmd.Process.Release()
}

func waitRunning(want bool, timeout time.Duration) bool {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if daemonRunning() == want {
			return true
		}
		time.Sleep(150 * time.Millisecond)
	}
	return daemonRunning() == want
}

func serviceCmd(args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "service: install | uninstall [--purge] | start | stop | status")
		return 2
	}
	switch args[0] {
	case "install", "start":
		return serviceStart(args[0] == "install")
	case "stop":
		stopDaemon()
		printJSON(map[string]any{"running": !waitRunning(false, 5*time.Second)})
		return 0
	case "uninstall":
		purge := len(args) > 1 && args[1] == "--purge"
		stopDaemon()
		waitRunning(false, 5*time.Second)
		removedUnit := false
		if _, err := os.Stat(unitPath()); err == nil {
			if systemdUserAvailable() {
				userSystemctl("disable", "--now", "nexus-agent.service")
			}
			removedUnit = os.Remove(unitPath()) == nil
			if systemdUserAvailable() {
				userSystemctl("daemon-reload")
			}
		}
		if purge {
			os.RemoveAll(agentHome())
		}
		printJSON(map[string]any{"stopped": !daemonRunning(), "unitRemoved": removedUnit, "purged": purge})
		return 0
	case "status":
		printJSON(serviceStatus())
		return 0
	}
	fmt.Fprintln(os.Stderr, "неизвестная команда service:", args[0])
	return 2
}

func serviceStatus() map[string]any {
	st := map[string]any{"running": daemonRunning(), "unitInstalled": false, "mode": "none"}
	if _, err := os.Stat(unitPath()); err == nil {
		st["unitInstalled"] = true
		st["mode"] = "systemd-user"
	} else if st["running"] == true {
		st["mode"] = "process"
	}
	if store, err := OpenStore(dbPath()); err == nil {
		defer store.Close()
		if pid, ok := store.GetMeta("daemon_pid"); ok && st["running"] == true {
			if n, err := strconv.Atoi(pid); err == nil {
				st["pid"] = n
			}
		}
	}
	return st
}

func serviceStart(install bool) int {
	if daemonRunning() && !install {
		printJSON(map[string]any{"mode": serviceStatus()["mode"], "running": true})
		return 0
	}
	exe, err := os.Executable()
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	if err := os.MkdirAll(agentHome(), 0o700); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	result := map[string]any{}
	mode := "process"
	if systemdUserAvailable() {
		unit := fmt.Sprintf("[Unit]\nDescription=NEXUS metrics agent\n\n[Service]\nExecStart=%s collect\nRestart=on-failure\nRestartSec=5\nEnvironment=NEXUS_AGENT_HOME=%s\n\n[Install]\nWantedBy=default.target\n",
			exe, agentHome())
		if err := os.MkdirAll(filepath.Dir(unitPath()), 0o755); err == nil && os.WriteFile(unitPath(), []byte(unit), 0o644) == nil {
			userSystemctl("daemon-reload")
			if out, err := userSystemctl("enable", "--now", "nexus-agent.service"); err == nil {
				mode = "systemd-user"
				// Без linger служба остановится при выходе пользователя (если разрешено без root — включаем).
				linger := false
				if u, err := user.Current(); err == nil {
					if _, err := exec.Command("loginctl", "enable-linger", u.Username).CombinedOutput(); err == nil {
						linger = true
					}
				}
				result["lingerEnabled"] = linger
				if !linger {
					result["note"] = "служба остановится после выхода пользователя; для постоянной работы выполните от root: loginctl enable-linger " + os.Getenv("USER")
				}
			} else {
				result["note"] = "systemd --user недоступен для запуска: " + strings.TrimSpace(string(out))
				os.Remove(unitPath())
			}
		}
	}
	if mode == "process" {
		if !daemonRunning() {
			if err := spawnDetached(); err != nil {
				fmt.Fprintln(os.Stderr, "не удалось запустить:", err)
				return 1
			}
		}
		result["note"] = "фоновый процесс без systemd: не переживёт перезагрузку сервера"
	}
	ok := waitRunning(true, 8*time.Second)
	if store, err := OpenStore(dbPath()); err == nil {
		store.SetMeta("service_mode", mode)
		store.Close()
	}
	result["mode"], result["running"] = mode, ok
	printJSON(result)
	if !ok {
		return 1
	}
	return 0
}

func stopDaemon() {
	if _, err := os.Stat(unitPath()); err == nil && systemdUserAvailable() {
		userSystemctl("stop", "nexus-agent.service")
	}
	if !daemonRunning() {
		return
	}
	store, err := OpenStore(dbPath())
	if err != nil {
		return
	}
	defer store.Close()
	if pidStr, ok := store.GetMeta("daemon_pid"); ok {
		if pid, err := strconv.Atoi(pidStr); err == nil && pid > 1 {
			syscall.Kill(pid, syscall.SIGTERM)
		}
	}
}
