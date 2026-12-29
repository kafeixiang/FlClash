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
	"sort"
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

type MitmFilter struct {
	Statuses  []string `json:"statuses,omitempty"`
	Methods   []string `json:"methods,omitempty"`
	Kinds     []string `json:"kinds,omitempty"`
	Hosts     []string `json:"hosts,omitempty"`
	Apps      []string `json:"apps,omitempty"`
	Rewritten *bool    `json:"rewritten,omitempty"`
	SlowMs    *int64   `json:"slowMs,omitempty"`
	Text      string   `json:"text,omitempty"`
	From      *int64   `json:"from,omitempty"`
	To        *int64   `json:"to,omitempty"`
}

type MitmFacets struct {
	Status map[string]int `json:"status"`
	Method map[string]int `json:"method"`
	Kind   map[string]int `json:"kind"`
	App    map[string]int `json:"app"`
}

type MitmRateBucket struct {
	Time     int64 `json:"t"`
	Requests int   `json:"requests"`
	Errors   int   `json:"errors"`
}

type MitmQueryPage struct {
	Capturing      bool                  `json:"capturing"`
	Since          string                `json:"since,omitempty"`
	Version        int64                 `json:"version"`
	Oldest         int64                 `json:"oldest"`
	Held           int                   `json:"held"`
	Matched        int                   `json:"matched"`
	Exchanges      []MitmExchangeSummary `json:"exchanges"`
	Next           *int64                `json:"next,omitempty"`
	Unmatched      []int64               `json:"unmatched,omitempty"`
	Facets         *MitmFacets           `json:"facets,omitempty"`
	Rate           []MitmRateBucket      `json:"rate,omitempty"`
	MedianDuration *int64                `json:"median-duration,omitempty"`
}

type MitmExchangesParams struct {
	ID         string `json:"id"`
	Connection any    `json:"connection,omitempty"`
}

type MitmQueryParams struct {
	Filter   *MitmFilter `json:"filter,omitempty"`
	Before   *int64      `json:"before,omitempty"`
	Since    *int64      `json:"since,omitempty"`
	Limit    int         `json:"limit,omitempty"`
	Facets   bool        `json:"facets,omitempty"`
	RateFrom *int64      `json:"rateFrom,omitempty"`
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
		s.since = time.Now().UTC()
		s.version++
	} else if !capturing && s.capturing {
		// Capture is memory-only: turning it off releases buffered records immediately.
		s.capturing = false
		s.since = time.Time{}
		s.order = nil
		clear(s.byID)
		clear(s.byConnection)
		clear(s.closedConns)
		s.totalBodyBytes = 0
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
	storedReq := makeStoredBody(reqBody, false, reqEncoding, defaultMitmMaxBodyBytes)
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
	reqTotalSize int,
	reqTruncated bool,
	reqEncoding string,
	status int,
	reason string,
	respHeader http.Header,
	respBody []byte,
	respTotalSize int,
	respTruncated bool,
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
	if reqBody != nil || reqTotalSize > 0 {
		s.totalBodyBytes -= int64(len(ex.reqBody.raw))
		ex.reqBody = makeStoredBody(reqBody, reqTruncated, reqEncoding, defaultMitmMaxBodyBytes)
		if reqTotalSize > 0 {
			ex.requestSize = reqTotalSize
		} else {
			ex.requestSize = len(reqBody)
		}
		s.totalBodyBytes += int64(len(ex.reqBody.raw))
	}
	ex.status = status
	ex.reason = reason
	ex.responseHeader = cloneHeader(respHeader)
	if respHeader != nil {
		ex.contentType = respHeader.Get("Content-Type")
	}
	s.totalBodyBytes -= int64(len(ex.respBody.raw))
	ex.respBody = makeStoredBody(respBody, respTruncated, respEncoding, defaultMitmMaxBodyBytes)
	if respTotalSize > 0 {
		ex.responseSize = respTotalSize
	} else {
		ex.responseSize = len(respBody)
	}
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
		limit = 64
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

	var facets *MitmFacets
	if params.Facets {
		facets = &MitmFacets{
			Status: map[string]int{},
			Method: map[string]int{},
			Kind:   map[string]int{},
			App:    map[string]int{},
		}
	}
	var rateBuckets map[int64]*MitmRateBucket
	if params.RateFrom != nil {
		rateBuckets = map[int64]*MitmRateBucket{}
	}
	var completedDurations []int64

	filter := params.Filter
	matchedCount := 0
	var lastIncludedID int64
	hasMore := false

	for i := len(s.order) - 1; i >= 0; i-- {
		ex := s.order[i]
		sum := ex.toSummary()

		if facets != nil {
			accumulateFacets(facets, sum, ex.start, filter)
		}

		matches := matchesMitmFilter(sum, ex.start, filter, "")
		if !matches {
			if params.Since != nil && ex.version > *params.Since {
				out.Unmatched = append(out.Unmatched, ex.id)
			}
			continue
		}

		matchedCount++
		if !ex.pending {
			completedDurations = append(completedDurations, sum.Duration)
		}
		if rateBuckets != nil {
			ms := ex.start.UnixMilli()
			if ms >= *params.RateFrom {
				bucket := (ms / 1000) * 1000
				b := rateBuckets[bucket]
				if b == nil {
					b = &MitmRateBucket{Time: bucket}
					rateBuckets[bucket] = b
				}
				b.Requests++
				if isFailedStatus(sum) {
					b.Errors++
				}
			}
		}

		if params.Before != nil && ex.id >= *params.Before {
			continue
		}
		if params.Since != nil && ex.version <= *params.Since {
			continue
		}
		if len(out.Exchanges) < limit {
			out.Exchanges = append(out.Exchanges, sum)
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
	if facets != nil {
		out.Facets = facets
	}
	if rateBuckets != nil {
		buckets := make([]MitmRateBucket, 0, len(rateBuckets))
		for _, b := range rateBuckets {
			buckets = append(buckets, *b)
		}
		sort.Slice(buckets, func(i, j int) bool { return buckets[i].Time < buckets[j].Time })
		out.Rate = buckets
	}
	if len(completedDurations) > 0 {
		sort.Slice(completedDurations, func(i, j int) bool { return completedDurations[i] < completedDurations[j] })
		med := completedDurations[len(completedDurations)/2]
		out.MedianDuration = &med
	}
	return out
}

func accumulateFacets(f *MitmFacets, sum MitmExchangeSummary, start time.Time, filter *MitmFilter) {
	if matchesMitmFilter(sum, start, filter, "status") && sum.StatusClass != "" {
		f.Status[sum.StatusClass]++
	}
	if matchesMitmFilter(sum, start, filter, "method") && sum.Method != "" {
		f.Method[sum.Method]++
	}
	if matchesMitmFilter(sum, start, filter, "kind") && sum.Kind != "" {
		f.Kind[sum.Kind]++
	}
	if matchesMitmFilter(sum, start, filter, "app") {
		appName := ""
		if sum.App != nil {
			appName = sum.App.Process
		}
		f.App[appName]++
	}
}

func matchesMitmFilter(sum MitmExchangeSummary, start time.Time, f *MitmFilter, ignoreDim string) bool {
	if f == nil {
		return true
	}
	if ignoreDim != "status" && len(f.Statuses) > 0 {
		if !slices.Contains(f.Statuses, sum.StatusClass) {
			return false
		}
	}
	if ignoreDim != "method" && len(f.Methods) > 0 {
		found := false
		for _, m := range f.Methods {
			if strings.EqualFold(m, sum.Method) {
				found = true
				break
			}
		}
		if !found {
			return false
		}
	}
	if ignoreDim != "kind" && len(f.Kinds) > 0 {
		if !slices.Contains(f.Kinds, sum.Kind) {
			return false
		}
	}
	if len(f.Hosts) > 0 {
		h := strings.ToLower(stripHostPort(sum.Host))
		found := false
		for _, want := range f.Hosts {
			if strings.EqualFold(stripHostPort(want), h) {
				found = true
				break
			}
		}
		if !found {
			return false
		}
	}
	if ignoreDim != "app" && len(f.Apps) > 0 {
		appName := ""
		if sum.App != nil {
			appName = sum.App.Process
		}
		if !slices.Contains(f.Apps, appName) {
			return false
		}
	}
	if f.Rewritten != nil && sum.Rewritten != *f.Rewritten {
		return false
	}
	if f.SlowMs != nil && sum.Duration < *f.SlowMs {
		return false
	}
	if f.From != nil && start.UnixMilli() < *f.From {
		return false
	}
	if f.To != nil && start.UnixMilli() > *f.To {
		return false
	}
	if q := strings.ToLower(strings.TrimSpace(f.Text)); q != "" {
		appName := ""
		if sum.App != nil {
			appName = sum.App.Process
		}
		if !strings.Contains(strings.ToLower(sum.URL), q) &&
			!strings.Contains(strings.ToLower(sum.Method), q) &&
			!strings.Contains(strings.ToLower(sum.Error), q) &&
			!strings.Contains(strings.ToLower(appName), q) {
			return false
		}
	}
	return true
}

func isFailedStatus(sum MitmExchangeSummary) bool {
	return sum.StatusClass == "4xx" || sum.StatusClass == "5xx" || sum.StatusClass == "failed"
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

func makeStoredBody(raw []byte, alreadyTruncated bool, contentEncoding string, limit int) storedMitmBody {
	if len(raw) == 0 {
		return storedMitmBody{truncated: alreadyTruncated}
	}
	decoded, leftoverEnc := decodeHTTPBody(raw, contentEncoding)
	truncated := alreadyTruncated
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
