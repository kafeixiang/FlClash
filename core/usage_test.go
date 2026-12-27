package core

import (
	"encoding/json"
	"net/netip"
	"testing"
	"time"

	"github.com/metacubex/mihomo/common/atomic"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

type fakeUsageTracker struct {
	C.Connection
	info *statistic.TrackerInfo
}

func (f *fakeUsageTracker) ID() string {
	return f.info.UUID.String()
}

func (f *fakeUsageTracker) Info() *statistic.TrackerInfo {
	return f.info
}

func (f *fakeUsageTracker) Close() error {
	return nil
}

func newFakeUsageTracker(host string, dstIP string, process string, chain ...string) *fakeUsageTracker {
	meta := &C.Metadata{
		Host:    host,
		Process: process,
	}
	if dstIP != "" {
		meta.DstIP = netip.MustParseAddr(dstIP)
	}
	return &fakeUsageTracker{
		info: &statistic.TrackerInfo{
			UUID:          newTestUUID(),
			Metadata:      meta,
			UploadTotal:   atomic.NewInt64(0),
			DownloadTotal: atomic.NewInt64(0),
			Start:         time.Now(),
			Chain:         C.Chain(chain),
		},
	}
}

var testUUIDSeq uint64

func newTestUUID() [16]byte {
	testUUIDSeq++
	var b [16]byte
	b[15] = byte(testUUIDSeq)
	b[14] = byte(testUUIDSeq >> 8)
	return b
}

func TestUsageRecorderTakeAckAndStop(t *testing.T) {
	now := time.Date(2026, 12, 27, 10, 22, 30, 0, time.UTC)
	open := map[string]bool{}
	rec := newUsageRecorder()
	rec.now = func() time.Time { return now }
	rec.isOpen = func(id string) bool { return open[id] }
	rec.seed = nil
	defer rec.stop()

	// Initial take enables recording and returns empty batch (id = 0).
	first := rec.take()
	if first.ID != 0 || len(first.Entries) != 0 {
		t.Fatalf("expected empty initial batch, got %+v", first)
	}

	proxyConn := newFakeUsageTracker("www.google.co.uk.", "", "com.android.chrome", "HK-01", "Proxy")
	directConn := newFakeUsageTracker("", "1.1.1.1", "curl", "DIRECT")
	open[proxyConn.ID()] = true
	open[directConn.ID()] = true

	rec.observe(proxyConn)
	rec.observe(directConn)

	proxyConn.info.UploadTotal.Add(100)
	proxyConn.info.DownloadTotal.Add(500)
	directConn.info.UploadTotal.Add(40)
	directConn.info.DownloadTotal.Add(80)

	batch1 := rec.take()
	if batch1.ID == 0 {
		t.Fatalf("expected non-zero batch id")
	}
	if len(batch1.Entries) != 2 {
		t.Fatalf("expected 2 entries, got %+v", batch1.Entries)
	}
	wantSlot := time.Date(2026, 12, 27, 10, 15, 0, 0, time.UTC).UnixMilli()
	byHost := map[string]UsageEntry{}
	for _, entry := range batch1.Entries {
		byHost[entry.Host] = entry
	}
	g := byHost["www.google.co.uk"]
	if g.Slot != wantSlot || g.App != "com.android.chrome" || g.Domain != "google.co.uk" || g.Node != "HK-01" || g.Direct || g.Up != 100 || g.Down != 500 {
		t.Fatalf("unexpected proxy entry: %+v", g)
	}
	d := byHost["1.1.1.1"]
	if d.Slot != wantSlot || d.App != "curl" || d.Domain != "" || d.Node != "DIRECT" || !d.Direct || d.Up != 40 || d.Down != 80 {
		t.Fatalf("unexpected direct entry: %+v", d)
	}

	// Unacknowledged take must return the exact same batch idempotently.
	proxyConn.info.DownloadTotal.Add(250)
	retry := rec.take()
	if retry.ID != batch1.ID || len(retry.Entries) != len(batch1.Entries) {
		t.Fatalf("expected idempotent retry batch %d, got %+v", batch1.ID, retry)
	}

	// Wrong ack id must not clear in-flight batch.
	rec.ack(batch1.ID + 99)
	if still := rec.take(); still.ID != batch1.ID {
		t.Fatalf("wrong ack cleared in-flight batch")
	}

	// Valid ack allows taking the newly accumulated delta, even after close.
	rec.ack(batch1.ID)
	open[proxyConn.ID()] = false
	now = now.Add(20 * time.Minute)
	batch2 := rec.take()
	if batch2.ID <= batch1.ID {
		t.Fatalf("expected monotonic batch id > %d, got %d", batch1.ID, batch2.ID)
	}
	if len(batch2.Entries) != 1 || batch2.Entries[0].Down != 250 || batch2.Entries[0].Up != 0 {
		t.Fatalf("expected final delta 250 down, got %+v", batch2.Entries)
	}
	wantSlot2 := time.Date(2026, 12, 27, 10, 30, 0, 0, time.UTC).UnixMilli()
	if batch2.Entries[0].Slot != wantSlot2 {
		t.Fatalf("expected slot %d, got %d", wantSlot2, batch2.Entries[0].Slot)
	}

	// Stop clears recording and state.
	rec.stop()
	if rec.enabled.Load() {
		t.Fatalf("expected recording disabled after stop")
	}
}

func TestUsageRPCHandlers(t *testing.T) {
	defer currentUsage.stop()

	resp := handleMethodCall(&MethodCall{ID: "u1", Method: usageTakeMethod})
	var parsed struct {
		Result UsageBatch   `json:"result"`
		Error  *MethodError `json:"error"`
	}
	if err := json.Unmarshal(resp, &parsed); err != nil {
		t.Fatalf("unmarshal take response: %v", err)
	}
	if parsed.Error != nil {
		t.Fatalf("usage.take failed: %+v", parsed.Error)
	}

	ackResp := handleMethodCall(&MethodCall{
		ID:        "u2",
		Method:    usageAckMethod,
		Arguments: json.RawMessage(`{"id":123}`),
	})
	var ackParsed struct {
		Error *MethodError `json:"error"`
	}
	if err := json.Unmarshal(ackResp, &ackParsed); err != nil || ackParsed.Error != nil {
		t.Fatalf("usage.ack failed: %s", string(ackResp))
	}

	stopResp := handleMethodCall(&MethodCall{ID: "u3", Method: usageStopMethod})
	var stopParsed struct {
		Error *MethodError `json:"error"`
	}
	if err := json.Unmarshal(stopResp, &stopParsed); err != nil || stopParsed.Error != nil {
		t.Fatalf("usage.stop failed: %s", string(stopResp))
	}
}
