//go:build !linux

package main

import (
	"os/exec"
	"strings"
)

// Не-Linux (разработка и проверки на macOS): берём из uname.
func unameInfo() (osName, release, machine string) {
	run := func(flag string) string {
		out, err := exec.Command("uname", flag).Output()
		if err != nil {
			return ""
		}
		return strings.TrimSpace(string(out))
	}
	return run("-s"), run("-r"), run("-m")
}
