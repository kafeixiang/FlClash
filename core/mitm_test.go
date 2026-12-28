package core

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"strings"
	"testing"
	"time"

	C "github.com/metacubex/mihomo/constant"
)

func TestMitmCAGenerateReloadAndIssueLeaf(t *testing.T) {
	dir := t.TempDir()
	ca := newMitmCAState()
	ca.setDirForTest(dir)

	if info, err := ca.Get(); err != nil || info != nil {
		t.Fatalf("expected nil CA before generation, got info=%v err=%v", info, err)
	}

	cert1, err := ca.Generate()
	if err != nil {
		t.Fatalf("Generate failed: %v", err)
	}
	if !strings.HasPrefix(cert1.Subject, "FlClash CA ") {
		t.Fatalf("unexpected CA subject: %q", cert1.Subject)
	}
	if strings.Count(cert1.Fingerprint, ":") != 31 {
		t.Fatalf("expected 32-byte SHA-256 fingerprint, got %q", cert1.Fingerprint)
	}

	// Reload from disk in a fresh state instance.
	ca2 := newMitmCAState()
	ca2.setDirForTest(dir)
	reloaded, err := ca2.Get()
	if err != nil || reloaded == nil {
		t.Fatalf("reload failed: info=%v err=%v", reloaded, err)
	}
	if reloaded.Fingerprint != cert1.Fingerprint {
		t.Fatalf("fingerprint mismatch after reload: %q != %q", reloaded.Fingerprint, cert1.Fingerprint)
	}

	// Issue a leaf certificate and verify it against the CA.
	leafPEM, err := ca2.IssuePEM("mitm-check.flclash.invalid")
	if err != nil {
		t.Fatalf("IssuePEM failed: %v", err)
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM([]byte(reloaded.PEM)) {
		t.Fatal("failed to parse CA PEM")
	}
	block, _ := pem.Decode([]byte(leafPEM))
	if block == nil {
		t.Fatal("failed to decode leaf PEM")
	}
	leaf, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		t.Fatalf("parse leaf cert: %v", err)
	}
	if _, err := leaf.Verify(x509.VerifyOptions{
		DNSName: "mitm-check.flclash.invalid",
		Roots:   roots,
	}); err != nil {
		t.Fatalf("leaf certificate verification failed: %v", err)
	}

	// Regenerating CA yields a new fingerprint.
	cert2, err := ca2.Generate()
	if err != nil {
		t.Fatalf("regenerate failed: %v", err)
	}
	if cert2.Fingerprint == cert1.Fingerprint {
		t.Fatal("expected regenerated CA to have a different fingerprint")
	}
}

func TestMitmValidateAndRuleMatching(t *testing.T) {
	issues := validateMitmRules(MitmRulesInput{
		Hostname:            []string{"*.example.com", "-no.example.com", "bad:99999"},
		URLRewrite:          []string{"^https://ad\\.example\\.com/ _ reject", "^https://a\\.test/ unknown-op"},
		HeaderRewrite:       []string{"http-request ^https://api\\.example\\.com/ header-add X-Test 1", "http-request ^https://x/ bad-op X"},
		BodyRewrite:         []string{"http-response-jq ^https://api\\.example\\.com/ .ad = null", "http-response-jq ^https://x/ .["},
		MapLocal:            []string{`^https://mock\\.example\\.com/ data-type=text data="ok" status-code=201`},
		ClientSourceAddress: []string{"192.168.1.0/24", "not-an-ip"},
		Script:              []string{`demo = type=http-response, pattern=^https://api\\.example\\.com/, script-path=demo.js`, `broken = type=bogus`},
	})
	if len(issues["hostname"]) != 1 || issues["hostname"][0].Index != 2 {
		t.Fatalf("unexpected hostname issues: %+v", issues["hostname"])
	}
	if len(issues["url-rewrite"]) != 1 || issues["url-rewrite"][0].Index != 1 {
		t.Fatalf("unexpected url-rewrite issues: %+v", issues["url-rewrite"])
	}
	if len(issues["header-rewrite"]) != 1 || issues["header-rewrite"][0].Index != 1 {
		t.Fatalf("unexpected header-rewrite issues: %+v", issues["header-rewrite"])
	}
	if len(issues["body-rewrite"]) != 1 || issues["body-rewrite"][0].Index != 1 {
		t.Fatalf("unexpected body-rewrite issues: %+v", issues["body-rewrite"])
	}
	if len(issues["client-source-address"]) != 1 || issues["client-source-address"][0].Index != 1 {
		t.Fatalf("unexpected source issues: %+v", issues["client-source-address"])
	}
	if len(issues["script"]) != 1 || issues["script"][0].Index != 1 {
		t.Fatalf("unexpected script issues: %+v", issues["script"])
	}

	compiled := compileMitmConfig(&MitmConfig{
		Enable:              true,
		Hostname:            []string{"-skip.example.com", "*.example.com"},
		ClientSourceAddress: []string{"-10.0.0.5", "10.0.0.0/24"},
		URLRewrite:          []string{`^https://old\.example\.com/(.*) https://new.example.com/$1 302`},
		HeaderRewrite:       []string{`http-request ^https://api\.example\.com/ header-add X-Added yes`},
		BodyRewrite:         []string{`http-response-jq ^https://api\.example\.com/ .ads = []`},
	})
	if compiled.matchHostname("skip.example.com", 443) {
		t.Fatal("excluded host should not match")
	}
	if !compiled.matchHostname("api.example.com", 443) {
		t.Fatal("wildcard host should match")
	}
	if compiled.matchClientSource(netip.MustParseAddr("10.0.0.5")) {
		t.Fatal("excluded client IP should not match")
	}
	if !compiled.matchClientSource(netip.MustParseAddr("10.0.0.6")) {
		t.Fatal("included client IP should match")
	}

	req := &http.Request{Method: "GET", URL: mustParseURL("https://old.example.com/hello"), Header: http.Header{}}
	ans, st, hdr, _, _, _ := applyURLRewrite(compiled.urlRewrites, req)
	if ans != "redirect" || st != http.StatusFound || hdr.Get("Location") != "https://new.example.com/hello" {
		t.Fatalf("unexpected redirect rewrite: ans=%q st=%d loc=%q", ans, st, hdr.Get("Location"))
	}

	rewritten, actions := applyBodyRewrites(compiled.bodyRewrites, "http-response", "https://api.example.com/v1", "", "", []byte(`{"ok":true,"ads":[1,2]}`))
	if len(actions) != 1 {
		t.Fatalf("expected 1 jq action, got %+v", actions)
	}
	var doc map[string]any
	if err := json.Unmarshal(rewritten, &doc); err != nil {
		t.Fatalf("unmarshal jq output: %v", err)
	}
	if ads, ok := doc["ads"].([]any); !ok || len(ads) != 0 {
		t.Fatalf("expected empty ads array, got %s", string(rewritten))
	}
}

func TestMitmGojaScriptExecution(t *testing.T) {
	kv := newMitmPersistentStore()
	kv.dir = t.TempDir()

	// 1. Response body modification + persistentStore + console.log
	rule := mitmScriptRule{
		name:         "strip-ad",
		kind:         "http-response",
		requiresBody: true,
		timeout:      5 * time.Second,
		argument:     "vip=1",
	}
	src := `
		console.log("arg:", $argument);
		$persistentStore.write("hello", "k1");
		var data = JSON.parse($response.body);
		data.ad = false;
		data.saved = $persistentStore.read("k1");
		$done({ status: 200, headers: { "X-Script": "ran" }, body: JSON.stringify(data) });
	`
	res := executeMitmScriptSource(
		context.Background(),
		rule,
		src,
		&mitmScriptRequestInput{URL: "https://api.example.com/feed", Method: "GET", Headers: http.Header{}},
		&mitmScriptResponseInput{Status: 200, Headers: http.Header{}, Body: []byte(`{"ad":true}`)},
		kv,
		nil,
	)
	if res.Err != nil {
		t.Fatalf("script error: %v", res.Err)
	}
	if !res.Changed || res.ResponseHeaders.Get("X-Script") != "ran" {
		t.Fatalf("unexpected script result: %+v", res)
	}
	if !strings.Contains(string(res.ResponseBody), `"ad":false`) || !strings.Contains(string(res.ResponseBody), `"saved":"hello"`) {
		t.Fatalf("unexpected script body: %s", string(res.ResponseBody))
	}
	if len(res.Logs) != 1 || !strings.Contains(res.Logs[0], "vip=1") {
		t.Fatalf("unexpected script logs: %+v", res.Logs)
	}

	// 2. Direct response from http-request script
	reqRule := mitmScriptRule{name: "mock-req", kind: "http-request", timeout: 5 * time.Second}
	res2 := executeMitmScriptSource(
		context.Background(),
		reqRule,
		`$done({ response: { status: 418, headers: { "Content-Type": "text/plain" }, body: "teapot" } });`,
		&mitmScriptRequestInput{URL: "https://api.example.com/tea", Method: "GET", Headers: http.Header{}},
		nil,
		kv,
		nil,
	)
	if res2.Err != nil || !res2.DirectResponse || res2.ResponseStatus != 418 || string(res2.ResponseBody) != "teapot" {
		t.Fatalf("unexpected direct response: %+v", res2)
	}

	// 3. Timeout enforcement on infinite loop
	timeoutRule := mitmScriptRule{name: "hang", kind: "generic", timeout: 150 * time.Millisecond}
	res3 := executeMitmScriptSource(context.Background(), timeoutRule, `while (true) {}`, nil, nil, kv, nil)
	if res3.Err == nil {
		t.Fatal("expected timeout error on infinite loop script")
	}
}

func TestMitmCaptureStoreQueryDecompressAndPressure(t *testing.T) {
	store := newMitmCaptureStore()
	store.Configure(true, 10)

	var gz bytes.Buffer
	zw := gzip.NewWriter(&gz)
	_, _ = zw.Write([]byte(`{"hello":"world"}`))
	_ = zw.Close()

	id1 := store.StartExchange("conn-1", "GET", "https://a.test/1", "https://a.test/1", "HTTP/1.1", http.Header{}, nil, "", nil, nil)
	store.FinishExchange(id1, "https://a.test/1", http.Header{}, nil, "", 200, "OK", http.Header{"Content-Type": {"application/json"}, "Content-Encoding": {"gzip"}}, gz.Bytes(), "gzip", 5*time.Millisecond, "", nil, nil, "")

	id2 := store.StartExchange("conn-1", "POST", "https://a.test/2", "https://a.test/2", "HTTP/1.1", http.Header{}, []byte("req"), "", nil, nil)
	store.FinishExchange(id2, "https://a.test/2", http.Header{}, []byte("req"), "", 502, "Bad Gateway", http.Header{"Content-Type": {"text/plain"}}, []byte("err"), "", 10*time.Millisecond, "", []MitmAction{{Kind: "header-rewrite"}}, nil, "")

	page := store.Query(MitmQueryParams{Limit: 1})
	if !page.Capturing || page.Held != 2 || page.Matched != 2 || len(page.Exchanges) != 1 || page.Exchanges[0].ID != id2 || page.Next == nil {
		t.Fatalf("unexpected page 1: %+v", page)
	}
	if page.Exchanges[0].StatusClass != "5xx" || !page.Exchanges[0].Rewritten {
		t.Fatalf("unexpected summary metadata: %+v", page.Exchanges[0])
	}

	page2 := store.Query(MitmQueryParams{Before: page.Next, Limit: 5})
	if len(page2.Exchanges) != 1 || page2.Exchanges[0].ID != id1 || page2.Exchanges[0].Kind != "json" {
		t.Fatalf("unexpected page 2: %+v", page2)
	}

	body := store.GetBody(id1, true)
	if body == nil || body.Encoding != "" {
		t.Fatalf("expected decompressed body, got %+v", body)
	}
	decoded, err := base64.StdEncoding.DecodeString(body.Data)
	if err != nil || string(decoded) != `{"hello":"world"}` {
		t.Fatalf("unexpected decoded body: %q err=%v", string(decoded), err)
	}

	// Emergency memory pressure clears stored bodies.
	store.SetPressure(3)
	bodyAfter := store.GetBody(id1, true)
	if bodyAfter == nil || !bodyAfter.Truncated || bodyAfter.Data != "" {
		t.Fatalf("expected truncated empty body after level 3 pressure, got %+v", bodyAfter)
	}
}

type mockDialTunnel struct {
	targetAddr string
}

func (m *mockDialTunnel) HandleTCPConn(conn net.Conn, metadata *C.Metadata) {
	defer conn.Close()
	up, err := net.DialTimeout("tcp", m.targetAddr, 5*time.Second)
	if err != nil {
		return
	}
	defer up.Close()
	go func() {
		_, _ = io.Copy(up, conn)
		_ = up.Close()
	}()
	_, _ = io.Copy(conn, up)
}

func (m *mockDialTunnel) HandleUDPPacket(packet C.UDPPacket, metadata *C.Metadata) {
	packet.Drop()
}

func (m *mockDialTunnel) NatTable() C.NatTable { return nil }

func TestMitmEndToEndHTTPSDecryptionAndRewrite(t *testing.T) {
	upstream := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("X-Upstream-Saw", r.Header.Get("X-Injected"))
		_, _ = w.Write([]byte(`{"status":"ok","ad":"remove-me"}`))
	}))
	defer upstream.Close()
	upURL, _ := url.Parse(upstream.URL)

	mgr := newMitmManager()
	mgr.ca.setDirForTest(t.TempDir())
	caInfo, err := mgr.ca.Generate()
	if err != nil {
		t.Fatalf("generate CA: %v", err)
	}
	decryptTLS := true
	mgr.SetCapture(true)
	mgr.ApplyConfig(&MitmConfig{
		Enable:               true,
		Hostname:             []string{"intercept.test"},
		SkipServerCertVerify: true,
		DecryptTLS:           &decryptTLS,
		CAFingerprint:        caInfo.Fingerprint,
		HeaderRewrite:        []string{`http-request ^https://intercept\.test/ header-add X-Injected hello-mitm`},
		BodyRewrite:          []string{`http-response-jq ^https://intercept\.test/ del(.ad)`},
	})

	mt := newMitmTunnel(&mockDialTunnel{targetAddr: upURL.Host}, mgr)

	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM([]byte(caInfo.PEM)) {
		t.Fatal("append CA PEM failed")
	}

	client := &http.Client{
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
				c1, c2 := net.Pipe()
				go mt.HandleTCPConn(c2, &C.Metadata{
					NetWork: C.TCP,
					Host:    "intercept.test",
					DstPort: 443,
				})
				return c1, nil
			},
			TLSClientConfig: &tls.Config{
				ServerName: "intercept.test",
				RootCAs:    roots,
			},
		},
	}
	defer client.CloseIdleConnections()

	resp, err := client.Get("https://intercept.test/api/v1")
	if err != nil {
		t.Fatalf("MITM HTTPS GET failed: %v", err)
	}
	defer resp.Body.Close()
	bodyBytes, _ := io.ReadAll(resp.Body)

	if resp.Header.Get("X-Upstream-Saw") != "hello-mitm" {
		t.Fatalf("expected upstream to receive injected request header, got %q", resp.Header.Get("X-Upstream-Saw"))
	}
	if strings.Contains(string(bodyBytes), "remove-me") || !strings.Contains(string(bodyBytes), `"status":"ok"`) {
		t.Fatalf("expected jq response body rewrite, got %s", string(bodyBytes))
	}

	// Verify exchange was captured in store.
	page := mgr.store.Query(MitmQueryParams{Limit: 10})
	if page.Held != 1 || page.Exchanges[0].URL != "https://intercept.test/api/v1" || !page.Exchanges[0].Rewritten {
		t.Fatalf("unexpected captured page: %+v", page)
	}
}

func mustParseURL(raw string) *url.URL {
	u, err := url.Parse(raw)
	if err != nil {
		panic(err)
	}
	return u
}
