package core

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
	"golang.org/x/net/http2"
)

const (
	mitmPeekLimit        = 16384
	mitmMaxInspectBody   = 8 << 20 // 8 MiB max body buffered for rewrite/script
	mitmPeekReadDeadline = 5 * time.Second
)

type mitmTunnel struct {
	inner   C.Tunnel
	manager *mitmManager
	connSeq atomic.Uint64
}

func newMitmTunnel(inner C.Tunnel, manager *mitmManager) *mitmTunnel {
	return &mitmTunnel{
		inner:   inner,
		manager: manager,
	}
}

func (t *mitmTunnel) NatTable() C.NatTable {
	return t.inner.NatTable()
}

func (t *mitmTunnel) HandleUDPPacket(packet C.UDPPacket, metadata *C.Metadata) {
	rules := t.manager.rules.Load()
	if rules != nil && rules.enable && rules.autoQuicBlock && metadata != nil && metadata.DstPort == 443 {
		host := metadata.Host
		if host == "" {
			host = metadata.SniffHost
		}
		if host != "" && rules.matchClientSource(metadata.SrcIP) && rules.matchHostname(host, 443) {
			packet.Drop()
			return
		}
	}
	t.inner.HandleUDPPacket(packet, metadata)
}

func (t *mitmTunnel) HandleTCPConn(conn net.Conn, metadata *C.Metadata) {
	rules := t.manager.rules.Load()
	if rules == nil || !rules.enable || len(rules.hostnames) == 0 || metadata == nil {
		t.inner.HandleTCPConn(conn, metadata)
		return
	}
	if !rules.matchClientSource(metadata.SrcIP) {
		t.inner.HandleTCPConn(conn, metadata)
		return
	}

	// Peek initial bytes to identify TLS ClientHello SNI or plain HTTP Host.
	_ = conn.SetReadDeadline(time.Now().Add(mitmPeekReadDeadline))
	buf := make([]byte, mitmPeekLimit)
	n, readErr := conn.Read(buf)
	_ = conn.SetReadDeadline(time.Time{})
	if n == 0 {
		if readErr != nil {
			_ = conn.Close()
			return
		}
		t.inner.HandleTCPConn(conn, metadata)
		return
	}
	peeked := buf[:n]
	pconn := &prefixConn{Conn: conn, prefix: peeked}

	dstPort := int(metadata.DstPort)

	// 1. TLS ClientHello (record type 0x16, version 0x03 0x00..0x04)
	if len(peeked) >= 5 && peeked[0] == 0x16 && peeked[1] == 0x03 {
		sni := parseTLSClientHelloSNI(peeked)
		host := sni
		if host == "" {
			host = metadata.Host
		}
		if host == "" {
			host = metadata.SniffHost
		}
		if host != "" && rules.matchHostname(host, dstPort) && t.manager.canDecryptTLS(rules) {
			t.serveTLS(pconn, metadata, rules, host, dstPort)
			return
		}
		t.inner.HandleTCPConn(pconn, metadata)
		return
	}

	// 2. Plain HTTP request
	if isPlainHTTPPrefix(peeked) {
		host := parseHTTPHostHeader(peeked)
		if host == "" {
			host = metadata.Host
		}
		cleanHost := stripHostPort(host)
		if cleanHost != "" && rules.matchHostname(cleanHost, dstPort) {
			t.serveHTTP(pconn, metadata, rules, "http", cleanHost, dstPort, false)
			return
		}
	}

	t.inner.HandleTCPConn(pconn, metadata)
}

func (t *mitmTunnel) serveTLS(clientConn net.Conn, metadata *C.Metadata, rules *compiledMitmRules, sni string, dstPort int) {
	defer clientConn.Close()

	nextProtos := []string{"http/1.1"}
	if rules.h2 {
		nextProtos = []string{"h2", "http/1.1"}
	}
	tlsCfg := &tls.Config{
		MinVersion: tls.VersionTLS12,
		NextProtos: nextProtos,
		GetCertificate: func(hello *tls.ClientHelloInfo) (*tls.Certificate, error) {
			host := hello.ServerName
			if host == "" {
				host = sni
			}
			cert, _, err := t.manager.ca.issueLeaf(host)
			return cert, err
		},
	}
	tlsConn := tls.Server(clientConn, tlsCfg)
	if err := tlsConn.Handshake(); err != nil {
		log.Debugln("[MITM] TLS handshake with client (%s) failed: %v", sni, err)
		return
	}
	defer tlsConn.Close()

	isH2 := tlsConn.ConnectionState().NegotiatedProtocol == "h2"
	t.serveHTTP(tlsConn, metadata, rules, "https", sni, dstPort, isH2)
}

func (t *mitmTunnel) serveHTTP(
	clientConn net.Conn,
	metadata *C.Metadata,
	rules *compiledMitmRules,
	scheme string,
	targetHost string,
	dstPort int,
	isH2 bool,
) {
	connID := fmt.Sprintf("mitm-%d", t.connSeq.Add(1))
	defer t.manager.store.MarkConnectionClosed(connID)

	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.handleMitmHTTPRequest(w, r, metadata, connID, scheme, targetHost, dstPort)
	})

	if isH2 {
		h2s := &http2.Server{}
		h2s.ServeConn(clientConn, &http2.ServeConnOpts{
			Handler: handler,
		})
		return
	}

	wconn := &waitCloseConn{Conn: clientConn, done: make(chan struct{})}
	srv := &http.Server{
		Handler:           handler,
		ReadHeaderTimeout: 30 * time.Second,
	}
	ln := newSingleConnListener(wconn)
	_ = srv.Serve(ln)
	<-wconn.done
}

func (t *mitmTunnel) handleMitmHTTPRequest(
	w http.ResponseWriter,
	r *http.Request,
	metadata *C.Metadata,
	connID string,
	scheme string,
	defaultHost string,
	dstPort int,
) {
	rules := t.manager.rules.Load()
	if rules == nil {
		http.Error(w, "MITM disabled", http.StatusBadGateway)
		return
	}

	host := r.Host
	if host == "" {
		host = defaultHost
		if dstPort > 0 && !((scheme == "http" && dstPort == 80) || (scheme == "https" && dstPort == 443)) {
			host = net.JoinHostPort(defaultHost, strconv.Itoa(dstPort))
		}
	}
	reqURL := *r.URL
	if reqURL.Scheme == "" {
		reqURL.Scheme = scheme
	}
	if reqURL.Host == "" {
		reqURL.Host = host
	}
	r.URL = &reqURL
	r.Host = reqURL.Host

	originalURL := reqURL.String()
	appInfo := metadataToMitmApp(metadata)

	// Read request body (up to limit) so capture / rewrite / scripts can inspect it.
	var reqBodyRaw []byte
	if r.Body != nil {
		raw, err := io.ReadAll(io.LimitReader(r.Body, mitmMaxInspectBody))
		if err == nil {
			reqBodyRaw = raw
		}
		_ = r.Body.Close()
	}
	reqEncoding := r.Header.Get("Content-Encoding")
	reqBodyDecoded, leftoverReqEnc := decodeHTTPBody(reqBodyRaw, reqEncoding)

	capturing := t.manager.store.IsCapturing()
	exchangeID := int64(0)
	if capturing {
		exchangeID = t.manager.store.StartExchange(
			connID,
			r.Method,
			originalURL,
			originalURL,
			r.Proto,
			r.Header,
			reqBodyRaw,
			reqEncoding,
			appInfo,
			nil,
		)
	}

	var actions []MitmAction

	// 1. URL Rewrite
	answer, st, hdr, body, drop, urlActions := applyURLRewrite(rules.urlRewrites, r)
	actions = append(actions, urlActions...)
	if answer != "" {
		if drop {
			t.manager.store.FinishExchange(exchangeID, r.URL.String(), r.Header, reqBodyRaw, reqEncoding, 0, "", nil, nil, "", 0, answer, actions, nil, "rejected (drop)")
			if hj, ok := w.(http.Hijacker); ok {
				if rawConn, _, herr := hj.Hijack(); herr == nil {
					_ = rawConn.Close()
					return
				}
			}
			w.WriteHeader(http.StatusForbidden)
			return
		}
		writeStaticHTTPResponse(w, st, hdr, body)
		t.manager.store.FinishExchange(exchangeID, r.URL.String(), r.Header, reqBodyRaw, reqEncoding, st, http.StatusText(st), hdr, body, "", 0, answer, actions, nil, "")
		return
	}

	fullURL := r.URL.String()
	reqHead := formatRequestHead(r)

	// 2. Map Local (short-circuit response)
	for _, ml := range rules.mapLocals {
		if !regexMatches(ml.pattern, fullURL) || !regexMatches(ml.requestHead, reqHead) {
			continue
		}
		data, err := ml.loadData()
		if err != nil {
			log.Warnln("[MITM] map-local load failed: %v", err)
			continue
		}
		respHdr := ml.headers.Clone()
		if respHdr.Get("Content-Type") == "" {
			if ml.dataType == "tiny-gif" {
				respHdr.Set("Content-Type", "image/gif")
			} else {
				respHdr.Set("Content-Type", http.DetectContentType(data))
			}
		}
		actions = append(actions, MitmAction{Kind: "map-local", Phase: "request", Detail: ml.dataType})
		writeStaticHTTPResponse(w, ml.statusCode, respHdr, data)
		t.manager.store.FinishExchange(exchangeID, fullURL, r.Header, reqBodyRaw, reqEncoding, ml.statusCode, http.StatusText(ml.statusCode), respHdr, data, "", 0, "map-local", actions, nil, "")
		return
	}

	// 3. Request Body Mock
	reqBodyModified := false
	for _, mock := range rules.requestBodyMocks {
		if !regexMatches(mock.pattern, fullURL) || !regexMatches(mock.requestHead, reqHead) {
			continue
		}
		data, err := mock.loadData()
		if err != nil {
			continue
		}
		reqBodyDecoded = data
		leftoverReqEnc = ""
		reqBodyModified = true
		for k, vals := range mock.headers {
			r.Header.Del(k)
			for _, v := range vals {
				r.Header.Add(k, v)
			}
		}
		actions = append(actions, MitmAction{Kind: "request-body-mock", Phase: "request", Detail: mock.dataType})
		break
	}

	// 4. Request Header Rewrite
	hdrActions := applyHeaderRewrites(rules.headerRewrites, "http-request", fullURL, reqHead, "", r.Header)
	actions = append(actions, hdrActions...)

	// 5. Request Body Rewrite
	if len(reqBodyDecoded) > 0 && len(rules.bodyRewrites) > 0 {
		nextBody, bodyActions := applyBodyRewrites(rules.bodyRewrites, "http-request", fullURL, reqHead, "", reqBodyDecoded)
		if len(bodyActions) > 0 {
			reqBodyDecoded = nextBody
			leftoverReqEnc = ""
			reqBodyModified = true
			actions = append(actions, bodyActions...)
		}
	}

	// 6. Request JS Scripts
	for _, sc := range rules.scripts {
		if sc.kind != "http-request" || !regexMatches(sc.pattern, fullURL) {
			continue
		}
		scRes := executeMitmScript(
			r.Context(),
			sc,
			&mitmScriptRequestInput{
				URL:     fullURL,
				Method:  r.Method,
				Headers: r.Header,
				Body:    reqBodyDecoded,
			},
			nil,
			t.manager.kv,
			t.dialUpstream,
		)
		if scRes.Err != nil {
			log.Warnln("[MITM] request script %q error: %v", sc.name, scRes.Err)
			continue
		}
		if scRes.DirectResponse {
			actions = append(actions, MitmAction{Kind: "script", Phase: "request", Detail: sc.name})
			writeStaticHTTPResponse(w, scRes.ResponseStatus, scRes.ResponseHeaders, scRes.ResponseBody)
			t.manager.store.FinishExchange(exchangeID, fullURL, r.Header, reqBodyDecoded, leftoverReqEnc, scRes.ResponseStatus, http.StatusText(scRes.ResponseStatus), scRes.ResponseHeaders, scRes.ResponseBody, "", 0, "script", actions, nil, "")
			return
		}
		if scRes.Changed {
			actions = append(actions, MitmAction{Kind: "script", Phase: "request", Detail: sc.name})
			if scRes.URL != "" {
				if parsed, perr := url.Parse(scRes.URL); perr == nil {
					r.URL = parsed
					r.Host = parsed.Host
					fullURL = r.URL.String()
				}
			}
			if scRes.Headers != nil {
				r.Header = scRes.Headers
			}
			if scRes.BodySet {
				reqBodyDecoded = scRes.Body
				leftoverReqEnc = ""
				reqBodyModified = true
			}
		}
	}

	sendReqBody := reqBodyRaw
	sendReqEncoding := reqEncoding
	if reqBodyModified {
		sendReqBody = reqBodyDecoded
		sendReqEncoding = leftoverReqEnc
		r.Header.Del("Content-Encoding")
		r.Header.Del("Content-Length")
	}

	// 7. Forward upstream through Mihomo tunnel
	outReq, err := http.NewRequestWithContext(r.Context(), r.Method, fullURL, bytes.NewReader(sendReqBody))
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		t.manager.store.FinishExchange(exchangeID, fullURL, r.Header, sendReqBody, sendReqEncoding, 0, "", nil, nil, "", 0, "", actions, nil, err.Error())
		return
	}
	outReq.Header = r.Header.Clone()
	outReq.Host = r.Host
	stripHopByHopHeaders(outReq.Header)
	outReq.ContentLength = int64(len(sendReqBody))

	upHost := stripHostPort(outReq.URL.Host)
	upPort := portOfURL(outReq.URL)
	skipVerify := rules.shouldSkipServerCertVerify(upHost, upPort)

	transport := &http.Transport{
		DialContext: func(dctx context.Context, network, addr string) (net.Conn, error) {
			return t.dialUpstreamWithMeta(dctx, addr, metadata)
		},
		TLSClientConfig: &tls.Config{
			ServerName:         upHost,
			InsecureSkipVerify: skipVerify,
		},
		ForceAttemptHTTP2:     rules.h2,
		DisableCompression:    true,
		ResponseHeaderTimeout: 60 * time.Second,
	}
	defer transport.CloseIdleConnections()

	reqStart := time.Now()
	resp, err := transport.RoundTrip(outReq)
	ttfb := time.Since(reqStart)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		t.manager.store.FinishExchange(exchangeID, fullURL, outReq.Header, sendReqBody, sendReqEncoding, 0, "", nil, nil, "", ttfb, "", actions, nil, err.Error())
		return
	}
	defer resp.Body.Close()

	respStatus := resp.StatusCode
	respReason := strings.TrimSpace(strings.TrimPrefix(resp.Status, strconv.Itoa(respStatus)))
	respHeader := resp.Header.Clone()
	respEncoding := respHeader.Get("Content-Encoding")

	// 8. Response Header Rewrite
	respHead := formatResponseHead(resp)
	respHdrActions := applyHeaderRewrites(rules.headerRewrites, "http-response", fullURL, reqHead, respHead, respHeader)
	actions = append(actions, respHdrActions...)

	needsRespBody := capturing || hasMatchingResponseBodyWork(rules, fullURL, reqHead, respHead)
	if !needsRespBody {
		// Stream response directly without buffering.
		stripHopByHopHeaders(respHeader)
		copyHeader(w.Header(), respHeader)
		w.WriteHeader(respStatus)
		_, _ = io.Copy(w, resp.Body)
		return
	}

	respBodyRaw, readRespErr := io.ReadAll(io.LimitReader(resp.Body, mitmMaxInspectBody))
	if readRespErr != nil {
		t.manager.store.FinishExchange(exchangeID, fullURL, outReq.Header, sendReqBody, sendReqEncoding, respStatus, respReason, respHeader, respBodyRaw, respEncoding, ttfb, "", actions, nil, readRespErr.Error())
		return
	}
	respBodyDecoded, leftoverRespEnc := decodeHTTPBody(respBodyRaw, respEncoding)
	respBodyModified := false

	// 9. Response Body Rewrite
	if len(respBodyDecoded) > 0 && len(rules.bodyRewrites) > 0 {
		nextBody, bodyActions := applyBodyRewrites(rules.bodyRewrites, "http-response", fullURL, reqHead, respHead, respBodyDecoded)
		if len(bodyActions) > 0 {
			respBodyDecoded = nextBody
			leftoverRespEnc = ""
			respBodyModified = true
			actions = append(actions, bodyActions...)
		}
	}

	// 10. Response JS Scripts
	for _, sc := range rules.scripts {
		if sc.kind != "http-response" || !regexMatches(sc.pattern, fullURL) {
			continue
		}
		scRes := executeMitmScript(
			r.Context(),
			sc,
			&mitmScriptRequestInput{
				URL:     fullURL,
				Method:  r.Method,
				Headers: outReq.Header,
				Body:    reqBodyDecoded,
			},
			&mitmScriptResponseInput{
				Status:  respStatus,
				Headers: respHeader,
				Body:    respBodyDecoded,
			},
			t.manager.kv,
			t.dialUpstream,
		)
		if scRes.Err != nil {
			log.Warnln("[MITM] response script %q error: %v", sc.name, scRes.Err)
			continue
		}
		if scRes.Changed {
			actions = append(actions, MitmAction{Kind: "script", Phase: "response", Detail: sc.name})
			if scRes.ResponseStatus > 0 {
				respStatus = scRes.ResponseStatus
				respReason = http.StatusText(respStatus)
			}
			if scRes.ResponseHeaders != nil {
				respHeader = scRes.ResponseHeaders
			}
			if scRes.BodySet {
				respBodyDecoded = scRes.ResponseBody
				leftoverRespEnc = ""
				respBodyModified = true
			}
		}
	}

	outRespBody := respBodyRaw
	outRespEnc := respEncoding
	if respBodyModified {
		outRespBody = respBodyDecoded
		outRespEnc = leftoverRespEnc
		respHeader.Del("Content-Encoding")
		respHeader.Set("Content-Length", strconv.Itoa(len(outRespBody)))
	}

	stripHopByHopHeaders(respHeader)
	copyHeader(w.Header(), respHeader)
	w.Header().Set("Content-Length", strconv.Itoa(len(outRespBody)))
	w.WriteHeader(respStatus)
	_, _ = w.Write(outRespBody)

	t.manager.store.FinishExchange(
		exchangeID,
		fullURL,
		outReq.Header,
		sendReqBody,
		sendReqEncoding,
		respStatus,
		respReason,
		respHeader,
		outRespBody,
		outRespEnc,
		ttfb,
		"",
		actions,
		resolveMitmRoute(outReq.URL),
		"",
	)
}

func hasMatchingResponseBodyWork(rules *compiledMitmRules, fullURL, reqHead, respHead string) bool {
	for _, r := range rules.bodyRewrites {
		if r.phase == "http-response" && regexMatches(r.pattern, fullURL) && regexMatches(r.requestHead, reqHead) && regexMatches(r.responseHead, respHead) {
			return true
		}
	}
	for _, sc := range rules.scripts {
		if sc.kind == "http-response" && regexMatches(sc.pattern, fullURL) {
			return true
		}
	}
	return false
}

func (t *mitmTunnel) dialUpstream(ctx context.Context, network, addr string) (net.Conn, error) {
	return t.dialUpstreamWithMeta(ctx, addr, nil)
}

func (t *mitmTunnel) dialUpstreamWithMeta(ctx context.Context, addr string, orig *C.Metadata) (net.Conn, error) {
	host, portStr, err := net.SplitHostPort(addr)
	if err != nil {
		return nil, err
	}
	portNum, err := strconv.Atoi(portStr)
	if err != nil || portNum < 1 || portNum > 65535 {
		return nil, fmt.Errorf("invalid port %q", portStr)
	}
	meta := &C.Metadata{
		NetWork: C.TCP,
		Type:    C.INNER,
		DstPort: uint16(portNum),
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
	}
	localSide, tunnelSide := net.Pipe()
	go t.inner.HandleTCPConn(tunnelSide, meta)
	return localSide, nil
}

func resolveMitmRoute(u *url.URL) *MitmRoute {
	if u == nil {
		return nil
	}
	host := stripHostPort(u.Host)
	port := portOfURL(u)
	meta := &C.Metadata{
		NetWork: C.TCP,
		Host:    host,
		DstPort: uint16(port),
	}
	if ip, err := netip.ParseAddr(host); err == nil {
		meta.DstIP = ip.Unmap()
		meta.Host = ""
	}
	proxies := tunnel.Proxies()
	if len(proxies) == 0 {
		return nil
	}
	for _, r := range tunnel.Rules() {
		if matched, adapter := r.Match(meta, C.RuleMatchHelper{}); matched {
			return &MitmRoute{
				Rule:        r.RuleType().String(),
				RulePayload: r.Payload(),
				Chains:      []string{adapter},
			}
		}
	}
	return nil
}

func metadataToMitmApp(m *C.Metadata) *MitmApp {
	if m == nil || (m.Process == "" && m.ProcessPath == "" && m.Uid == 0) {
		return nil
	}
	app := &MitmApp{
		Process:     m.Process,
		ProcessPath: m.ProcessPath,
	}
	if m.Uid > 0 {
		uid := int(m.Uid)
		app.UID = &uid
	}
	return app
}

func writeStaticHTTPResponse(w http.ResponseWriter, status int, hdr http.Header, body []byte) {
	if status <= 0 {
		status = http.StatusOK
	}
	copyHeader(w.Header(), hdr)
	w.Header().Set("Content-Length", strconv.Itoa(len(body)))
	w.WriteHeader(status)
	if len(body) > 0 {
		_, _ = w.Write(body)
	}
}

func copyHeader(dst, src http.Header) {
	for k, vals := range src {
		dst.Del(k)
		for _, v := range vals {
			dst.Add(k, v)
		}
	}
}

func stripHopByHopHeaders(h http.Header) {
	for _, name := range []string{
		"Connection",
		"Keep-Alive",
		"Proxy-Authenticate",
		"Proxy-Authorization",
		"Proxy-Connection",
		"Te",
		"Trailer",
		"Transfer-Encoding",
		"Upgrade",
	} {
		h.Del(name)
	}
}

func stripHostPort(hostport string) string {
	if h, _, err := net.SplitHostPort(hostport); err == nil {
		return strings.Trim(h, "[]")
	}
	return strings.Trim(hostport, "[]")
}

func portOfURL(u *url.URL) int {
	if p := u.Port(); p != "" {
		if n, err := strconv.Atoi(p); err == nil && n > 0 {
			return n
		}
	}
	if strings.EqualFold(u.Scheme, "https") {
		return 443
	}
	return 80
}

// prefixConn replays already-peeked bytes before reading from the underlying net.Conn.
type prefixConn struct {
	net.Conn
	prefix []byte
}

func (c *prefixConn) Read(p []byte) (int, error) {
	if len(c.prefix) > 0 {
		n := copy(p, c.prefix)
		c.prefix = c.prefix[n:]
		return n, nil
	}
	return c.Conn.Read(p)
}

// waitCloseConn signals when http.Server finishes serving the connection so
// serveTLS does not close the underlying TLS conn prematurely.
type waitCloseConn struct {
	net.Conn
	once sync.Once
	done chan struct{}
}

func (c *waitCloseConn) Close() error {
	err := c.Conn.Close()
	c.once.Do(func() { close(c.done) })
	return err
}

// singleConnListener hands one net.Conn to http.Server and then closes cleanly.
type singleConnListener struct {
	conn   net.Conn
	mu     sync.Mutex
	closed bool
	ch     chan net.Conn
}

func newSingleConnListener(conn net.Conn) *singleConnListener {
	ch := make(chan net.Conn, 1)
	ch <- conn
	return &singleConnListener{conn: conn, ch: ch}
}

func (l *singleConnListener) Accept() (net.Conn, error) {
	c, ok := <-l.ch
	if !ok {
		return nil, net.ErrClosed
	}
	l.mu.Lock()
	if !l.closed {
		l.closed = true
		close(l.ch)
	}
	l.mu.Unlock()
	return c, nil
}

func (l *singleConnListener) Close() error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if !l.closed {
		l.closed = true
		close(l.ch)
	}
	return nil
}

func (l *singleConnListener) Addr() net.Addr {
	if l.conn != nil && l.conn.LocalAddr() != nil {
		return l.conn.LocalAddr()
	}
	return &net.TCPAddr{}
}

func isPlainHTTPPrefix(b []byte) bool {
	for _, prefix := range [][]byte{
		[]byte("GET "),
		[]byte("POST "),
		[]byte("PUT "),
		[]byte("DELETE "),
		[]byte("HEAD "),
		[]byte("OPTIONS "),
		[]byte("PATCH "),
	} {
		if bytes.HasPrefix(b, prefix) {
			return true
		}
	}
	return false
}

func parseHTTPHostHeader(b []byte) string {
	r := bufio.NewReader(bytes.NewReader(b))
	// Skip request line
	if _, err := r.ReadString('\n'); err != nil {
		return ""
	}
	for {
		line, err := r.ReadString('\n')
		trimmed := strings.TrimSpace(line)
		if trimmed == "" {
			return ""
		}
		if len(trimmed) > 5 && strings.EqualFold(trimmed[:5], "host:") {
			return strings.TrimSpace(trimmed[5:])
		}
		if err != nil {
			return ""
		}
	}
}

// parseTLSClientHelloSNI parses the Server Name Indication extension from a TLS ClientHello record.
func parseTLSClientHelloSNI(data []byte) string {
	if len(data) < 5 || data[0] != 0x16 {
		return ""
	}
	recordLen := int(data[3])<<8 | int(data[4])
	if len(data) < 5+recordLen {
		// Partial record; still try parsing as far as available bytes go.
		recordLen = len(data) - 5
	}
	hs := data[5 : 5+recordLen]
	if len(hs) < 4 || hs[0] != 0x01 { // HandshakeType ClientHello
		return ""
	}
	hsLen := int(hs[1])<<16 | int(hs[2])<<8 | int(hs[3])
	if len(hs) < 4+hsLen {
		hsLen = len(hs) - 4
	}
	p := hs[4 : 4+hsLen]
	// Version (2) + Random (32)
	if len(p) < 34 {
		return ""
	}
	p = p[34:]
	// SessionID
	if len(p) < 1 {
		return ""
	}
	sidLen := int(p[0])
	if len(p) < 1+sidLen {
		return ""
	}
	p = p[1+sidLen:]
	// CipherSuites
	if len(p) < 2 {
		return ""
	}
	csLen := int(p[0])<<8 | int(p[1])
	if len(p) < 2+csLen {
		return ""
	}
	p = p[2+csLen:]
	// CompressionMethods
	if len(p) < 1 {
		return ""
	}
	cmLen := int(p[0])
	if len(p) < 1+cmLen {
		return ""
	}
	p = p[1+cmLen:]
	// Extensions
	if len(p) < 2 {
		return ""
	}
	extTotal := int(p[0])<<8 | int(p[1])
	p = p[2:]
	if extTotal < len(p) {
		p = p[:extTotal]
	}
	for len(p) >= 4 {
		extType := int(p[0])<<8 | int(p[1])
		extLen := int(p[2])<<8 | int(p[3])
		p = p[4:]
		if extLen > len(p) {
			return ""
		}
		if extType == 0x0000 { // server_name
			ext := p[:extLen]
			if len(ext) < 2 {
				return ""
			}
			listLen := int(ext[0])<<8 | int(ext[1])
			ext = ext[2:]
			if listLen < len(ext) {
				ext = ext[:listLen]
			}
			for len(ext) >= 3 {
				nameType := ext[0]
				nameLen := int(ext[1])<<8 | int(ext[2])
				ext = ext[3:]
				if nameLen > len(ext) {
					return ""
				}
				if nameType == 0x00 {
					return string(ext[:nameLen])
				}
				ext = ext[nameLen:]
			}
		}
		p = p[extLen:]
	}
	return ""
}
