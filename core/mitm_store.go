package core

import (
	"bytes"
	"compress/flate"
	"compress/gzip"
	"encoding/base64"
	"io"
	"mime"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/andybalholm/brotli"
	"github.com/klauspost/compress/zstd"
)

const (
	defaultMitmCaptureEntries = 2000
	defaultMitmMaxBodyBytes   = 2 << 20  // 2 MiB per side stored
	defaultMitmTotalBodyBytes = 48 << 20 // 48 MiB total body budget
)

type MitmApp struct {
	Process     string `json:"process"`
	ProcessPath string `json:"process-path,omitempty"`
	UID         *int   `json:"uid,omitempty"`
}

type MitmAction struct {
	Kind   string `json:"kind"`
	Phase  string `json:"phase,omitempty"`
	Detail string `json:"detail,omitempty"`
	Module string `json:"module,omitempty"`
}

type MitmRoute struct {
	Rule        string   `json:"rule"`
	RulePayload string   `json:"rule-payload"`
	Chains      []string `json:"chains"`
}

type MitmExchangeSummary struct {
	ID           int64    `json:"id"`
	Start        string   `json:"start"`
	Pending      bool     `json:"pending"`
	Duration     int64    `json:"duration"`
	Method       string   `json:"method"`
	URL          string   `json:"url"`
	Status       int      `json:"status"`
	RequestSize  int      `json:"request-size"`
	ResponseSize int      `json:"response-size"`
	Error        string   `json:"error,omitempty"`
	Host         string   `json:"host,omitempty"`
	Path         string   `json:"path,omitempty"`
	ContentType  string   `json:"content-type,omitempty"`
	StatusClass  string   `json:"status-class,omitempty"`
	Kind         string   `json:"kind,omitempty"`
	Rewritten    bool     `json:"rewritten"`
	ActionKinds  []string `json:"action-kinds,omitempty"`
	Answer       string   `json:"answer,omitempty"`
	ConnectionID string   `json:"connection-id,omitempty"`
	App          *MitmApp `json:"app,omitempty"`
}

type MitmExchange struct {
	ID             int64               `json:"id"`
	Start          string              `json:"start"`
	Pending        bool                `json:"pending"`
	Duration       int64               `json:"duration"`
	TTFB           int64               `json:"ttfb"`
	Method         string              `json:"method"`
	URL            string              `json:"url"`
	OriginalURL    string              `json:"original-url,omitempty"`
	Proto          string              `json:"proto,omitempty"`
	Status         int                 `json:"status"`
	Reason         string              `json:"reason,omitempty"`
	RequestSize    int                 `json:"request-size"`
	ResponseSize   int                 `json:"response-size"`
	Error          string              `json:"error,omitempty"`
	Connection     string              `json:"connection,omitempty"`
	RequestHeader  map[string][]string `json:"request-header"`
	ResponseHeader map[string][]string `json:"response-header"`
	Actions        []MitmAction        `json:"actions"`
	Route          *MitmRoute          `json:"route,omitempty"`
}

type MitmBody struct {
	Data      string `json:"data"`
	Truncated bool   `json:"truncated"`
	Encoding  string `json:"encoding,omitempty"`
}

type MitmExchangeList struct {
	Capturing bool                  `json:"capturing"`
	Since     string                `json:"since,omitempty"`
	Exchanges []MitmExchangeSummary `json:"exchanges"`
	Closed    bool                  `json:"closed"`
}

type MitmQueryPage struct {
	Capturing bool                  `json:"capturing"`
	Since     string                `json:"since,omitempty"`
	Version   int64                 `json:"version"`
	Oldest    int64                 `json:"oldest"`
	Held      int                   `json:"held"`
	Matched   int                   `json:"matched"`
	Exchanges []MitmExchangeSummary `json:"exchanges"`
	Next      *int64                `json:"next,omitempty"`
	Unmatched []int64               `json:"unmatched,omitempty"`
}

type MitmExchangesParams struct {
	ID         string `json:"id"`
	Connection any    `json:"connection,omitempty"`
}

type MitmQueryParams struct {
	Before *int64 `json:"before,omitempty"`
	Since  *int64 `json:"since,omitempty"`
	Limit  int    `json:"limit,omitempty"`
}

type MitmExchangeParams struct {
	ID int64 `json:"id"`
}

type MitmBodyParams struct {
	ID       int64 `json:"id"`
	Response bool  `json:"response"`
}

type storedMitmBody struct {
	raw       []byte
	truncated bool
	encoding  string
}

type storedMitmExchange struct {
	id             int64
	version        int64
	start          time.Time
	pending        bool
	duration       int64
	ttfb           int64
	method         string
	url            string
	originalURL    string
	proto          string
	status         int
	reason         string
	requestSize    int
	responseSize   int
	errMsg         string
	connectionID   string
	contentType    string
	answer         string
	app            *MitmApp
	route          *MitmRoute
	requestHeader  http.Header
	responseHeader http.Header
	actions        []MitmAction
	reqBody        storedMitmBody
	respBody       storedMitmBody
}

type mitmCaptureStore struct {
	mu             sync.RWMutex
	capturing      bool
	since          time.Time
	maxEntries     int
	maxTotalBodies int64
	pressureLevel  int32
	nextID         int64
	version        int64
	totalBodyBytes int64

	order        []*storedMitmExchange
	byID         map[int64]*storedMitmExchange
	byConnection map[string][]*storedMitmExchange
	closedConns  map[string]struct{}
}

func newMitmCaptureStore() *mitmCaptureStore {
	return &mitmCaptureStore{
		maxEntries:     defaultMitmCaptureEntries,
		maxTotalBodies: defaultMitmTotalBodyBytes,
		byID:           map[int64]*storedMitmExchange{},
		byConnection:   map[string][]*storedMitmExchange{},
		closedConns:    map[string]struct{}{},
	}
}

func (s *mitmCaptureStore) Configure(capturing bool, maxEntries int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if maxEntries <= 0 {
		maxEntries = defaultMitmCaptureEntries
	}
	s.maxEntries = maxEntries
	if capturing && !s.capturing {
		s.capturing = true
		if s.since.IsZero() {
			s.since = time.Now().UTC()
		}
		s.version++
	} else if !capturing && s.capturing {
		s.capturing = false
		s.version++
	}
	s.evictLocked()
}

func (s *mitmCaptureStore) IsCapturing() bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.capturing
}

func (s *mitmCaptureStore) SetPressure(level int32) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.pressureLevel = level
	if level >= 3 {
		for _, ex := range s.order {
			s.totalBodyBytes -= int64(len(ex.reqBody.raw) + len(ex.respBody.raw))
			ex.reqBody.raw = nil
			ex.reqBody.truncated = true
			ex.respBody.raw = nil
			ex.respBody.truncated = true
		}
		if s.totalBodyBytes < 0 {
			s.totalBodyBytes = 0
		}
	}
	s.evictLocked()
}

func (s *mitmCaptureStore) effectiveLimitsLocked() (int, int64) {
	entries := s.maxEntries
	if entries <= 0 {
		entries = defaultMitmCaptureEntries
	}
	bytesLimit := s.maxTotalBodies
	if bytesLimit <= 0 {
		bytesLimit = defaultMitmTotalBodyBytes
	}
	switch {
	case s.pressureLevel >= 3:
		entries = min(entries, 64)
		bytesLimit = 0
	case s.pressureLevel == 2:
		entries = min(entries, 256)
		bytesLimit = bytesLimit / 4
	case s.pressureLevel == 1:
		entries = max(entries/2, 128)
		bytesLimit = bytesLimit / 2
	}
	return entries, bytesLimit
}

func (s *mitmCaptureStore) StartExchange(
	connID string,
	method string,
	rawURL string,
	originalURL string,
	proto string,
	reqHeader http.Header,
	reqBody []byte,
	reqEncoding string,
	app *MitmApp,
	route *MitmRoute,
) int64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.capturing {
		return 0
	}
	s.nextID++
	s.version++
	id := s.nextID
	storedReq := makeStoredBody(reqBody, reqEncoding, defaultMitmMaxBodyBytes)
	ex := &storedMitmExchange{
		id:            id,
		version:       s.version,
		start:         time.Now().UTC(),
		pending:       true,
		method:        method,
		url:           rawURL,
		originalURL:   originalURL,
		proto:         proto,
		requestSize:   len(reqBody),
		connectionID:  connID,
		app:           app,
		route:         route,
		requestHeader: cloneHeader(reqHeader),
		reqBody:       storedReq,
	}
	s.order = append(s.order, ex)
	s.byID[id] = ex
	if connID != "" {
		s.byConnection[connID] = append(s.byConnection[connID], ex)
	}
	s.totalBodyBytes += int64(len(storedReq.raw))
	s.evictLocked()
	return id
}

func (s *mitmCaptureStore) FinishExchange(
	id int64,
	finalURL string,
	reqHeader http.Header,
	reqBody []byte,
	reqEncoding string,
	status int,
	reason string,
	respHeader http.Header,
	respBody []byte,
	respEncoding string,
	ttfb time.Duration,
	answer string,
	actions []MitmAction,
	route *MitmRoute,
	errMsg string,
) {
	if id == 0 {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	ex, ok := s.byID[id]
	if !ok {
		return
	}
	s.version++
	ex.version = s.version
	ex.pending = false
	ex.duration = time.Since(ex.start).Milliseconds()
	if ex.duration < 0 {
		ex.duration = 0
	}
	if ttfb > 0 {
		ex.ttfb = ttfb.Milliseconds()
	} else {
		ex.ttfb = ex.duration
	}
	if finalURL != "" {
		ex.url = finalURL
	}
	if reqHeader != nil {
		ex.requestHeader = cloneHeader(reqHeader)
	}
	if reqBody != nil {
		s.totalBodyBytes -= int64(len(ex.reqBody.raw))
		ex.reqBody = makeStoredBody(reqBody, reqEncoding, defaultMitmMaxBodyBytes)
		ex.requestSize = len(reqBody)
		s.totalBodyBytes += int64(len(ex.reqBody.raw))
	}
	ex.status = status
	ex.reason = reason
	ex.responseHeader = cloneHeader(respHeader)
	if respHeader != nil {
		ex.contentType = respHeader.Get("Content-Type")
	}
	s.totalBodyBytes -= int64(len(ex.respBody.raw))
	ex.respBody = makeStoredBody(respBody, respEncoding, defaultMitmMaxBodyBytes)
	ex.responseSize = len(respBody)
	s.totalBodyBytes += int64(len(ex.respBody.raw))
	ex.answer = answer
	if len(actions) > 0 {
		ex.actions = append([]MitmAction(nil), actions...)
	}
	if route != nil {
		ex.route = route
	}
	ex.errMsg = errMsg
	s.evictLocked()
}

func (s *mitmCaptureStore) MarkConnectionClosed(connID string) {
	if connID == "" {
		return
	}
	s.mu.Lock()
	s.closedConns[connID] = struct{}{}
	if len(s.closedConns) > 4096 {
		for k := range s.closedConns {
			if _, ok := s.byConnection[k]; !ok {
				delete(s.closedConns, k)
			}
		}
	}
	s.mu.Unlock()
}

func (s *mitmCaptureStore) evictLocked() {
	maxEntries, maxBytes := s.effectiveLimitsLocked()
	for len(s.order) > maxEntries {
		old := s.order[0]
		s.order = s.order[1:]
		delete(s.byID, old.id)
		s.totalBodyBytes -= int64(len(old.reqBody.raw) + len(old.respBody.raw))
		if old.connectionID != "" {
			list := s.byConnection[old.connectionID]
			if len(list) > 0 && list[0].id == old.id {
				list = list[1:]
			} else {
				list = slices.DeleteFunc(list, func(item *storedMitmExchange) bool { return item.id == old.id })
			}
			if len(list) == 0 {
				delete(s.byConnection, old.connectionID)
				delete(s.closedConns, old.connectionID)
			} else {
				s.byConnection[old.connectionID] = list
			}
		}
		if old.start.After(s.since) {
			s.since = old.start
		}
	}
	// Trim oldest bodies first if over total byte budget.
	for i := 0; i < len(s.order) && s.totalBodyBytes > maxBytes; i++ {
		ex := s.order[i]
		if len(ex.reqBody.raw) == 0 && len(ex.respBody.raw) == 0 {
			continue
		}
		s.totalBodyBytes -= int64(len(ex.reqBody.raw) + len(ex.respBody.raw))
		if len(ex.reqBody.raw) > 0 {
			ex.reqBody.raw = nil
			ex.reqBody.truncated = true
		}
		if len(ex.respBody.raw) > 0 {
			ex.respBody.raw = nil
			ex.respBody.truncated = true
		}
	}
	if s.totalBodyBytes < 0 {
		s.totalBodyBytes = 0
	}
}

func (s *mitmCaptureStore) ListForConnection(connID string) MitmExchangeList {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := MitmExchangeList{
		Capturing: s.capturing,
		Exchanges: []MitmExchangeSummary{},
	}
	if !s.since.IsZero() {
		out.Since = s.since.UTC().Format(time.RFC3339Nano)
	}
	if _, closed := s.closedConns[connID]; closed {
		out.Closed = true
	}
	list := s.byConnection[connID]
	for _, ex := range list {
		out.Exchanges = append(out.Exchanges, ex.toSummary())
	}
	return out
}

func (s *mitmCaptureStore) Query(params MitmQueryParams) MitmQueryPage {
	s.mu.RLock()
	defer s.mu.RUnlock()
	limit := params.Limit
	if limit <= 0 {
		limit = 200
	}
	if limit > 2000 {
		limit = 2000
	}
	out := MitmQueryPage{
		Capturing: s.capturing,
		Version:   s.version,
		Held:      len(s.order),
		Exchanges: []MitmExchangeSummary{},
	}
	if !s.since.IsZero() {
		out.Since = s.since.UTC().Format(time.RFC3339Nano)
	}
	if len(s.order) > 0 {
		out.Oldest = s.order[0].id
	}
	matchedCount := 0
	var lastIncludedID int64
	hasMore := false
	for i := len(s.order) - 1; i >= 0; i-- {
		ex := s.order[i]
		if params.Before != nil && ex.id >= *params.Before {
			continue
		}
		if params.Since != nil && ex.version <= *params.Since {
			continue
		}
		matchedCount++
		if len(out.Exchanges) < limit {
			out.Exchanges = append(out.Exchanges, ex.toSummary())
			lastIncludedID = ex.id
		} else {
			hasMore = true
		}
	}
	out.Matched = matchedCount
	if hasMore && lastIncludedID > 0 {
		next := lastIncludedID
		out.Next = &next
	}
	return out
}

func (s *mitmCaptureStore) GetExchange(id int64) *MitmExchange {
	s.mu.RLock()
	defer s.mu.RUnlock()
	ex, ok := s.byID[id]
	if !ok {
		return nil
	}
	detail := ex.toDetail()
	return &detail
}

func (s *mitmCaptureStore) GetBody(id int64, response bool) *MitmBody {
	s.mu.RLock()
	defer s.mu.RUnlock()
	ex, ok := s.byID[id]
	if !ok {
		return nil
	}
	b := ex.reqBody
	if response {
		b = ex.respBody
	}
	return &MitmBody{
		Data:      base64.StdEncoding.EncodeToString(b.raw),
		Truncated: b.truncated,
		Encoding:  b.encoding,
	}
}

func (ex *storedMitmExchange) toSummary() MitmExchangeSummary {
	dur := ex.duration
	if ex.pending {
		dur = time.Since(ex.start).Milliseconds()
		if dur < 0 {
			dur = 0
		}
	}
	host, path := splitURLHostPath(ex.url)
	actionKinds := uniqueActionKinds(ex.actions)
	return MitmExchangeSummary{
		ID:           ex.id,
		Start:        ex.start.UTC().Format(time.RFC3339Nano),
		Pending:      ex.pending,
		Duration:     dur,
		Method:       ex.method,
		URL:          ex.url,
		Status:       ex.status,
		RequestSize:  ex.requestSize,
		ResponseSize: ex.responseSize,
		Error:        ex.errMsg,
		Host:         host,
		Path:         path,
		ContentType:  ex.contentType,
		StatusClass:  classifyMitmStatus(ex.pending, ex.status, ex.errMsg),
		Kind:         classifyMitmKind(ex.contentType, path),
		Rewritten:    len(ex.actions) > 0,
		ActionKinds:  actionKinds,
		Answer:       ex.answer,
		ConnectionID: ex.connectionID,
		App:          ex.app,
	}
}

func (ex *storedMitmExchange) toDetail() MitmExchange {
	dur := ex.duration
	if ex.pending {
		dur = time.Since(ex.start).Milliseconds()
		if dur < 0 {
			dur = 0
		}
	}
	actions := ex.actions
	if actions == nil {
		actions = []MitmAction{}
	}
	reqHdr := map[string][]string{}
	for k, v := range ex.requestHeader {
		reqHdr[k] = append([]string(nil), v...)
	}
	respHdr := map[string][]string{}
	for k, v := range ex.responseHeader {
		respHdr[k] = append([]string(nil), v...)
	}
	return MitmExchange{
		ID:             ex.id,
		Start:          ex.start.UTC().Format(time.RFC3339Nano),
		Pending:        ex.pending,
		Duration:       dur,
		TTFB:           ex.ttfb,
		Method:         ex.method,
		URL:            ex.url,
		OriginalURL:    ex.originalURL,
		Proto:          ex.proto,
		Status:         ex.status,
		Reason:         ex.reason,
		RequestSize:    ex.requestSize,
		ResponseSize:   ex.responseSize,
		Error:          ex.errMsg,
		Connection:     ex.connectionID,
		RequestHeader:  reqHdr,
		ResponseHeader: respHdr,
		Actions:        actions,
		Route:          ex.route,
	}
}

func cloneHeader(h http.Header) http.Header {
	if h == nil {
		return http.Header{}
	}
	return h.Clone()
}

func splitURLHostPath(raw string) (string, string) {
	u, err := url.Parse(raw)
	if err != nil {
		return "", raw
	}
	p := u.RequestURI()
	if p == "" {
		p = "/"
	}
	return u.Host, p
}

func uniqueActionKinds(actions []MitmAction) []string {
	if len(actions) == 0 {
		return nil
	}
	seen := map[string]struct{}{}
	out := make([]string, 0, len(actions))
	for _, a := range actions {
		if a.Kind == "" {
			continue
		}
		if _, ok := seen[a.Kind]; !ok {
			seen[a.Kind] = struct{}{}
			out = append(out, a.Kind)
		}
	}
	return out
}

func classifyMitmStatus(pending bool, status int, errMsg string) string {
	if pending {
		return "pending"
	}
	if errMsg != "" && status == 0 {
		return "failed"
	}
	switch {
	case status >= 100 && status < 200:
		return "1xx"
	case status >= 200 && status < 300:
		return "2xx"
	case status >= 300 && status < 400:
		return "3xx"
	case status >= 400 && status < 500:
		return "4xx"
	case status >= 500 && status < 600:
		return "5xx"
	case errMsg != "":
		return "failed"
	default:
		return ""
	}
}

func classifyMitmKind(contentType, path string) string {
	mt, _, _ := mime.ParseMediaType(contentType)
	mt = strings.ToLower(mt)
	switch {
	case mt == "application/json" || strings.HasSuffix(mt, "+json"):
		return "json"
	case mt == "text/html" || mt == "application/xhtml+xml":
		return "html"
	case strings.Contains(mt, "javascript") || mt == "application/ecmascript":
		return "script"
	case mt == "text/css":
		return "css"
	case strings.HasPrefix(mt, "image/"):
		return "image"
	case strings.HasPrefix(mt, "font/") || strings.Contains(mt, "font"):
		return "font"
	case strings.HasPrefix(mt, "audio/") || strings.HasPrefix(mt, "video/"):
		return "media"
	case strings.HasPrefix(mt, "text/") || strings.Contains(mt, "xml"):
		return "text"
	}
	lowerPath := strings.ToLower(path)
	if q := strings.IndexByte(lowerPath, '?'); q >= 0 {
		lowerPath = lowerPath[:q]
	}
	switch {
	case strings.HasSuffix(lowerPath, ".json"):
		return "json"
	case strings.HasSuffix(lowerPath, ".js") || strings.HasSuffix(lowerPath, ".mjs"):
		return "script"
	case strings.HasSuffix(lowerPath, ".css"):
		return "css"
	case strings.HasSuffix(lowerPath, ".png") || strings.HasSuffix(lowerPath, ".jpg") ||
		strings.HasSuffix(lowerPath, ".jpeg") || strings.HasSuffix(lowerPath, ".gif") ||
		strings.HasSuffix(lowerPath, ".webp") || strings.HasSuffix(lowerPath, ".svg"):
		return "image"
	default:
		return "other"
	}
}

func makeStoredBody(raw []byte, contentEncoding string, limit int) storedMitmBody {
	if len(raw) == 0 {
		return storedMitmBody{}
	}
	decoded, leftoverEnc := decodeHTTPBody(raw, contentEncoding)
	truncated := false
	if limit > 0 && len(decoded) > limit {
		decoded = decoded[:limit]
		truncated = true
	}
	cp := make([]byte, len(decoded))
	copy(cp, decoded)
	return storedMitmBody{
		raw:       cp,
		truncated: truncated,
		encoding:  leftoverEnc,
	}
}

func decodeHTTPBody(raw []byte, contentEncoding string) ([]byte, string) {
	enc := strings.TrimSpace(strings.ToLower(contentEncoding))
	if enc == "" || enc == "identity" {
		return raw, ""
	}
	switch enc {
	case "gzip", "x-gzip":
		r, err := gzip.NewReader(bytes.NewReader(raw))
		if err != nil {
			return raw, enc
		}
		defer r.Close()
		out, err := io.ReadAll(io.LimitReader(r, maxMitmResourceFileSize))
		if err != nil {
			return raw, enc
		}
		return out, ""
	case "deflate":
		r := flate.NewReader(bytes.NewReader(raw))
		defer r.Close()
		out, err := io.ReadAll(io.LimitReader(r, maxMitmResourceFileSize))
		if err != nil {
			return raw, enc
		}
		return out, ""
	case "br":
		r := brotli.NewReader(bytes.NewReader(raw))
		out, err := io.ReadAll(io.LimitReader(r, maxMitmResourceFileSize))
		if err != nil {
			return raw, enc
		}
		return out, ""
	case "zstd":
		r, err := zstd.NewReader(bytes.NewReader(raw))
		if err != nil {
			return raw, enc
		}
		defer r.Close()
		out, err := io.ReadAll(io.LimitReader(r, maxMitmResourceFileSize))
		if err != nil {
			return raw, enc
		}
		return out, ""
	default:
		return raw, enc
	}
}
