package core

import (
	"context"
	"encoding/json"
	"net"
	"net/netip"
	"strings"
	"sync"
	"time"

	"github.com/gofrs/uuid/v5"
	"github.com/metacubex/mihomo/common/atomic"
	"github.com/metacubex/mihomo/common/utils"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

type mitmConnTiming struct {
	Accepted  time.Time `json:"accepted"`
	Decrypted *int64    `json:"decrypted,omitempty"`
}

type mitmConnAnnotation struct {
	mitm        bool
	mitmRefused bool
	timing      *mitmConnTiming
}

var mitmConnAnnotations sync.Map // map[string]mitmConnAnnotation

func setMitmConnAnnotation(id string, ann mitmConnAnnotation) {
	if id != "" {
		mitmConnAnnotations.Store(id, ann)
	}
}

func getMitmConnAnnotation(id string) (mitmConnAnnotation, bool) {
	if id == "" {
		return mitmConnAnnotation{}, false
	}
	v, ok := mitmConnAnnotations.Load(id)
	if !ok {
		return mitmConnAnnotation{}, false
	}
	return v.(mitmConnAnnotation), true
}

func deleteMitmConnAnnotation(id string) {
	if id != "" {
		mitmConnAnnotations.Delete(id)
	}
}

// mitmMetadataJSON serializes Mihomo's C.Metadata with upstream Concord's
// `mitm` and `mitmRefused` flags injected without modifying Clash.Meta.
func marshalMetadataWithMitm(meta *C.Metadata, mitm, mitmRefused bool) ([]byte, error) {
	raw, err := json.Marshal(meta)
	if err != nil {
		return nil, err
	}
	if !mitm && !mitmRefused {
		return raw, nil
	}
	var m map[string]json.RawMessage
	if err := json.Unmarshal(raw, &m); err != nil {
		return raw, nil
	}
	if mitm {
		m["mitm"] = json.RawMessage("true")
	}
	if mitmRefused {
		m["mitmRefused"] = json.RawMessage("true")
	}
	return json.Marshal(m)
}

// mitmTracker registers a decrypted client connection in Mihomo's
// statistic.DefaultManager so it appears in Connections with `mitm: true`,
// real upload/download bytes, and a 1-to-1 UUID matching its HTTP exchanges.
type mitmTracker struct {
	info    *statistic.TrackerInfo
	manager *statistic.Manager
	closeFn func() error
	direct  bool
	mu      sync.Mutex
	closed  bool
}

func newMitmTracker(meta *C.Metadata, accepted time.Time, decryptedAt time.Time, closeFn func() error) *mitmTracker {
	id := utils.NewUUIDV4()
	metaCopy := &C.Metadata{}
	if meta != nil {
		*metaCopy = *meta
	}
	info := &statistic.TrackerInfo{
		UUID:          id,
		Metadata:      metaCopy,
		UploadTotal:   atomic.NewInt64(0),
		DownloadTotal: atomic.NewInt64(0),
		Start:         accepted,
		Chain:         C.Chain{"MITM"},
		Rule:          "MITM",
		RulePayload:   metaCopy.Host,
	}
	var decUs *int64
	if !decryptedAt.IsZero() {
		us := decryptedAt.Sub(accepted).Microseconds()
		if us < 0 {
			us = 0
		}
		decUs = &us
	}
	setMitmConnAnnotation(id.String(), mitmConnAnnotation{
		mitm: true,
		timing: &mitmConnTiming{
			Accepted:  accepted,
			Decrypted: decUs,
		},
	})
	tr := &mitmTracker{
		info:    info,
		manager: statistic.DefaultManager,
		closeFn: closeFn,
		direct:  false,
	}
	tr.manager.Join(tr)
	return tr
}

func (t *mitmTracker) ID() string {
	return t.info.UUID.String()
}

func (t *mitmTracker) Info() *statistic.TrackerInfo {
	return t.info
}

func (t *mitmTracker) Chains() C.Chain {
	return t.info.Chain
}

func (t *mitmTracker) ProviderChains() C.Chain {
	return t.info.ProviderChain
}

func (t *mitmTracker) AppendToChains(adapter C.ProxyAdapter) {
	t.info.Chain = append(t.info.Chain, adapter.Name())
}

func (t *mitmTracker) RemoteDestination() string {
	if t.info != nil && t.info.Metadata != nil {
		return t.info.Metadata.RemoteAddress()
	}
	return ""
}

func (t *mitmTracker) UpdateRoute(route *MitmRoute, direct bool) {
	if route == nil {
		return
	}
	t.mu.Lock()
	t.direct = direct
	if route.Rule != "" {
		t.info.Rule = route.Rule
		t.info.RulePayload = route.RulePayload
	}
	if len(route.Chains) > 0 {
		t.info.Chain = append(C.Chain(nil), route.Chains...)
	}
	t.mu.Unlock()
}

func (t *mitmTracker) AddUpload(n int64) {
	if n <= 0 {
		return
	}
	t.mu.Lock()
	direct := t.direct
	t.mu.Unlock()
	t.info.UploadTotal.Add(n)
	t.manager.PushUploaded(direct, n)
}

func (t *mitmTracker) AddDownload(n int64) {
	if n <= 0 {
		return
	}
	t.mu.Lock()
	direct := t.direct
	t.mu.Unlock()
	t.info.DownloadTotal.Add(n)
	t.manager.PushDownloaded(direct, n)
}

func (t *mitmTracker) Close() error {
	t.mu.Lock()
	if t.closed {
		t.mu.Unlock()
		return nil
	}
	t.closed = true
	fn := t.closeFn
	t.mu.Unlock()

	t.manager.Leave(t)
	// Keep annotation briefly for final snapshot/traffic flush, then clean up.
	id := t.ID()
	time.AfterFunc(15*time.Second, func() {
		deleteMitmConnAnnotation(id)
	})
	if fn != nil {
		return fn()
	}
	return nil
}

// countingConn attributes client<->MITM byte flow directly to the mitmTracker.
type countingConn struct {
	net.Conn
	tracker *mitmTracker
}

func (c *countingConn) Read(p []byte) (int, error) {
	n, err := c.Conn.Read(p)
	if n > 0 && c.tracker != nil {
		c.tracker.AddUpload(int64(n))
	}
	return n, err
}

func (c *countingConn) Write(p []byte) (int, error) {
	n, err := c.Conn.Write(p)
	if n > 0 && c.tracker != nil {
		c.tracker.AddDownload(int64(n))
	}
	return n, err
}

// emitMitmRefusedConnection records a failed connection with `mitmRefused: true`
// when a client rejects the MITM leaf certificate (e.g. SSL pinning or untrusted CA).
func emitMitmRefusedConnection(meta *C.Metadata, accepted time.Time, err error) {
	if !hasEventListener() || meta == nil {
		return
	}
	metaCopy := *meta
	req := &FailedRequest{
		Id:          uuid.Must(uuid.NewV4()).String(),
		Metadata:    &metaCopy,
		MitmRefused: true,
		Start:       accepted,
		Chains:      []string{"MITM"},
		Rule:        "MITM",
		RulePayload: metaCopy.Host,
		ClosedAt:    time.Now(),
		Failure: RequestFailure{
			Kind:    FailureHandshake,
			Message: err.Error(),
		},
	}
	sendMessage(RequestMessage, req)
}

func isClientCertRefusalError(err error) bool {
	if err == nil {
		return false
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "remote error: tls:") ||
		strings.Contains(msg, "bad certificate") ||
		strings.Contains(msg, "unknown certificate") ||
		strings.Contains(msg, "certificate unknown") ||
		strings.Contains(msg, "unknown ca") ||
		strings.Contains(msg, "unrecognized name")
}

// resolveMitmProxyAndRule resolves the Mihomo outbound proxy and matched rule
// for an upstream host:port without creating a duplicate tracker in DefaultManager.
func resolveMitmProxyAndRule(host string, port int, orig *C.Metadata) (C.Proxy, *C.Metadata, *MitmRoute, bool) {
	proxies := tunnel.Proxies()
	if len(proxies) == 0 {
		return nil, nil, nil, false
	}
	meta := &C.Metadata{
		NetWork: C.TCP,
		Type:    C.INNER,
		DstPort: uint16(port),
	}
	if ip, err := netip.ParseAddr(host); err == nil {
		meta.DstIP = ip.Unmap()
	} else {
		meta.Host = host
	}
	if orig != nil {
		meta.Process = orig.Process
		meta.ProcessPath = orig.ProcessPath
		meta.Uid = orig.Uid
		meta.SrcIP = orig.SrcIP
		meta.SrcPort = orig.SrcPort
	}

	var matchedProxy C.Proxy
	var route *MitmRoute
	switch tunnel.Mode() {
	case tunnel.Direct:
		matchedProxy = proxies["DIRECT"]
		route = &MitmRoute{Rule: "DIRECT", Chains: []string{"DIRECT"}}
	case tunnel.Global:
		matchedProxy = proxies["GLOBAL"]
		if matchedProxy != nil {
			route = &MitmRoute{Rule: "GLOBAL", Chains: chainsOf(matchedProxy, meta)}
		}
	default: // Rule
		for _, r := range tunnel.Rules() {
			if matched, adapter := r.Match(meta, C.RuleMatchHelper{}); matched {
				if p, ok := proxies[adapter]; ok {
					matchedProxy = p
					route = &MitmRoute{
						Rule:        r.RuleType().String(),
						RulePayload: r.Payload(),
						Chains:      chainsOf(p, meta),
					}
					break
				}
			}
		}
		if matchedProxy == nil {
			matchedProxy = proxies["DIRECT"]
			route = &MitmRoute{Rule: "MATCH", Chains: []string{"DIRECT"}}
		}
	}
	if matchedProxy == nil {
		return nil, meta, route, false
	}
	isDirect := matchedProxy.Type() == C.Direct
	if route != nil && len(route.Chains) > 0 && strings.EqualFold(route.Chains[0], "DIRECT") {
		isDirect = true
	}
	return matchedProxy, meta, route, isDirect
}

func dialUpstreamViaProxy(ctx context.Context, proxy C.Proxy, meta *C.Metadata) (net.Conn, error) {
	return proxy.DialContext(ctx, meta)
}
