package journald

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// fakeSudo answers snapshots and leaves a follower that no signal to the
// direct child reaches, like journalctl behind sudo.
const fakeSudo = `#!/bin/sh
case " $* " in
  *" -f "*) sleep 60 & wait ;;
  *) echo '{"MESSAGE":"first","PRIORITY":"6"}' ;;
esac
`

func TestWriteSSEStopsWithItsContext(t *testing.T) {
	tools := t.TempDir()
	if err := os.WriteFile(filepath.Join(tools, "sudo"), []byte(fakeSudo), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", tools+":"+os.Getenv("PATH"))
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	reader, writer := io.Pipe()
	done := make(chan error, 1)
	go func() {
		err := writeSSE(ctx, writer, "app.service", Query{})
		_ = writer.CloseWithError(err)
		done <- err
	}()
	var received strings.Builder
	buf := make([]byte, 1024)
	for !strings.Contains(received.String(), "event: line") {
		n, err := reader.Read(buf)
		if err != nil {
			t.Fatal(err)
		}
		received.Write(buf[:n])
	}
	go func() { _, _ = io.Copy(io.Discard, reader) }()
	time.Sleep(200 * time.Millisecond)
	cancel()
	select {
	case <-done:
	case <-time.After(10 * time.Second):
		t.Fatal("log follower survived its cancelled context")
	}
}
