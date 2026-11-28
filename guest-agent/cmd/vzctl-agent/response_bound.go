package main

import (
	"bytes"
	"encoding/json"
	"unicode/utf8"
)

// truncatableFields are result/details keys whose string payload may be cut
// to keep a response frame within maxFrameSize. Base64 fields are cut on a
// 4-character boundary so the prefix still decodes.
var truncatableFields = []string{"stdout", "stderr", "stdout_b64", "stderr_b64", "body_b64"}

const maxShrinkAttempts = 16

// marshalJSON encodes without HTML escaping (<, >, & stay literal) and without
// the trailing newline json.Encoder appends.
func marshalJSON(value any) ([]byte, error) {
	var buffer bytes.Buffer
	encoder := json.NewEncoder(&buffer)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(value); err != nil {
		return nil, err
	}
	return bytes.TrimSuffix(buffer.Bytes(), []byte("\n")), nil
}

// encodeResponse returns a JSON payload that never exceeds maxFrameSize.
// Oversized stdout/stderr/body fields are shortened by their encoded size and
// marked `truncated: true`; anything else oversized becomes an `internal`
// error that still carries `truncated: true`.
func encodeResponse(resp response) ([]byte, error) {
	payload, err := marshalJSON(resp)
	if err != nil {
		return nil, err
	}
	for attempt := 0; len(payload) > maxFrameSize && attempt < maxShrinkAttempts; attempt++ {
		if !shrinkResponse(&resp, len(payload)-maxFrameSize) {
			break
		}
		payload, err = marshalJSON(resp)
		if err != nil {
			return nil, err
		}
	}
	if len(payload) <= maxFrameSize {
		return payload, nil
	}
	return marshalJSON(errorResponse(resp.ID, "internal", "response exceeds frame limit", map[string]any{
		"truncated": true,
	}))
}

// shrinkResponse cuts the longest truncatable field by at least `excess`
// bytes. Each removed raw byte removes at least one encoded byte, so one step
// usually suffices; callers re-check and repeat.
func shrinkResponse(resp *response, excess int) bool {
	var fields map[string]any
	if resp.OK {
		fields, _ = resp.Result.(map[string]any)
	} else if resp.Error != nil {
		fields = resp.Error.Details
	}
	if fields == nil {
		return false
	}
	longestKey := ""
	longestLen := 0
	for _, key := range truncatableFields {
		if value, ok := fields[key].(string); ok && len(value) > longestLen {
			longestKey, longestLen = key, len(value)
		}
	}
	if longestKey == "" {
		return false
	}
	value := fields[longestKey].(string)
	// Small safety margin for the added `truncated` flag and escaping noise.
	keep := len(value) - excess - 64
	if keep < 0 {
		keep = 0
	}
	if isBase64Field(longestKey) {
		keep -= keep % 4
	} else {
		for keep > 0 && !utf8.RuneStart(value[keep]) {
			keep--
		}
	}
	fields[longestKey] = value[:keep]
	fields["truncated"] = true
	return true
}

func isBase64Field(key string) bool {
	return len(key) > 4 && key[len(key)-4:] == "_b64"
}
