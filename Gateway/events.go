package main

import (
	"bytes"
	"encoding/json"
	"os"
	"strings"
	"time"
)

// Metadata only. Drop events under load instead of stalling the gateway.
type event struct {
	Kind   string
	Target string
	Result string
}

var events = make(chan event, 256)

func emit(kind, target, result string) {
	select {
	case events <- event{kind, target, result}:
	default:
	}
}

func logEvents() {
	var batch bytes.Buffer
	enc := json.NewEncoder(&batch)
	for range time.Tick(150 * time.Millisecond) {
		count := len(events)
		if count == 0 {
			continue
		}
		batch.Reset()
		for i := 0; i < count; i++ {
			if enc.Encode(<-events) != nil {
				return
			}
		}
		if _, err := os.Stderr.Write(batch.Bytes()); err != nil {
			return
		}
	}
}

// Read only ordinary uncompressed question names. No recursive pointers.
func queryName(packet []byte) string {
	if len(packet) < 12 {
		return "—"
	}
	pos := 12
	var labels []string
	for pos < len(packet) && pos < 268 {
		n := int(packet[pos])
		pos++
		if n == 0 {
			return strings.Join(labels, ".")
		}
		if n > 63 || n+pos > len(packet) {
			break
		}
		for _, c := range packet[pos : pos+n] {
			if c < 33 || c > 126 {
				return "—"
			}
		}
		labels = append(labels, string(packet[pos:pos+n]))
		pos += n
	}
	return "—"
}
