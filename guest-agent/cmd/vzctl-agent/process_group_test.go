package main

import (
	"context"
	"encoding/json"
	"os/exec"
	"testing"
	"time"
)

func TestExecTimeoutStopsRootProcess(t *testing.T) {
	if exec.Command("sudo", "-n", "true").Run() != nil {
		t.Skip("passwordless sudo is not available")
	}
	for _, command := range []string{
		`["sudo","-n","sleep","60"]`,
		`["/bin/sh","-c","sudo -n sleep 60; true"]`,
	} {
		started := time.Now()
		got := handleRequest(context.Background(), request{
			V: 1, ID: "exec-root", Method: "exec",
			Params: json.RawMessage(`{"cmd":` + command + `,"timeout_ms":500}`),
		})
		if got.OK || got.Error == nil || got.Error.Code != "timeout" {
			t.Fatalf("response = %#v", got)
		}
		if elapsed := time.Since(started); elapsed > 20*time.Second {
			t.Fatalf("%s blocked the agent for %s", command, elapsed)
		}
	}
}
