package core

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/component/ca"
	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/dns"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"

	"github.com/metacubex/tailscale/client/tailscale"
	"github.com/metacubex/tailscale/ipn"
	"github.com/metacubex/tailscale/ipn/ipnstate"
	"github.com/metacubex/tailscale/tailcfg"
	"github.com/metacubex/tailscale/tsnet"
	D "github.com/miekg/dns"
)

const (
	tailscaleOutboundName = "TAILSCALE"
	tailnetStateDirName   = "tailscale"
	tailnetStateFileName  = "tailscaled.state"
	tailnetRegHashFile    = "registration.sha256"
)

type TailscaleInboundParams struct {
	TCP []int `json:"tcp,omitempty"`
	UDP []int `json:"udp,omitempty"`
}

type TailscaleParams struct {
	Enable                 bool                   `json:"enable"`
	Hostname               string                 `json:"hostname,omitempty"`
	AuthKey                string                 `json:"auth-key,omitempty"`
	ControlURL             string                 `json:"control-url,omitempty"`
	Ephemeral              bool                   `json:"ephemeral,omitempty"`
	AcceptRoutes           bool                   `json:"accept-routes,omitempty"`
	ExitNode               string                 `json:"exit-node,omitempty"`
	ExitNodeAllowLANAccess bool                   `json:"exit-node-allow-lan-access,omitempty"`
	DialerProxy            string                 `json:"dialer-proxy,omitempty"`
	Inbound                TailscaleInboundParams `json:"inbound,omitempty"`
}

func (p TailscaleParams) identityEqual(other TailscaleParams) bool {
	return p.Hostname == other.Hostname &&
		p.AuthKey == other.AuthKey &&
		p.ControlURL == other.ControlURL &&
		p.Ephemeral == other.Ephemeral &&
		p.DialerProxy == other.DialerProxy
}

func (p TailscaleParams) prefsEqual(other TailscaleParams) bool {
	return p.AcceptRoutes == other.AcceptRoutes &&
		p.ExitNode == other.ExitNode &&
		p.ExitNodeAllowLANAccess == other.ExitNodeAllowLANAccess
}

func (p TailscaleParams) registrationHash() string {
	h := sha256.New()
	_, _ = fmt.Fprintf(h, "%s\x00%s\x00%t", p.ControlURL, p.AuthKey, p.Ephemeral)
	return hex.EncodeToString(h.Sum(nil))
}

// reconcileStateDir clears tailscaled.state only when the registration tuple
// (ControlURL, AuthKey, Ephemeral) changes, matching upstream re-registration
// semantics while preserving enrolled state across normal restarts.
func reconcileStateDir(stateDir string, params TailscaleParams, regChangedInSession bool) {
	want := params.registrationHash()
	hashPath := filepath.Join(stateDir, tailnetRegHashFile)
	storedBytes, err := os.ReadFile(hashPath)
	stored := strings.TrimSpace(string(storedBytes))
	if regChangedInSession || (err == nil && stored != "" && stored != want) {
		statePath := filepath.Join(stateDir, tailnetStateFileName)
		if rmErr := os.Remove(statePath); rmErr != nil && !errors.Is(rmErr, os.ErrNotExist) {
			log.Warnln("[Tailnet] remove stale state failed: %v", rmErr)
		} else {
			log.Infoln("[Tailnet] registration changed; cleared persisted node state")
		}
	}
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		log.Warnln("[Tailnet] create state dir failed: %v", err)
		return
	}
	if stored != want {
		if err := os.WriteFile(hashPath, []byte(want+"\n"), 0o600); err != nil {
			log.Warnln("[Tailnet] write registration hash failed: %v", err)
		}
	}
}

type MeshPeer struct {
	ID         string   `json:"id"`
	Name       string   `json:"name"`
	DNSName    string   `json:"dnsName"`
	Addrs      []string `json:"addrs"`
	OS         string   `json:"os"`
	Online     bool     `json:"online"`
	ExitOption bool     `json:"exitOption"`
	LastSeen   int64    `json:"lastSeen"`
	KeyExpiry  int64    `json:"keyExpiry"`
	Routes     []string `json:"routes"`
	Rx         int64    `json:"rx"`
	Tx         int64    `json:"tx"`
}

type MeshLogin struct {
	State string `json:"state"`
	URL   string `json:"url,omitempty"`
	Error string `json:"error,omitempty"`
}

type MeshStatus struct {
	State    string     `json:"state"`
	Login    MeshLogin  `json:"login"`
	Error    string     `json:"error"`
	Name     string     `json:"name"`
	Own      *MeshPeer  `json:"own,omitempty"`
	ExitNode string     `json:"exitNode"`
	Peers    []MeshPeer `json:"peers"`
}

type MeshPingParams struct {
	Addr      string `json:"addr"`
	TimeoutMs int64  `json:"timeoutMs"`
}

type MeshPingResult struct {
	LatencyUs int64  `json:"latencyUs"`
	Path      string `json:"path"`
	Via       string `json:"via"`
}

func stoppedMeshStatus() MeshStatus {
	return MeshStatus{
		State: "stopped",
		Login: MeshLogin{State: "idle"},
		Peers: []MeshPeer{},
	}
}

type tailnetManager struct {
	mu sync.Mutex

	enabled        bool
	desired        TailscaleParams
	active         bool
	params         TailscaleParams
	hasStartedOnce bool
	lastRegHash    string
	prevAuthURL    string
	server         *tsnet.Server
	ctx            context.Context
	cancel         context.CancelFunc
	started        bool
	status         MeshStatus
	proxy          *tailnetProxy
	unregister     func()
	tcpInbound     map[int]net.Listener
	udpInbound     map[int]net.PacketConn
	inboundDone    chan struct{}
}

var managedTailnet = &tailnetManager{
	status:     stoppedMeshStatus(),
	tcpInbound: map[int]net.Listener{},
	udpInbound: map[int]net.PacketConn{},
}

// Configure stores the desired Tailscale settings and returns the Mihomo
// outbound proxy adapter without starting tsnet yet, so hub.ApplyConfig can
// install DNS resolvers and proxy groups first.
func (m *tailnetManager) Configure(params *TailscaleParams) C.Proxy {
	if params == nil || !params.Enable {
		m.mu.Lock()
		m.enabled = false
		m.desired = TailscaleParams{}
		m.mu.Unlock()
		m.Stop()
		return nil
	}
	next := *params
	next.Inbound.TCP = normalizePorts(next.Inbound.TCP)
	next.Inbound.UDP = normalizePorts(next.Inbound.UDP)

	m.mu.Lock()
	m.enabled = true
	m.desired = next
	if m.proxy == nil {
		proxy := newTailnetProxy(m, next.DialerProxy)
		dnsTransport := tailnetDNSTransport{manager: m}
		proxy.dnsResolver = dns.NewResolverFromClient(dnsTransport)
		m.proxy = proxy
		m.unregister = dns.RegisterTailscaleDnsClient(tailscaleOutboundName, dnsTransport)
	} else {
		m.proxy.dialerProxy = next.DialerProxy
	}
	proxy := m.proxy
	m.mu.Unlock()
	return adapter.NewProxy(proxy)
}

// SyncRunning reconciles the embedded tsnet runtime with whether listeners
// are running and with the latest Configure() parameters.
func (m *tailnetManager) SyncRunning(running bool) {
	m.mu.Lock()
	enabled := m.enabled
	next := m.desired
	if !enabled || !running {
		m.mu.Unlock()
		m.stopServer(!enabled)
		return
	}
	if m.active && m.server != nil && m.params.identityEqual(next) {
		prefsChanged := !m.params.prefsEqual(next)
		m.params = next
		server := m.server
		ctx := m.ctx
		started := m.started
		m.mu.Unlock()

		if started && prefsChanged {
			safeGo("tailnet.applyPrefs", func() {
				if err := m.applyRuntimePrefs(ctx, server, next); err != nil {
					log.Warnln("[Tailnet] apply prefs failed: %v", err)
				}
				m.refreshAndBroadcast(ctx, server)
			})
		}
		if started {
			m.reconcileInbound(server, next.Inbound)
		}
		return
	}
	proxy := m.proxy
	nextRegHash := next.registrationHash()
	regChangedInSession := m.hasStartedOnce && m.lastRegHash != nextRegHash
	m.mu.Unlock()

	m.stopServer(false)

	ctx, cancel := context.WithCancel(context.Background())
	stateDir := filepath.Join(C.Path.HomeDir(), tailnetStateDirName)
	reconcileStateDir(stateDir, next, regChangedInSession)

	basic := outbound.BasicOption{
		DialerProxy:  next.DialerProxy,
		TunnelForAPI: tunnel.Tunnel,
	}
	if proxy == nil {
		proxy = newTailnetProxy(m, next.DialerProxy)
	}
	tsDialer := basic.NewDialer(proxy.DialOptions())

	server := &tsnet.Server{
		Dir:        stateDir,
		Hostname:   next.Hostname,
		AuthKey:    next.AuthKey,
		ControlURL: next.ControlURL,
		Ephemeral:  next.Ephemeral,
		SystemDialer: func(dctx context.Context, network, address string) (net.Conn, error) {
			conn, err := tsDialer.DialContext(dctx, network, address)
			if err != nil && dctx.Err() == nil {
				logError("[Tailnet] dial %s %s (via=%q) failed: %v", network, address, next.DialerProxy, err)
			}
			return conn, err
		},
		SystemPacketListener: func(dctx context.Context, network, address string) (net.PacketConn, error) {
			rAddr := netip.AddrPortFrom(netip.IPv4Unspecified(), 0)
			if strings.HasSuffix(network, "6") {
				rAddr = netip.AddrPortFrom(netip.IPv6Unspecified(), 0)
			}
			pc, err := tsDialer.ListenPacket(dctx, network, address, rAddr)
			if err != nil && dctx.Err() == nil {
				logError("[Tailnet] listenPacket %s %s failed: %v", network, address, err)
			}
			return pc, err
		},
		ExtraRootCAs: ca.GetCertPool(),
		LookupHook: func(dctx context.Context, host string) ([]netip.Addr, error) {
			r := resolver.ProxyServerHostResolver
			if r == nil {
				r = resolver.DefaultResolver
			}
			ips, err := resolver.LookupIPWithResolver(dctx, host, r)
			if err != nil && dctx.Err() == nil {
				logError("[Tailnet] lookup %s failed: %v", host, err)
			}
			return ips, err
		},
		UserLogf: func(format string, args ...any) {
			log.Infoln("[Tailnet] "+format, args...)
		},
		Logf: func(format string, args ...any) {
			log.Debugln("[Tailnet] "+format, args...)
		},
	}

	m.mu.Lock()
	if !m.enabled || m.desired.identityEqual(next) == false {
		m.mu.Unlock()
		cancel()
		return
	}
	m.active = true
	m.params = next
	m.hasStartedOnce = true
	m.lastRegHash = nextRegHash
	m.prevAuthURL = ""
	m.server = server
	m.ctx = ctx
	m.cancel = cancel
	m.started = false
	m.status = MeshStatus{
		State: "starting",
		Login: MeshLogin{State: "idle"},
		Peers: []MeshPeer{},
	}
	initial := m.status
	m.mu.Unlock()

	log.Infoln("[Tailnet] starting hostname=%q control=%q authKey=%v via=%q", next.Hostname, next.ControlURL, next.AuthKey != "", next.DialerProxy)
	sendMessage(TailnetMessage, initial)
	safeGo("tailnet.run", func() {
		m.run(ctx, server)
	})
}

func (m *tailnetManager) Apply(params *TailscaleParams) C.Proxy {
	proxy := m.Configure(params)
	m.SyncRunning(proxy != nil)
	return proxy
}

func (m *tailnetManager) NotifyNetworkChange() {
	m.mu.Lock()
	server := m.server
	started := m.started
	m.mu.Unlock()
	if server == nil || !started {
		return
	}
	if sys := server.Sys(); sys != nil {
		if nm, ok := sys.NetMon.GetOK(); ok && nm != nil {
			nm.InjectEvent()
		}
	}
}

func (m *tailnetManager) Stop() {
	m.stopServer(true)
}

func (m *tailnetManager) stopServer(clearProxy bool) {
	m.closeAllInbound()

	m.mu.Lock()
	wasActive := m.active
	cancel := m.cancel
	server := m.server
	started := m.started
	var unregister func()
	if clearProxy {
		unregister = m.unregister
		m.proxy = nil
		m.unregister = nil
	}

	m.active = false
	m.cancel = nil
	m.server = nil
	m.ctx = nil
	m.started = false
	m.status = stoppedMeshStatus()
	stopped := m.status
	m.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if unregister != nil {
		unregister()
	}
	if server != nil && started {
		_ = server.Close()
	}
	if wasActive {
		sendMessage(TailnetMessage, stopped)
	}
}

func (m *tailnetManager) run(ctx context.Context, server *tsnet.Server) {
	if err := server.Start(); err != nil {
		if ctx.Err() != nil {
			return
		}
		m.setFailure(server, err)
		return
	}

	m.mu.Lock()
	if m.server != server || ctx.Err() != nil {
		m.mu.Unlock()
		_ = server.Close()
		return
	}
	m.started = true
	params := m.params
	m.mu.Unlock()

	if err := m.applyInitialPrefs(ctx, server, params); err != nil {
		log.Warnln("[Tailnet] initial prefs failed: %v", err)
	}

	lc, err := server.LocalClient()
	if err != nil {
		if ctx.Err() != nil {
			return
		}
		m.setFailure(server, err)
		return
	}

	watcher, err := lc.WatchIPNBus(ctx, ipn.NotifyInitialState)
	if err != nil {
		if ctx.Err() != nil {
			return
		}
		m.setFailure(server, err)
		return
	}
	defer watcher.Close()

	var exitApplied bool
	for {
		n, err := watcher.Next()
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			m.setFailure(server, err)
			return
		}

		changed := false
		var runningNow bool
		m.mu.Lock()
		if m.server != server {
			m.mu.Unlock()
			return
		}
		if n.State != nil {
			nextState := mapIPNState(*n.State)
			if m.status.State != nextState {
				m.status.State = nextState
				m.status.Error = ""
				changed = true
			}
			if *n.State == ipn.Running {
				runningNow = true
				if m.status.Login.State != "idle" {
					m.status.Login = MeshLogin{State: "idle"}
					changed = true
				}
			}
		}
		if n.BrowseToURL != nil && *n.BrowseToURL != "" {
			nextLogin := MeshLogin{State: "ready", URL: *n.BrowseToURL}
			m.prevAuthURL = ""
			if m.status.Login != nextLogin {
				m.status.Login = nextLogin
				changed = true
			}
		}
		if n.ErrMessage != nil && *n.ErrMessage != "" {
			errMsg := *n.ErrMessage
			logError("[Tailnet] backend error: %s", errMsg)
			if m.status.Error != errMsg {
				m.status.Error = errMsg
				changed = true
			}
			if m.status.State == "needsLogin" || m.status.Login.State == "fetching" {
				nextLogin := MeshLogin{State: "failed", Error: errMsg}
				m.prevAuthURL = ""
				if m.status.Login != nextLogin {
					m.status.Login = nextLogin
					changed = true
				}
			}
		}
		snapshot := m.status
		curParams := m.params
		m.mu.Unlock()

		if runningNow && !exitApplied {
			exitApplied = true
			if curParams.ExitNode != "" {
				if err := m.applyExitNode(ctx, lc, curParams); err != nil {
					log.Warnln("[Tailnet] apply exit node failed: %v", err)
				}
			}
			m.reconcileInbound(server, curParams.Inbound)
		}
		if !runningNow && n.State != nil && *n.State != ipn.Running {
			exitApplied = false
		}

		if changed || n.NetMap != nil || n.Prefs != nil {
			if status, ok := m.fetchStatus(ctx, server); ok {
				sendMessage(TailnetMessage, status)
			} else if changed {
				sendMessage(TailnetMessage, snapshot)
			}
		}
	}
}

func (m *tailnetManager) setFailure(server *tsnet.Server, err error) {
	logError("[Tailnet] failed: %v", err)
	m.mu.Lock()
	if m.server != server {
		m.mu.Unlock()
		return
	}
	m.status.State = "failed"
	m.status.Error = err.Error()
	snapshot := m.status
	m.mu.Unlock()
	sendMessage(TailnetMessage, snapshot)
}

func (m *tailnetManager) applyInitialPrefs(ctx context.Context, server *tsnet.Server, params TailscaleParams) error {
	lc, err := server.LocalClient()
	if err != nil {
		return err
	}
	pctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	mp := &ipn.MaskedPrefs{
		Prefs: ipn.Prefs{
			RouteAll:               params.AcceptRoutes,
			ExitNodeAllowLANAccess: params.ExitNodeAllowLANAccess,
		},
		RouteAllSet:               true,
		ExitNodeAllowLANAccessSet: true,
	}
	if params.ExitNode != "" {
		if auto, ok := ipn.ParseAutoExitNodeString(params.ExitNode); ok {
			mp.AutoExitNode = auto
			mp.AutoExitNodeSet = true
		}
	}
	_, err = lc.EditPrefs(pctx, mp)
	return err
}

func (m *tailnetManager) applyRuntimePrefs(ctx context.Context, server *tsnet.Server, params TailscaleParams) error {
	lc, err := server.LocalClient()
	if err != nil {
		return err
	}
	if err := m.applyInitialPrefs(ctx, server, params); err != nil {
		return err
	}
	return m.applyExitNode(ctx, lc, params)
}

func (m *tailnetManager) applyExitNode(ctx context.Context, lc *tailscale.LocalClient, params TailscaleParams) error {
	pctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()

	mp := &ipn.MaskedPrefs{
		Prefs: ipn.Prefs{
			ExitNodeAllowLANAccess: params.ExitNodeAllowLANAccess,
		},
		ExitNodeIPSet:             true,
		ExitNodeAllowLANAccessSet: true,
	}
	if params.ExitNode == "" {
		mp.ExitNodeIP = netip.Addr{}
		mp.ExitNodeID = ""
		mp.ExitNodeIDSet = true
		mp.AutoExitNode = ""
		mp.AutoExitNodeSet = true
	} else if auto, ok := ipn.ParseAutoExitNodeString(params.ExitNode); ok {
		mp.AutoExitNode = auto
		mp.AutoExitNodeSet = true
		mp.ExitNodeIPSet = false
	} else {
		st, err := lc.Status(pctx)
		if err != nil {
			return err
		}
		if err := mp.SetExitNodeIP(params.ExitNode, st); err != nil {
			return err
		}
	}
	_, err := lc.EditPrefs(pctx, mp)
	return err
}

func (m *tailnetManager) refreshAndBroadcast(ctx context.Context, server *tsnet.Server) {
	status, ok := m.fetchStatus(ctx, server)
	if !ok {
		return
	}
	sendMessage(TailnetMessage, status)
}

func (m *tailnetManager) fetchStatus(ctx context.Context, server *tsnet.Server) (MeshStatus, bool) {
	lc, err := server.LocalClient()
	if err != nil {
		return MeshStatus{}, false
	}
	pctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	st, err := lc.Status(pctx)
	if err != nil {
		return MeshStatus{}, false
	}

	m.mu.Lock()
	defer m.mu.Unlock()
	if m.server != server {
		return MeshStatus{}, false
	}
	prevState := m.status.State
	prevLogin := m.status.Login
	m.status = buildMeshStatus(st, m.status, m.prevAuthURL)
	if m.status.Login.State != "fetching" {
		m.prevAuthURL = ""
	}
	if m.status.State != prevState || m.status.Login != prevLogin {
		log.Infoln("[Tailnet] status state=%s login=%s authURL=%v err=%q", m.status.State, m.status.Login.State, m.status.Login.URL != "", m.status.Error)
	}
	return m.status, true
}

func (m *tailnetManager) Status() MeshStatus {
	m.mu.Lock()
	server := m.server
	ctx := m.ctx
	started := m.started
	current := m.status
	m.mu.Unlock()

	if server == nil || !started || ctx == nil {
		return current
	}
	if fresh, ok := m.fetchStatus(ctx, server); ok {
		return fresh
	}
	return current
}

func (m *tailnetManager) Login() error {
	m.mu.Lock()
	server := m.server
	ctx := m.ctx
	started := m.started
	if !m.active || server == nil {
		m.mu.Unlock()
		return &MethodError{Code: "tailnet_disabled", Message: "tailscale is not enabled"}
	}
	m.prevAuthURL = m.status.Login.URL
	m.status.Login = MeshLogin{State: "fetching"}
	fetching := m.status
	m.mu.Unlock()

	sendMessage(TailnetMessage, fetching)
	if !started {
		return nil
	}

	lc, err := server.LocalClient()
	if err != nil {
		m.setLoginFailed(server, err)
		return err
	}
	pctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	if err := lc.StartLoginInteractive(pctx); err != nil {
		m.setLoginFailed(server, err)
		return err
	}
	return nil
}

func (m *tailnetManager) setLoginFailed(server *tsnet.Server, err error) {
	m.mu.Lock()
	if m.server != server {
		m.mu.Unlock()
		return
	}
	m.status.Login = MeshLogin{State: "failed", Error: err.Error()}
	snapshot := m.status
	m.mu.Unlock()
	sendMessage(TailnetMessage, snapshot)
}

func (m *tailnetManager) Logout() error {
	m.mu.Lock()
	server := m.server
	ctx := m.ctx
	started := m.started
	m.mu.Unlock()

	if server == nil || !started || ctx == nil {
		return nil
	}
	lc, err := server.LocalClient()
	if err != nil {
		return err
	}
	pctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	if err := lc.Logout(pctx); err != nil {
		return err
	}
	m.refreshAndBroadcast(ctx, server)
	return nil
}

func (m *tailnetManager) Ping(params MeshPingParams) (MeshPingResult, error) {
	addr, err := netip.ParseAddr(strings.TrimSpace(params.Addr))
	if err != nil {
		return MeshPingResult{}, &MethodError{Code: "invalid_arguments", Message: "invalid peer address"}
	}
	m.mu.Lock()
	server := m.server
	ctx := m.ctx
	started := m.started
	m.mu.Unlock()

	if server == nil || !started || ctx == nil {
		return MeshPingResult{}, &MethodError{Code: "tailnet_disabled", Message: "tailscale is not running"}
	}
	lc, err := server.LocalClient()
	if err != nil {
		return MeshPingResult{}, err
	}
	timeout := time.Duration(params.TimeoutMs) * time.Millisecond
	if timeout <= 0 {
		timeout = 5 * time.Second
	}
	pctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	res, err := lc.Ping(pctx, addr, tailcfg.PingDisco)
	if err != nil {
		return MeshPingResult{}, err
	}
	if res.Err != "" {
		return MeshPingResult{}, errors.New(res.Err)
	}
	path := "relay"
	via := res.DERPRegionCode
	if res.Endpoint != "" {
		path = "direct"
		via = res.Endpoint
	} else if res.PeerRelay != "" {
		path = "peer"
		via = res.PeerRelay
	}
	return MeshPingResult{
		LatencyUs: int64(res.LatencySeconds * 1e6),
		Path:      path,
		Via:       via,
	}, nil
}

func (m *tailnetManager) activeServer() (*tsnet.Server, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if !m.active || m.server == nil || !m.started {
		return nil, errors.New("tailscale is not ready")
	}
	return m.server, nil
}

// Inbound TCP/UDP port forwarding from tailnet peers to 127.0.0.1:<port>.
func (m *tailnetManager) reconcileInbound(server *tsnet.Server, inbound TailscaleInboundParams) {
	wantTCP := map[int]struct{}{}
	for _, port := range inbound.TCP {
		wantTCP[port] = struct{}{}
	}
	wantUDP := map[int]struct{}{}
	for _, port := range inbound.UDP {
		wantUDP[port] = struct{}{}
	}

	m.mu.Lock()
	if m.server != server || !m.active {
		m.mu.Unlock()
		return
	}
	for port, ln := range m.tcpInbound {
		if _, keep := wantTCP[port]; !keep {
			_ = ln.Close()
			delete(m.tcpInbound, port)
		}
	}
	for port, pc := range m.udpInbound {
		if _, keep := wantUDP[port]; !keep {
			_ = pc.Close()
			delete(m.udpInbound, port)
		}
	}
	var addTCP, addUDP []int
	for port := range wantTCP {
		if _, exists := m.tcpInbound[port]; !exists {
			addTCP = append(addTCP, port)
		}
	}
	for port := range wantUDP {
		if _, exists := m.udpInbound[port]; !exists {
			addUDP = append(addUDP, port)
		}
	}
	m.mu.Unlock()

	for _, port := range addTCP {
		ln, err := server.Listen("tcp", fmt.Sprintf(":%d", port))
		if err != nil {
			log.Warnln("[Tailnet] tcp inbound :%d listen failed: %v", port, err)
			continue
		}
		m.mu.Lock()
		if m.server != server || !m.active {
			m.mu.Unlock()
			_ = ln.Close()
			continue
		}
		m.tcpInbound[port] = ln
		m.mu.Unlock()
		safeGo(fmt.Sprintf("tailnet.inbound.tcp.%d", port), func() {
			serveTailnetTCPInbound(ln, port)
		})
	}

	for _, port := range addUDP {
		pc, err := server.ListenPacket("udp", fmt.Sprintf(":%d", port))
		if err != nil {
			log.Warnln("[Tailnet] udp inbound :%d listen failed: %v", port, err)
			continue
		}
		m.mu.Lock()
		if m.server != server || !m.active {
			m.mu.Unlock()
			_ = pc.Close()
			continue
		}
		m.udpInbound[port] = pc
		m.mu.Unlock()
		safeGo(fmt.Sprintf("tailnet.inbound.udp.%d", port), func() {
			serveTailnetUDPInbound(pc, port)
		})
	}
}

func (m *tailnetManager) closeAllInbound() {
	m.mu.Lock()
	tcp := m.tcpInbound
	udp := m.udpInbound
	m.tcpInbound = map[int]net.Listener{}
	m.udpInbound = map[int]net.PacketConn{}
	m.mu.Unlock()

	for _, ln := range tcp {
		_ = ln.Close()
	}
	for _, pc := range udp {
		_ = pc.Close()
	}
}

func serveTailnetTCPInbound(ln net.Listener, port int) {
	target := fmt.Sprintf("127.0.0.1:%d", port)
	for {
		src, err := ln.Accept()
		if err != nil {
			return
		}
		safeGo("tailnet.inbound.tcp.conn", func() {
			defer src.Close()
			dst, err := net.DialTimeout("tcp", target, 10*time.Second)
			if err != nil {
				return
			}
			defer dst.Close()
			go func() {
				_, _ = io.Copy(dst, src)
				_ = dst.Close()
			}()
			_, _ = io.Copy(src, dst)
		})
	}
}

func serveTailnetUDPInbound(pc net.PacketConn, port int) {
	target, err := net.ResolveUDPAddr("udp", fmt.Sprintf("127.0.0.1:%d", port))
	if err != nil {
		return
	}
	var mu sync.Mutex
	sessions := map[string]*net.UDPConn{}
	defer func() {
		mu.Lock()
		for _, c := range sessions {
			_ = c.Close()
		}
		mu.Unlock()
	}()

	buf := make([]byte, 65535)
	for {
		n, remote, err := pc.ReadFrom(buf)
		if err != nil {
			return
		}
		key := remote.String()
		mu.Lock()
		conn, ok := sessions[key]
		if !ok {
			conn, err = net.DialUDP("udp", nil, target)
			if err != nil {
				mu.Unlock()
				continue
			}
			sessions[key] = conn
			safeGo("tailnet.inbound.udp.reply", func() {
				defer func() {
					mu.Lock()
					delete(sessions, key)
					mu.Unlock()
					_ = conn.Close()
				}()
				rbuf := make([]byte, 65535)
				for {
					_ = conn.SetReadDeadline(time.Now().Add(60 * time.Second))
					rn, rerr := conn.Read(rbuf)
					if rerr != nil {
						return
					}
					_, _ = pc.WriteTo(rbuf[:rn], remote)
				}
			})
		}
		mu.Unlock()
		_, _ = conn.Write(buf[:n])
	}
}

func normalizePorts(ports []int) []int {
	if len(ports) == 0 {
		return nil
	}
	out := make([]int, 0, len(ports))
	for _, p := range ports {
		if p >= 1 && p <= 65535 {
			out = append(out, p)
		}
	}
	sort.Ints(out)
	return slices.Compact(out)
}

func mapIPNState(state ipn.State) string {
	switch state {
	case ipn.Running:
		return "running"
	case ipn.NeedsLogin:
		return "needsLogin"
	case ipn.NeedsMachineAuth:
		return "needsApproval"
	case ipn.Stopped, ipn.InUseOtherUser:
		return "stopped"
	default:
		return "starting"
	}
}

func mapBackendStateName(name string) string {
	switch name {
	case "Running":
		return "running"
	case "NeedsLogin":
		return "needsLogin"
	case "NeedsMachineAuth":
		return "needsApproval"
	case "Stopped", "InUseOtherUser":
		return "stopped"
	default:
		return "starting"
	}
}

func buildMeshStatus(st *ipnstate.Status, prev MeshStatus, skipAuthURL string) MeshStatus {
	out := MeshStatus{
		State: mapBackendStateName(st.BackendState),
		Login: prev.Login,
		Error: prev.Error,
		Peers: make([]MeshPeer, 0, len(st.Peer)),
	}
	if out.State == "running" {
		out.Login = MeshLogin{State: "idle"}
		out.Error = ""
	} else if st.AuthURL != "" && !(prev.Login.State == "fetching" && st.AuthURL == skipAuthURL) {
		out.Login = MeshLogin{State: "ready", URL: st.AuthURL}
	}
	if st.CurrentTailnet != nil {
		out.Name = st.CurrentTailnet.Name
	}
	if st.Self != nil {
		own := mapPeerStatus(st.Self)
		out.Own = &own
	}
	if st.ExitNodeStatus != nil {
		out.ExitNode = string(st.ExitNodeStatus.ID)
	}
	for _, peer := range st.Peer {
		if peer == nil {
			continue
		}
		out.Peers = append(out.Peers, mapPeerStatus(peer))
	}
	sort.Slice(out.Peers, func(i, j int) bool {
		if out.Peers[i].Online != out.Peers[j].Online {
			return out.Peers[i].Online
		}
		return out.Peers[i].Name < out.Peers[j].Name
	})
	return out
}

func mapPeerStatus(p *ipnstate.PeerStatus) MeshPeer {
	addrs := make([]string, 0, len(p.TailscaleIPs))
	for _, ip := range p.TailscaleIPs {
		addrs = append(addrs, ip.String())
	}
	routes := []string{}
	if p.PrimaryRoutes != nil {
		for i := range p.PrimaryRoutes.Len() {
			routes = append(routes, p.PrimaryRoutes.At(i).String())
		}
	}
	var lastSeen, keyExpiry int64
	if !p.LastSeen.IsZero() {
		lastSeen = p.LastSeen.UnixMilli()
	}
	if p.KeyExpiry != nil && !p.KeyExpiry.IsZero() {
		keyExpiry = p.KeyExpiry.UnixMilli()
	}
	return MeshPeer{
		ID:         string(p.ID),
		Name:       p.HostName,
		DNSName:    p.DNSName,
		Addrs:      addrs,
		OS:         p.OS,
		Online:     p.Online,
		ExitOption: p.ExitNodeOption,
		LastSeen:   lastSeen,
		KeyExpiry:  keyExpiry,
		Routes:     routes,
		Rx:         p.RxBytes,
		Tx:         p.TxBytes,
	}
}

// Mihomo outbound proxy adapter for the managed TAILSCALE node.
type tailnetProxy struct {
	*outbound.Base
	manager     *tailnetManager
	dialerProxy string
	dnsResolver *dns.Resolver
}

func newTailnetProxy(manager *tailnetManager, dialerProxy string) *tailnetProxy {
	return &tailnetProxy{
		Base: outbound.NewBase(outbound.BaseOption{
			Name: tailscaleOutboundName,
			Addr: "tailscale",
			Type: C.Tailscale,
			UDP:  true,
		}),
		manager:     manager,
		dialerProxy: dialerProxy,
	}
}

func (p *tailnetProxy) ProxyInfo() C.ProxyInfo {
	info := p.Base.ProxyInfo()
	p.manager.mu.Lock()
	info.DialerProxy = p.dialerProxy
	p.manager.mu.Unlock()
	return info
}

func (p *tailnetProxy) IsL3Protocol(*C.Metadata) bool { return true }

func (p *tailnetProxy) DialContext(ctx context.Context, metadata *C.Metadata) (C.Conn, error) {
	server, err := p.manager.activeServer()
	if err != nil {
		return nil, err
	}
	netStack, err := server.Netstack(ctx)
	if err != nil {
		return nil, err
	}
	v4, v6 := server.TailscaleIPs()
	opts := p.DialOptions()
	if p.dnsResolver != nil {
		opts = append(opts, dialer.WithResolver(p.dnsResolver))
	}
	opts = append(opts, dialer.WithNetDialer(dialer.NetDialerFunc(func(dctx context.Context, network, address string) (net.Conn, error) {
		dst, err := netip.ParseAddrPort(address)
		if err != nil {
			return nil, err
		}
		src := v4
		if dst.Addr().Is6() {
			src = v6
		}
		return netStack.DialContextTCPWithBind(dctx, src, dst)
	})))
	conn, err := dialer.NewDialer(opts...).DialContext(ctx, "tcp", metadata.RemoteAddress())
	if err != nil {
		return nil, err
	}
	if conn == nil {
		return nil, errors.New("conn is nil")
	}
	return outbound.NewConn(conn, p), nil
}

func (p *tailnetProxy) ListenPacketContext(ctx context.Context, metadata *C.Metadata) (C.PacketConn, error) {
	server, err := p.manager.activeServer()
	if err != nil {
		return nil, err
	}
	if metadata.Host != "" && p.dnsResolver != nil {
		ip, err := resolver.LookupIPWithResolver(ctx, metadata.Host, p.dnsResolver)
		if err != nil {
			return nil, fmt.Errorf("can't resolve ip: %w", err)
		}
		if len(ip) > 0 {
			metadata.DstIP = ip[0]
		}
	}
	v4, v6 := server.TailscaleIPs()
	src := v4
	if metadata.DstIP.Is6() {
		src = v6
	}
	pc, err := server.ListenPacket("udp", net.JoinHostPort(src.String(), "0"))
	if err != nil {
		return nil, err
	}
	if pc == nil {
		return nil, errors.New("packetConn is nil")
	}
	return outbound.NewPacketConn(pc, p), nil
}

type tailnetDNSTransport struct {
	manager *tailnetManager
}

func (t tailnetDNSTransport) Address() string { return "tailscale://" + tailscaleOutboundName }

func (t tailnetDNSTransport) ResetConnection() {}

func (t tailnetDNSTransport) ExchangeContext(ctx context.Context, msg *D.Msg) (*D.Msg, error) {
	if len(msg.Question) == 0 {
		return nil, errors.New("should have one question at least")
	}
	server, err := t.manager.activeServer()
	if err != nil {
		return nil, err
	}
	q := msg.Question[0]
	qtypeName, ok := D.TypeToString[q.Qtype]
	if !ok {
		return nil, fmt.Errorf("unsupported query type: %d", q.Qtype)
	}
	lc, err := server.LocalClient()
	if err != nil {
		return nil, err
	}
	raw, _, err := lc.QueryDNS(ctx, q.Name, qtypeName)
	if err != nil {
		return nil, err
	}
	var resp D.Msg
	if err := resp.Unpack(raw); err != nil {
		return nil, err
	}
	resp.Id = msg.Id
	return &resp, nil
}

// RPC handlers.
func handleTailnetStatus() MeshStatus {
	return managedTailnet.Status()
}

func handleTailnetLogin() error {
	return managedTailnet.Login()
}

func handleTailnetLogout() error {
	return managedTailnet.Logout()
}

func handleTailnetPing(params MeshPingParams) (MeshPingResult, error) {
	return managedTailnet.Ping(params)
}

// Ensure tunnel package is referenced for proxy lookup compatibility.
var _ = tunnel.Proxies
