//go:build linux

package main

import (
	"strings"
	"syscall"
)

func unameInfo() (osName, release, machine string) {
	var u syscall.Utsname
	if syscall.Uname(&u) != nil {
		return "", "", ""
	}
	conv := func(a [65]int8) string {
		var sb strings.Builder
		for _, ch := range a {
			if ch == 0 {
				break
			}
			sb.WriteByte(byte(ch))
		}
		return sb.String()
	}
	return conv(u.Sysname), conv(u.Release), conv(u.Machine)
}
