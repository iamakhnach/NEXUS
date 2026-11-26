package main

import (
	"encoding/json"
	"fmt"
	"os"
	"runtime"
	"time"
)

// version задаётся при сборке: -ldflags "-X main.version=1.0.0".
var version = "1.1.1"

func main() { os.Exit(run(os.Args[1:])) }

func run(args []string) int {
	cmd := "help"
	if len(args) > 0 {
		cmd = args[0]
	}
	switch cmd {
	case "version":
		printJSON(map[string]any{"name": "nexus-agent", "version": version, "protocol": protocolVersion,
			"schema": schemaVersion, "os": runtime.GOOS, "arch": runtime.GOARCH})
		return 0
	case "serve":
		return runServe(os.Stdin, os.Stdout)
	case "collect":
		return runCollect()
	case "service":
		return serviceCmd(args[1:])
	case "once":
		c := NewCollector()
		c.Sample(time.Now())
		time.Sleep(time.Second)
		b, _ := json.MarshalIndent(c.Sample(time.Now()), "", "  ")
		fmt.Println(string(b))
		return 0
	case "info":
		b, _ := json.MarshalIndent(NewCollector().SystemInfo(), "", "  ")
		fmt.Println(string(b))
		return 0
	}
	fmt.Fprintln(os.Stderr, `nexus-agent — агент мониторинга NEXUS

  serve                 диалог JSON Lines на stdin/stdout (запускает приложение через SSH)
  collect               фоновый сбор метрик в SQLite
  service install|start|stop|status|uninstall [--purge]
  version | info | once`)
	return 2
}
