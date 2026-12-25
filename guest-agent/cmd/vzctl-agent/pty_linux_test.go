//go:build linux

package main

import (
	"encoding/base64"
	"encoding/binary"
	"net"
	"testing"
	"time"
)

func TestPTYCloseInterruptsPendingRead(t *testing.T) {
	ptm, pts, err := openPTY()
	if err != nil {
		t.Skipf("no PTY available: %v", err)
	}
	defer pts.Close()
	if err := setPTYSize(ptm, 100, 40); err != nil {
		t.Fatal(err)
	}
	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		_, _ = ptm.Read(make([]byte, 1))
	}()
	time.Sleep(50 * time.Millisecond)
	_ = ptm.Close()
	select {
	case <-readDone:
	case <-time.After(5 * time.Second):
		t.Fatal("read on the PTY master survived Close")
	}
}

func TestTTYSessionReportsExitWithoutExecLatency(t *testing.T) {
	token := base64.RawURLEncoding.EncodeToString(make([]byte, 32))
	client, agent := net.Pipe()
	defer client.Close()
	s := &server{token: []byte(token)}
	done := make(chan error, 1)
	go func() { done <- s.serveConn(agent) }()

	assertOK(t, exchange(t, client, map[string]any{
		"v": 1, "id": "hello-1", "method": "hello",
		"params": map[string]any{"token": token, "helper_version": "test"},
	}))
	assertOK(t, exchange(t, client, map[string]any{
		"v": 1, "id": "tty-1", "method": "exec",
		"params": map[string]any{"cmd": []string{"/bin/sh", "-c", "exit 3"}, "tty": true},
	}))
	for {
		frameType, payload, err := readMuxFrame(client)
		if err != nil {
			t.Fatal(err)
		}
		if frameType == muxExit {
			if status := binary.LittleEndian.Uint32(payload); status != 3 {
				t.Fatalf("exit status = %d", status)
			}
			break
		}
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if snapshot := s.tracker().snapshot(); snapshot.p99ExecMS != nil || snapshot.queueDepth != 0 {
		t.Fatalf("interactive session counted as exec latency: %+v", snapshot)
	}
}
