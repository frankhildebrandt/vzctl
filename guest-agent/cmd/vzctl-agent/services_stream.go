package main

import (
	"context"
	"encoding/binary"
	"io"
	"net/http"

	"github.com/frankhildebrandt/vzctl/guest-agent/journald"
)

func prepareServiceStream(ctx context.Context, req request, registry *serviceRegistry) (response, *http.Response) {
	params, service, journaldUnit, errResp := parseServiceHTTP(req, registry)
	if errResp != nil {
		return *errResp, nil
	}
	if journaldUnit != "" {
		body, err := journald.OpenSSE(ctx, journaldUnit, params.Path)
		if err != nil {
			return errorResponse(req.ID, "internal", err.Error(), nil), nil
		}
		return successResponse(req.ID, map[string]any{
			"upgraded":     true,
			"status":       200,
			"content_type": "text/event-stream",
			"name":         journaldUnit,
			"kind":         "journald",
		}), &http.Response{
			StatusCode: 200,
			Header:     http.Header{"Content-Type": {"text/event-stream"}},
			Body:       body,
		}
	}
	httpReq, err := buildServiceRequest(ctx, service.URL, params)
	if err != nil {
		return errorResponse(req.ID, "proto", err.Error(), nil), nil
	}
	httpClient := &http.Client{}
	resp, err := httpClient.Do(httpReq)
	if err != nil {
		return errorResponse(req.ID, "internal", "upstream request failed", nil), nil
	}
	return successResponse(req.ID, map[string]any{
		"upgraded":     true,
		"status":       resp.StatusCode,
		"content_type": resp.Header.Get("Content-Type"),
		"name":         service.Name,
		"kind":         service.Kind,
	}), resp
}

func pipeHTTPStream(writer *responseWriter, resp *http.Response) error {
	defer resp.Body.Close()
	buf := make([]byte, 32*1024)
	for {
		n, err := resp.Body.Read(buf)
		if n > 0 {
			if writeErr := writer.writeMux(muxStdout, buf[:n]); writeErr != nil {
				return writeErr
			}
		}
		if err == io.EOF {
			return writer.writeMux(muxExit, muxExitPayload(0))
		}
		if err != nil {
			_ = writer.writeMux(muxExit, muxExitPayload(1))
			return err
		}
	}
}

// muxExitPayload encodes an exit status as i32 little-endian (spec: mux type
// 0x05). Agents before 0.1.8 sent ASCII "0"/"1" for services.stream;
// hosts accept both.
func muxExitPayload(status int32) []byte {
	payload := make([]byte, 4)
	binary.LittleEndian.PutUint32(payload, uint32(status))
	return payload
}
