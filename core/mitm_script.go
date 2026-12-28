package core

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/dop251/goja"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/log"
)

const (
	mitmKVStoreFileName = "store.json"
	maxMitmScriptLogs   = 256
	maxMitmScriptBytes  = 4 << 20
)

type MitmRunScriptParams struct {
	Name string `json:"name"`
}

type MitmScriptOutput struct {
	Logs   []string `json:"logs"`
	Result string   `json:"result"`
	Error  string   `json:"error"`
}

type mitmPersistentStore struct {
	mu     sync.Mutex
	dir    string
	loaded bool
	data   map[string]string
}

func newMitmPersistentStore() *mitmPersistentStore {
	return &mitmPersistentStore{
		data: map[string]string{},
	}
}

func (s *mitmPersistentStore) filePathLocked() string {
	dir := s.dir
	if dir == "" {
		dir = filepath.Join(C.Path.HomeDir(), mitmDirName)
	}
	return filepath.Join(dir, mitmKVStoreFileName)
}

func (s *mitmPersistentStore) ensureLoadedLocked() {
	if s.loaded {
		return
	}
	s.loaded = true
	raw, err := os.ReadFile(s.filePathLocked())
	if err != nil {
		return
	}
	var m map[string]string
	if json.Unmarshal(raw, &m) == nil && m != nil {
		s.data = m
	}
}

func (s *mitmPersistentStore) Read(key string) (string, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.ensureLoadedLocked()
	v, ok := s.data[key]
	return v, ok
}

func (s *mitmPersistentStore) Write(key, value string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.ensureLoadedLocked()
	if value == "" {
		delete(s.data, key)
	} else {
		s.data[key] = value
	}
	path := s.filePathLocked()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return false
	}
	raw, err := json.MarshalIndent(s.data, "", "  ")
	if err != nil {
		return false
	}
	return writeFileAtomically(path, raw, 0o600) == nil
}

type mitmScriptRequestInput struct {
	URL     string
	Method  string
	Headers http.Header
	Body    []byte
}

type mitmScriptResponseInput struct {
	Status  int
	Headers http.Header
	Body    []byte
}

type mitmScriptDoneResult struct {
	Called          bool
	Changed         bool
	DirectResponse  bool
	URL             string
	Headers         http.Header
	Body            []byte
	BodySet         bool
	ResponseStatus  int
	ResponseHeaders http.Header
	ResponseBody    []byte
	RawResult       string
	Logs            []string
	Err             error
}

func executeMitmScript(
	ctx context.Context,
	rule mitmScriptRule,
	reqIn *mitmScriptRequestInput,
	respIn *mitmScriptResponseInput,
	kvStore *mitmPersistentStore,
	dialThroughTunnel func(ctx context.Context, network, addr string) (net.Conn, error),
) mitmScriptDoneResult {
	var res mitmScriptDoneResult
	scriptPath := resolveMitmResourcePath(rule.scriptPath)
	if scriptPath == "" {
		res.Err = fmt.Errorf("script file not found: %s", rule.scriptPath)
		return res
	}
	info, err := os.Stat(scriptPath)
	if err != nil {
		res.Err = err
		return res
	}
	if info.Size() > maxMitmScriptBytes {
		res.Err = fmt.Errorf("script file exceeds %d bytes", maxMitmScriptBytes)
		return res
	}
	sourceBytes, err := os.ReadFile(scriptPath)
	if err != nil {
		res.Err = err
		return res
	}
	return executeMitmScriptSource(ctx, rule, string(sourceBytes), reqIn, respIn, kvStore, dialThroughTunnel)
}

func executeMitmScriptSource(
	ctx context.Context,
	rule mitmScriptRule,
	source string,
	reqIn *mitmScriptRequestInput,
	respIn *mitmScriptResponseInput,
	kvStore *mitmPersistentStore,
	dialThroughTunnel func(ctx context.Context, network, addr string) (net.Conn, error),
) mitmScriptDoneResult {
	var res mitmScriptDoneResult
	timeout := rule.timeout
	if timeout <= 0 {
		timeout = 10 * time.Second
	}
	runCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	vm := goja.New()
	var logsMu sync.Mutex
	appendLog := func(line string) {
		logsMu.Lock()
		if len(res.Logs) < maxMitmScriptLogs {
			res.Logs = append(res.Logs, line)
		}
		logsMu.Unlock()
	}

	// Event loop for async callbacks ($httpClient / setTimeout).
	tasks := make(chan func(), 64)
	pendingAsync := 0
	doneCalled := false
	var doneValue goja.Value

	// Interrupt VM on timeout/context cancel.
	stopInterrupt := make(chan struct{})
	go func() {
		select {
		case <-runCtx.Done():
			vm.Interrupt(errors.New("script timeout"))
		case <-stopInterrupt:
		}
	}()
	defer close(stopInterrupt)

	// console
	consoleObj := vm.NewObject()
	logFn := func(prefix string) func(goja.FunctionCall) goja.Value {
		return func(call goja.FunctionCall) goja.Value {
			parts := make([]string, len(call.Arguments))
			for i, a := range call.Arguments {
				parts[i] = formatJSValue(a)
			}
			msg := strings.Join(parts, " ")
			if prefix != "" {
				msg = prefix + msg
			}
			appendLog(msg)
			return goja.Undefined()
		}
	}
	_ = consoleObj.Set("log", logFn(""))
	_ = consoleObj.Set("info", logFn(""))
	_ = consoleObj.Set("warn", logFn("[warn] "))
	_ = consoleObj.Set("error", logFn("[error] "))
	_ = vm.Set("console", consoleObj)

	// $environment & $script
	_ = vm.Set("$environment", map[string]any{
		"system":        runtime.GOOS,
		"surge-version": "5.0.0",
		"surge-build":   "2000",
		"language":      "en",
	})
	_ = vm.Set("$script", map[string]any{
		"name":      rule.name,
		"type":      rule.kind,
		"startTime": time.Now().UTC().Format(time.RFC3339),
	})

	// $argument
	if rule.argumentJSON != "" {
		var parsed any
		if json.Unmarshal([]byte(rule.argumentJSON), &parsed) == nil {
			_ = vm.Set("$argument", parsed)
		} else {
			_ = vm.Set("$argument", rule.argumentJSON)
		}
	} else {
		_ = vm.Set("$argument", rule.argument)
	}

	// $persistentStore & Quantumult X $prefs
	psObj := vm.NewObject()
	_ = psObj.Set("read", func(call goja.FunctionCall) goja.Value {
		if len(call.Arguments) == 0 || kvStore == nil {
			return goja.Null()
		}
		if v, ok := kvStore.Read(call.Argument(0).String()); ok {
			return vm.ToValue(v)
		}
		return goja.Null()
	})
	_ = psObj.Set("write", func(call goja.FunctionCall) goja.Value {
		if len(call.Arguments) < 2 || kvStore == nil {
			return vm.ToValue(false)
		}
		val := ""
		if !goja.IsNull(call.Argument(0)) && !goja.IsUndefined(call.Argument(0)) {
			val = call.Argument(0).String()
		}
		key := call.Argument(1).String()
		return vm.ToValue(kvStore.Write(key, val))
	})
	_ = vm.Set("$persistentStore", psObj)

	prefsObj := vm.NewObject()
	_ = prefsObj.Set("valueForKey", func(call goja.FunctionCall) goja.Value {
		if len(call.Arguments) == 0 || kvStore == nil {
			return goja.Undefined()
		}
		if v, ok := kvStore.Read(call.Argument(0).String()); ok {
			return vm.ToValue(v)
		}
		return goja.Undefined()
	})
	_ = prefsObj.Set("setValueForKey", func(call goja.FunctionCall) goja.Value {
		if len(call.Arguments) < 2 || kvStore == nil {
			return vm.ToValue(false)
		}
		return vm.ToValue(kvStore.Write(call.Argument(1).String(), call.Argument(0).String()))
	})
	_ = vm.Set("$prefs", prefsObj)

	// $notification / $notify
	notifyFn := func(call goja.FunctionCall) goja.Value {
		parts := make([]string, 0, len(call.Arguments))
		for _, a := range call.Arguments {
			if !goja.IsNull(a) && !goja.IsUndefined(a) {
				if s := strings.TrimSpace(a.String()); s != "" {
					parts = append(parts, s)
				}
			}
		}
		if len(parts) > 0 {
			msg := "[notification] " + strings.Join(parts, " | ")
			appendLog(msg)
			log.Infoln("[MITM][%s] %s", rule.name, msg)
		}
		return goja.Undefined()
	}
	notifObj := vm.NewObject()
	_ = notifObj.Set("post", notifyFn)
	_ = vm.Set("$notification", notifObj)
	_ = vm.Set("$notify", notifyFn)

	// $done
	_ = vm.Set("$done", func(call goja.FunctionCall) goja.Value {
		if !doneCalled {
			doneCalled = true
			if len(call.Arguments) > 0 {
				doneValue = call.Argument(0)
			}
		}
		return goja.Undefined()
	})

	// setTimeout / clearTimeout
	var timerSeq int
	timers := map[int]*time.Timer{}
	_ = vm.Set("setTimeout", func(call goja.FunctionCall) goja.Value {
		cb, ok := goja.AssertFunction(call.Argument(0))
		if !ok {
			return vm.ToValue(0)
		}
		ms := int64(0)
		if len(call.Arguments) > 1 {
			ms = call.Argument(1).ToInteger()
		}
		if ms < 0 {
			ms = 0
		}
		timerSeq++
		id := timerSeq
		pendingAsync++
		timers[id] = time.AfterFunc(time.Duration(ms)*time.Millisecond, func() {
			select {
			case tasks <- func() {
				delete(timers, id)
				pendingAsync--
				_, _ = cb(goja.Undefined())
			}:
			case <-runCtx.Done():
			}
		})
		return vm.ToValue(id)
	})
	_ = vm.Set("clearTimeout", func(call goja.FunctionCall) goja.Value {
		id := int(call.Argument(0).ToInteger())
		if t, ok := timers[id]; ok {
			if t.Stop() {
				pendingAsync--
			}
			delete(timers, id)
		}
		return goja.Undefined()
	})
	defer func() {
		for _, t := range timers {
			t.Stop()
		}
	}()

	// $httpClient
	httpClient := &http.Client{
		Timeout: timeout,
		Transport: &http.Transport{
			DialContext: func(dctx context.Context, network, addr string) (net.Conn, error) {
				if dialThroughTunnel != nil {
					return dialThroughTunnel(dctx, network, addr)
				}
				return (&net.Dialer{Timeout: 10 * time.Second}).DialContext(dctx, network, addr)
			},
			TLSClientConfig: &tls.Config{InsecureSkipVerify: true},
		},
	}
	defer httpClient.CloseIdleConnections()

	makeHTTPMethod := func(method string) func(goja.FunctionCall) goja.Value {
		return func(call goja.FunctionCall) goja.Value {
			if len(call.Arguments) == 0 {
				return goja.Undefined()
			}
			rawURL, headers, bodyBytes, reqTimeout := parseJSHttpArgs(call.Argument(0))
			cb, hasCB := goja.AssertFunction(call.Argument(1))
			if !hasCB || rawURL == "" {
				return goja.Undefined()
			}
			pendingAsync++
			go func() {
				cctx := runCtx
				var ccancel context.CancelFunc
				if reqTimeout > 0 {
					cctx, ccancel = context.WithTimeout(runCtx, reqTimeout)
				}
				if ccancel != nil {
					defer ccancel()
				}
				req, err := http.NewRequestWithContext(cctx, method, rawURL, bytes.NewReader(bodyBytes))
				var respStatus int
				var respHeaders map[string]string
				var respBody string
				var errStr string
				if err != nil {
					errStr = err.Error()
				} else {
					for k, v := range headers {
						req.Header.Set(k, v)
					}
					resp, derr := httpClient.Do(req)
					if derr != nil {
						errStr = derr.Error()
					} else {
						rawResp, _ := io.ReadAll(io.LimitReader(resp.Body, maxMitmScriptBytes))
						_ = resp.Body.Close()
						decoded, _ := decodeHTTPBody(rawResp, resp.Header.Get("Content-Encoding"))
						respStatus = resp.StatusCode
						respHeaders = headerToFlatMap(resp.Header)
						respBody = string(decoded)
					}
				}
				select {
				case tasks <- func() {
					pendingAsync--
					var errVal goja.Value = goja.Null()
					if errStr != "" {
						errVal = vm.ToValue(errStr)
					}
					respObj := map[string]any{
						"status":     respStatus,
						"statusCode": respStatus,
						"headers":    respHeaders,
					}
					_, _ = cb(goja.Undefined(), errVal, vm.ToValue(respObj), vm.ToValue(respBody))
				}:
				case <-runCtx.Done():
				}
			}()
			return goja.Undefined()
		}
	}
	httpClientObj := vm.NewObject()
	for _, m := range []string{"get", "post", "put", "delete", "head", "patch"} {
		_ = httpClientObj.Set(m, makeHTTPMethod(strings.ToUpper(m)))
	}
	_ = vm.Set("$httpClient", httpClientObj)

	// $request / $response
	if reqIn != nil {
		reqMap := map[string]any{
			"url":     reqIn.URL,
			"method":  reqIn.Method,
			"headers": headerToFlatMap(reqIn.Headers),
		}
		if rule.requiresBody || len(reqIn.Body) > 0 {
			if rule.binaryBodyMode {
				reqMap["body"] = vm.NewArrayBuffer(reqIn.Body)
			} else {
				reqMap["body"] = string(reqIn.Body)
			}
		}
		_ = vm.Set("$request", reqMap)
	}
	if respIn != nil {
		respMap := map[string]any{
			"status":     respIn.Status,
			"statusCode": respIn.Status,
			"headers":    headerToFlatMap(respIn.Headers),
		}
		if rule.requiresBody || len(respIn.Body) > 0 {
			if rule.binaryBodyMode {
				respMap["body"] = vm.NewArrayBuffer(respIn.Body)
			} else {
				respMap["body"] = string(respIn.Body)
			}
		}
		_ = vm.Set("$response", respMap)
	}

	if _, err := vm.RunString(source); err != nil {
		res.Err = err
		return res
	}

	for !doneCalled && pendingAsync > 0 {
		select {
		case fn := <-tasks:
			fn()
		case <-runCtx.Done():
			res.Err = errors.New("script timeout")
			return res
		}
	}

	if !doneCalled {
		return res
	}
	res.Called = true
	if doneValue == nil || goja.IsUndefined(doneValue) || goja.IsNull(doneValue) {
		return res
	}
	exported := doneValue.Export()
	if rawJSON, err := json.Marshal(exported); err == nil {
		res.RawResult = string(rawJSON)
	} else {
		res.RawResult = fmt.Sprint(exported)
	}

	obj, ok := exported.(map[string]any)
	if !ok {
		return res
	}
	if rule.kind == "http-request" {
		if respAny, hasResp := obj["response"]; hasResp {
			if respMap, ok := respAny.(map[string]any); ok {
				res.DirectResponse = true
				res.Changed = true
				res.ResponseStatus = parseJSStatus(respMap, http.StatusOK)
				res.ResponseHeaders = parseJSHeaders(respMap["headers"])
				res.ResponseBody, _ = parseJSBody(respMap["body"])
				return res
			}
		}
		if u, ok := obj["url"].(string); ok && u != "" {
			if _, perr := url.Parse(u); perr == nil {
				res.URL = u
				res.Changed = true
			}
		}
		if h, has := obj["headers"]; has {
			res.Headers = parseJSHeaders(h)
			res.Changed = true
		}
		if b, has := obj["body"]; has {
			res.Body, res.BodySet = parseJSBody(b)
			if res.BodySet {
				res.Changed = true
			}
		}
	} else if rule.kind == "http-response" {
		if st := parseJSStatus(obj, 0); st > 0 {
			res.ResponseStatus = st
			res.Changed = true
		}
		if h, has := obj["headers"]; has {
			res.ResponseHeaders = parseJSHeaders(h)
			res.Changed = true
		}
		if b, has := obj["body"]; has {
			res.ResponseBody, res.BodySet = parseJSBody(b)
			if res.BodySet {
				res.Changed = true
			}
		}
	}
	return res
}

func formatJSValue(v goja.Value) string {
	if v == nil || goja.IsUndefined(v) {
		return "undefined"
	}
	if goja.IsNull(v) {
		return "null"
	}
	exp := v.Export()
	switch val := exp.(type) {
	case string:
		return val
	case map[string]any, []any:
		if b, err := json.Marshal(val); err == nil {
			return string(b)
		}
	}
	return v.String()
}

func headerToFlatMap(h http.Header) map[string]string {
	out := make(map[string]string, len(h))
	for k, vals := range h {
		if len(vals) > 0 {
			out[k] = strings.Join(vals, ", ")
		}
	}
	return out
}

func parseJSHttpArgs(arg goja.Value) (string, map[string]string, []byte, time.Duration) {
	if arg == nil || goja.IsUndefined(arg) || goja.IsNull(arg) {
		return "", nil, nil, 0
	}
	exp := arg.Export()
	if s, ok := exp.(string); ok {
		return s, nil, nil, 0
	}
	m, ok := exp.(map[string]any)
	if !ok {
		return "", nil, nil, 0
	}
	u, _ := m["url"].(string)
	hdrs := map[string]string{}
	if hm, ok := m["headers"].(map[string]any); ok {
		for k, v := range hm {
			hdrs[k] = fmt.Sprint(v)
		}
	}
	body, _ := parseJSBody(m["body"])
	var timeout time.Duration
	switch tv := m["timeout"].(type) {
	case int64:
		if tv > 0 {
			timeout = time.Duration(tv) * time.Second
		}
	case float64:
		if tv > 0 {
			timeout = time.Duration(tv * float64(time.Second))
		}
	}
	return u, hdrs, body, timeout
}

func parseJSStatus(m map[string]any, fallback int) int {
	for _, key := range []string{"status", "statusCode"} {
		v, ok := m[key]
		if !ok || v == nil {
			continue
		}
		switch sv := v.(type) {
		case int64:
			if sv >= 100 && sv <= 599 {
				return int(sv)
			}
		case float64:
			if sv >= 100 && sv <= 599 {
				return int(sv)
			}
		case string:
			// Handles "HTTP/1.1 200 OK" or "200"
			fields := strings.Fields(sv)
			for _, f := range fields {
				if n, err := strconv.Atoi(f); err == nil && n >= 100 && n <= 599 {
					return n
				}
			}
		}
	}
	return fallback
}

func parseJSHeaders(v any) http.Header {
	hdr := make(http.Header)
	m, ok := v.(map[string]any)
	if !ok {
		return hdr
	}
	for k, val := range m {
		if val == nil {
			continue
		}
		switch tv := val.(type) {
		case []any:
			for _, item := range tv {
				hdr.Add(k, fmt.Sprint(item))
			}
		default:
			hdr.Set(k, fmt.Sprint(tv))
		}
	}
	return hdr
}

func parseJSBody(v any) ([]byte, bool) {
	if v == nil {
		return nil, false
	}
	switch bv := v.(type) {
	case string:
		return []byte(bv), true
	case []byte:
		return bv, true
	case goja.ArrayBuffer:
		return append([]byte(nil), bv.Bytes()...), true
	default:
		if b, err := json.Marshal(bv); err == nil {
			return b, true
		}
		return []byte(fmt.Sprint(bv)), true
	}
}
