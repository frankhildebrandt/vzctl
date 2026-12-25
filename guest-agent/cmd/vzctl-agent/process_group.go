package main

import (
	"errors"
	"os/exec"
	"strconv"
	"syscall"
)

// killProcessGroup stops every process in the group led by pid. The agent
// lacks permission to signal root members, such as a command behind sudo, so
// those are killed through sudo.
func killProcessGroup(pid int) {
	_ = syscall.Kill(-pid, syscall.SIGKILL)
	if errors.Is(syscall.Kill(-pid, 0), syscall.EPERM) {
		_ = exec.Command("sudo", "-n", "sh", "-c", `kill -KILL "-$1"`, "sh", strconv.Itoa(pid)).Run()
	}
}
