package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"net"
	"os/exec"
	"strings"
	"testing"
	"time"
)

func TestEncodeResponseTruncatesByEncodedSize(t *testing.T) {
	// Control bytes encode as \u0001 (6 bytes each): 2×256 KiB raw becomes
	// ~3 MiB of JSON, well above maxFrameSize.
	raw := strings.Repeat("\x01", maxExecStream)
	resp := successResponse("exec-big", map[string]any{
		"exit": 0, "stdout": raw, "stderr": raw, "truncated": false,
	})
	payload, err := encodeResponse(resp)
	if err != nil {
		t.Fatal(err)
	}
	if len(payload) > maxFrameSize {
		t.Fatalf("payload %d exceeds frame limit", len(payload))
	}
	var got response
	if err := json.Unmarshal(payload, &got); err != nil {
		t.Fatal(err)
	}
	result := got.Result.(map[string]any)
	if result["truncated"] != true || result["exit"] != float64(0) {
		t.Fatalf("result = %#v", result["truncated"])
	}
	if len(result["stdout"].(string))+len(result["stderr"].(string)) >= 2*maxExecStream {
		t.Fatal("output was not shortened")
	}
}

func TestEncodeResponseTruncatesBase64OnQuantum(t *testing.T) {
	big := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0xff}, maxFrameSize))
	payload, err := encodeResponse(successResponse("http-1", map[string]any{"body_b64": big}))
	if err != nil || len(payload) > maxFrameSize {
		t.Fatalf("len=%d err=%v", len(payload), err)
	}
	var got response
	_ = json.Unmarshal(payload, &got)
	body := got.Result.(map[string]any)["body_b64"].(string)
	if _, err := base64.StdEncoding.DecodeString(body); err != nil {
		t.Fatalf("truncated base64 must still decode: %v", err)
	}
}

func TestEncodeResponseFallsBackToInternalError(t *testing.T) {
	resp := successResponse("list-1", map[string]any{"units": strings.Repeat("u", maxFrameSize)})
	payload, err := encodeResponse(resp)
	if err != nil {
		t.Fatal(err)
	}
	var got response
	if err := json.Unmarshal(payload, &got); err != nil {
		t.Fatal(err)
	}
	if got.OK || got.Error == nil || got.Error.Code != "internal" || got.Error.Details["truncated"] != true {
		t.Fatalf("got %#v", got)
	}
}

func TestEncodeResponseDoesNotEscapeHTML(t *testing.T) {
	payload, err := encodeResponse(successResponse("x", map[string]any{"stdout": "<a&b>"}))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(payload, []byte(`"<a&b>"`)) || bytes.HasSuffix(payload, []byte("\n")) {
		t.Fatalf("payload = %s", payload)
	}
}

func TestExecBase64OutputIsLossless(t *testing.T) {
	req := request{
		V: 1, ID: "exec-b64", Method: "exec",
		Params: json.RawMessage(`{"cmd":["/bin/sh","-c","printf '\\377\\000ok'; printf '\\376' >&2"],"output_encoding":"base64"}`),
	}
	got := handleRequest(context.Background(), req)
	if !got.OK {
		t.Fatalf("response = %#v", got.Error)
	}
	result := got.Result.(map[string]any)
	if _, legacy := result["stdout"]; legacy {
		t.Fatal("base64 mode must not emit stdout")
	}
	stdout, _ := base64.StdEncoding.DecodeString(result["stdout_b64"].(string))
	stderr, _ := base64.StdEncoding.DecodeString(result["stderr_b64"].(string))
	if !bytes.Equal(stdout, []byte{0xff, 0x00, 'o', 'k'}) || !bytes.Equal(stderr, []byte{0xfe}) {
		t.Fatalf("stdout=%v stderr=%v", stdout, stderr)
	}

	bad := request{
		V: 1, ID: "exec-bad", Method: "exec",
		Params: json.RawMessage(`{"cmd":["/bin/true"],"output_encoding":"hex"}`),
	}
	if got := handleRequest(context.Background(), bad); got.OK || got.Error.Code != "proto" {
		t.Fatalf("invalid encoding response = %#v", got)
	}
}

func TestExecReturnsWhenGrandchildHoldsPipes(t *testing.T) {
	req := request{
		V: 1, ID: "exec-daemon", Method: "exec",
		Params: json.RawMessage(`{"cmd":["/bin/sh","-c","(sleep 4 &) ; printf done"],"timeout_ms":20000}`),
	}
	started := time.Now()
	got := handleRequest(context.Background(), req)
	if time.Since(started) > 3500*time.Millisecond {
		t.Fatal("exec waited for grandchild pipe EOF instead of WaitDelay")
	}
	if !got.OK || got.Result.(map[string]any)["stdout"] != "done" {
		t.Fatalf("response = %#v %#v", got.Result, got.Error)
	}
}

func TestTTYExitStatusMapsSignals(t *testing.T) {
	command := exec.Command("/bin/sh", "-c", "kill -TERM $$")
	err := command.Run()
	if status := ttyExitStatus(err, command.ProcessState); status != 128+15 {
		t.Fatalf("status = %d", status)
	}
	command = exec.Command("/bin/sh", "-c", "exit 3")
	err = command.Run()
	if status := ttyExitStatus(err, command.ProcessState); status != 3 {
		t.Fatalf("status = %d", status)
	}
	if status := ttyExitStatus(nil, nil); status != 0 {
		t.Fatalf("status = %d", status)
	}
}

func TestMuxExitPayloadIsI32LE(t *testing.T) {
	payload := muxExitPayload(1)
	if len(payload) != 4 || int32(binary.LittleEndian.Uint32(payload)) != 1 {
		t.Fatalf("payload = %v", payload)
	}
}

func TestHandshakeDeadlineClosesIdleConnection(t *testing.T) {
	previous := handshakeTimeout
	handshakeTimeout = 50 * time.Millisecond
	defer func() { handshakeTimeout = previous }()
	client, agent := net.Pipe()
	defer client.Close()
	done := make(chan error, 1)
	go func() { done <- (&server{token: []byte("t")}).serveConn(agent) }()
	select {
	case err := <-done:
		var netErr net.Error
		if !errors.As(err, &netErr) || !netErr.Timeout() {
			t.Fatalf("err = %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("unauthenticated connection was not closed")
	}
}

func FuzzReadFrame(f *testing.F) {
	f.Add([]byte{2, 0, 0, 0, '{', '}'})
	f.Add([]byte{0, 0, 0, 0})
	f.Add([]byte{0xff, 0xff, 0xff, 0xff})
	f.Fuzz(func(t *testing.T, data []byte) {
		payload, err := readFrame(bytes.NewReader(data))
		if err == nil && (len(payload) == 0 || len(payload) > maxFrameSize) {
			t.Fatalf("accepted invalid frame of %d bytes", len(payload))
		}
	})
}

func FuzzDecodeRequest(f *testing.F) {
	f.Add([]byte(`{"v":1,"id":"a","method":"ping","params":{}}`))
	f.Add([]byte(`{"v":1,"id":"","method":"ping","params":{}}`))
	f.Add([]byte(`{"v":1,"id":"a","method":"pïng","params":[]}`))
	f.Add([]byte(`{} {}`))
	f.Fuzz(func(t *testing.T, data []byte) {
		req, err := decodeRequest(data)
		if err != nil {
			return
		}
		if req.ID == "" || len(req.ID) > maxIDBytes || req.Method == "" || !isASCII(req.Method) {
			t.Fatalf("accepted invalid envelope %#v", req)
		}
		// Every accepted request must produce an encodable bounded response.
		if req.Method == "ping" || req.Method == "version" {
			payload, err := encodeResponse(handleRequest(context.Background(), req))
			if err != nil || len(payload) > maxFrameSize {
				t.Fatalf("response len=%d err=%v", len(payload), err)
			}
		}
	})
}

func FuzzReadMuxFrame(f *testing.F) {
	f.Add([]byte{muxStdin, 1, 0, 0, 0, 'x'})
	f.Add([]byte{muxResize, 4, 0, 0, 0, 80, 0, 24, 0})
	f.Add([]byte{muxExit, 0xff, 0xff, 0xff, 0xff})
	f.Fuzz(func(t *testing.T, data []byte) {
		frameType, payload, err := readMuxFrame(bytes.NewReader(data))
		if err != nil {
			return
		}
		if len(payload) > maxMuxFrame {
			t.Fatalf("accepted %d byte payload", len(payload))
		}
		var buffer bytes.Buffer
		if err := writeMuxFrame(&buffer, frameType, payload); err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(buffer.Bytes(), data[:5+len(payload)]) {
			t.Fatal("mux frame does not round-trip")
		}
	})
}
