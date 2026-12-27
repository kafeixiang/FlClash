package core

import (
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/tunnel/statistic"
	"golang.org/x/net/publicsuffix"
)

const (
	usageSlotMillis     = int64(15 * time.Minute / time.Millisecond)
	usageSampleInterval = time.Second
	usageMaxPendingKeys = 20000
)

type UsageAckParams struct {
	ID int64 `json:"id"`
}

type UsageEntry struct {
	Slot   int64  `json:"slot"`
	App    string `json:"app"`
	Domain string `json:"domain"`
	Host   string `json:"host"`
	Node   string `json:"node"`
	Direct bool   `json:"direct"`
	Up     int64  `json:"up"`
	Down   int64  `json:"down"`
}

type UsageBatch struct {
	ID      int64        `json:"id"`
	Entries []UsageEntry `json:"entries"`
}

type usageKey struct {
	slot   int64
	app    string
	domain string
	host   string
	node   string
	direct bool
}

type usageTotals struct {
	up   int64
	down int64
}

type trackedUsageConn struct {
	tracker  statistic.Tracker
	app      string
	domain   string
	host     string
	node     string
	direct   bool
	lastUp   int64
	lastDown int64
	// The tracker is announced before the manager stores it, so missing from
	// the manager on the first tick means it may still be opening.
	fresh bool
}

type usageRecorder struct {
	enabled atomic.Bool

	mu       sync.Mutex
	tracked  map[string]*trackedUsageConn
	pending  map[usageKey]usageTotals
	inFlight *UsageBatch
	lastID   int64
	stopCh   chan struct{}

	now    func() time.Time
	isOpen func(id string) bool
	seed   func(visit func(statistic.Tracker))
}

func newUsageRecorder() *usageRecorder {
	return &usageRecorder{
		tracked: map[string]*trackedUsageConn{},
		pending: map[usageKey]usageTotals{},
		now:     time.Now,
		isOpen: func(id string) bool {
			return statistic.DefaultManager.Get(id) != nil
		},
		seed: func(visit func(statistic.Tracker)) {
			statistic.DefaultManager.Range(func(c statistic.Tracker) bool {
				visit(c)
				return true
			})
		},
	}
}

var currentUsage = newUsageRecorder()

func observeUsageTracker(tracker statistic.Tracker) {
	if !currentUsage.enabled.Load() {
		return
	}
	currentUsage.observe(tracker)
}

func handleTakeUsage() UsageBatch {
	return currentUsage.take()
}

func handleAckUsage(params UsageAckParams) {
	currentUsage.ack(params.ID)
}

func handleStopUsage() {
	currentUsage.stop()
}

func (r *usageRecorder) observe(tracker statistic.Tracker) {
	if tracker == nil {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if !r.enabled.Load() {
		return
	}
	r.trackLocked(tracker, false)
}

func (r *usageRecorder) trackLocked(tracker statistic.Tracker, seedExisting bool) {
	id := tracker.ID()
	if _, exists := r.tracked[id]; exists {
		return
	}
	info := tracker.Info()
	if info == nil {
		return
	}
	app, domain, host, node, direct := extractUsageFields(info)
	var lastUp, lastDown int64
	if seedExisting {
		lastUp = info.UploadTotal.Load()
		lastDown = info.DownloadTotal.Load()
	}
	r.tracked[id] = &trackedUsageConn{
		tracker:  tracker,
		app:      app,
		domain:   domain,
		host:     host,
		node:     node,
		direct:   direct,
		lastUp:   lastUp,
		lastDown: lastDown,
		fresh:    !seedExisting,
	}
}

func (r *usageRecorder) startLocked() {
	if r.enabled.Load() {
		return
	}
	r.enabled.Store(true)
	if r.seed != nil {
		r.seed(func(c statistic.Tracker) {
			r.trackLocked(c, true)
		})
	}
	stopCh := make(chan struct{})
	r.stopCh = stopCh
	safeGo("usageSampler", func() {
		r.runSampler(stopCh)
	})
}

func (r *usageRecorder) runSampler(stopCh <-chan struct{}) {
	ticker := time.NewTicker(usageSampleInterval)
	defer ticker.Stop()
	for {
		select {
		case <-stopCh:
			return
		case <-ticker.C:
			r.mu.Lock()
			if !r.enabled.Load() {
				r.mu.Unlock()
				return
			}
			r.sampleLocked(r.now())
			r.mu.Unlock()
		}
	}
}

func (r *usageRecorder) sampleLocked(now time.Time) {
	slot := usageSlotOf(now)
	for id, conn := range r.tracked {
		info := conn.tracker.Info()
		if info != nil {
			up := info.UploadTotal.Load()
			down := info.DownloadTotal.Load()
			deltaUp := max(int64(0), up-conn.lastUp)
			deltaDown := max(int64(0), down-conn.lastDown)
			conn.lastUp = up
			conn.lastDown = down
			if deltaUp > 0 || deltaDown > 0 {
				key := usageKey{
					slot:   slot,
					app:    conn.app,
					domain: conn.domain,
					host:   conn.host,
					node:   conn.node,
					direct: conn.direct,
				}
				if cur, exists := r.pending[key]; exists || len(r.pending) < usageMaxPendingKeys {
					cur.up += deltaUp
					cur.down += deltaDown
					r.pending[key] = cur
				}
			}
		}
		if !conn.fresh && r.isOpen != nil && !r.isOpen(id) {
			delete(r.tracked, id)
		} else {
			conn.fresh = false
		}
	}
}

func (r *usageRecorder) take() UsageBatch {
	r.mu.Lock()
	defer r.mu.Unlock()

	if !r.enabled.Load() {
		r.startLocked()
	}
	if r.inFlight != nil {
		return *r.inFlight
	}

	now := r.now()
	r.sampleLocked(now)
	if len(r.pending) == 0 {
		return UsageBatch{ID: 0, Entries: []UsageEntry{}}
	}

	id := now.UTC().UnixMicro()
	if id <= r.lastID {
		id = r.lastID + 1
	}
	r.lastID = id

	entries := make([]UsageEntry, 0, len(r.pending))
	for key, totals := range r.pending {
		entries = append(entries, UsageEntry{
			Slot:   key.slot,
			App:    key.app,
			Domain: key.domain,
			Host:   key.host,
			Node:   key.node,
			Direct: key.direct,
			Up:     totals.up,
			Down:   totals.down,
		})
	}
	clear(r.pending)

	batch := UsageBatch{
		ID:      id,
		Entries: entries,
	}
	r.inFlight = &batch
	return batch
}

func (r *usageRecorder) ack(id int64) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.inFlight != nil && r.inFlight.ID == id {
		r.inFlight = nil
	}
}

func (r *usageRecorder) stop() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.enabled.Store(false)
	if r.stopCh != nil {
		close(r.stopCh)
		r.stopCh = nil
	}
	clear(r.tracked)
	clear(r.pending)
	r.inFlight = nil
}

func usageSlotOf(t time.Time) int64 {
	ms := t.UTC().UnixMilli()
	if ms < 0 {
		return 0
	}
	return (ms / usageSlotMillis) * usageSlotMillis
}

func extractUsageFields(info *statistic.TrackerInfo) (app, domain, host, node string, direct bool) {
	if info.Metadata != nil {
		app = strings.TrimSpace(info.Metadata.Process)
		rawHost := strings.ToLower(strings.TrimSuffix(strings.TrimSpace(info.Metadata.Host), "."))
		if rawHost == "" && info.Metadata.DstIP.IsValid() {
			rawHost = info.Metadata.DstIP.String()
		}
		host = rawHost
		domain = usageDomainOf(host)
	}
	if len(info.Chain) > 0 {
		node = strings.TrimSpace(info.Chain[0])
	}
	if node == "" || strings.EqualFold(node, "DIRECT") || strings.EqualFold(node, "PASS") {
		node = "DIRECT"
		direct = true
	}
	return app, domain, host, node, direct
}

func usageDomainOf(host string) string {
	if host == "" {
		return ""
	}
	if _, err := netip.ParseAddr(host); err == nil {
		return ""
	}
	if etld, err := publicsuffix.EffectiveTLDPlusOne(host); err == nil {
		return etld
	}
	return host
}
