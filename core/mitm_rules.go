package core

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/dlclark/regexp2"
	"github.com/itchyny/gojq"
	C "github.com/metacubex/mihomo/constant"
)

const maxMitmResourceFileSize = 16 << 20

// 1x1 transparent GIF for reject-img / reject-tinygif / map-local data-type=tiny-gif.
var mitmTinyGIF = []byte{
	0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x01, 0x00, 0x01, 0x00, 0x80, 0x00, 0x00,
	0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x21, 0xf9, 0x04, 0x01, 0x00, 0x00, 0x00,
	0x00, 0x2c, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x02, 0x02,
	0x44, 0x01, 0x00, 0x3b,
}

type MitmLimitsConfig struct {
	CaptureEntries int `yaml:"capture-entries" json:"capture-entries"`
}

type MitmConfig struct {
	Enable                 bool             `yaml:"enable" json:"enable"`
	Hostname               []string         `yaml:"hostname" json:"hostname"`
	SkipServerCertVerify   bool             `yaml:"skip-server-cert-verify" json:"skip-server-cert-verify"`
	SkipVerifyHostname     []string         `yaml:"skip-server-cert-verify-hostname" json:"skip-server-cert-verify-hostname"`
	AutoQuicBlock          *bool            `yaml:"auto-quic-block" json:"auto-quic-block"`
	H2                     bool             `yaml:"h2" json:"h2"`
	DecryptTLS             *bool            `yaml:"decrypt-tls" json:"decrypt-tls"`
	CAFingerprint          string           `yaml:"ca-fingerprint" json:"ca-fingerprint"`
	URLRewrite             []string         `yaml:"url-rewrite" json:"url-rewrite"`
	HeaderRewrite          []string         `yaml:"header-rewrite" json:"header-rewrite"`
	BodyRewrite            []string         `yaml:"body-rewrite" json:"body-rewrite"`
	MapLocal               []string         `yaml:"map-local" json:"map-local"`
	RequestBodyMock        []string         `yaml:"request-body-mock" json:"request-body-mock"`
	ClientSourceAddress    []string         `yaml:"client-source-address" json:"client-source-address"`
	Script                 []string         `yaml:"script" json:"script"`
	Limits                 MitmLimitsConfig `yaml:"limits" json:"limits"`
}

type MitmRulesInput struct {
	Hostname            []string `json:"hostname"`
	URLRewrite          []string `json:"url-rewrite"`
	HeaderRewrite       []string `json:"header-rewrite"`
	BodyRewrite         []string `json:"body-rewrite"`
	MapLocal            []string `json:"map-local"`
	RequestBodyMock     []string `json:"request-body-mock"`
	ClientSourceAddress []string `json:"client-source-address"`
	SkipVerifyHostname  []string `json:"skip-server-cert-verify-hostname"`
	Script              []string `json:"script"`
}

type MitmValidateIssue struct {
	Index   int    `json:"index"`
	Message string `json:"message"`
}

type MitmLineViewEntry struct {
	Index int `json:"index"`
	View  any `json:"view"`
}

type MitmValidateResult struct {
	Issues map[string][]MitmValidateIssue `json:"issues"`
	Views  map[string][]MitmLineViewEntry `json:"views"`
}

type mitmHostViewEntry struct {
	Host    string `json:"host"`
	Port    *int   `json:"port,omitempty"`
	Exclude bool   `json:"exclude"`
}

type mitmSourceViewEntry struct {
	Network string `json:"network"`
	Exclude bool   `json:"exclude"`
}

type mitmBodyReplacementView struct {
	Regex       string `json:"regex"`
	Replacement string `json:"replacement"`
}

type mitmHostMatcher struct {
	exclude bool
	pattern string
	port    int // -1 = any port, 0 = default/any
	regex   *regexp2.Regexp
}

type mitmSourceMatcher struct {
	exclude bool
	prefix  netip.Prefix
}

type mitmURLRewriteRule struct {
	raw            string
	patternStr     string
	pattern        *regexp2.Regexp
	requestHeadStr string
	requestHead    *regexp2.Regexp
	action         string // reject, reject-200, reject-img, reject-dict, reject-array, reject-tinygif, reject-drop, reject-no-drop, 302, 307, header
	replacement    string
}

type mitmHeaderRewriteRule struct {
	raw             string
	phase           string // http-request, http-response
	patternStr      string
	pattern         *regexp2.Regexp
	requestHeadStr  string
	requestHead     *regexp2.Regexp
	responseHeadStr string
	responseHead    *regexp2.Regexp
	action          string // header-add, header-del, header-replace, header-replace-regex
	name            string
	value           string
	valueRegexStr   string
	valueRegex      *regexp2.Regexp
	replacement     string
}

type mitmBodyReplacement struct {
	regexStr    string
	regex       *regexp2.Regexp
	replacement string
}

type mitmBodyRewriteRule struct {
	raw             string
	phase           string // http-request, http-response
	patternStr      string
	pattern         *regexp2.Regexp
	requestHeadStr  string
	requestHead     *regexp2.Regexp
	responseHeadStr string
	responseHead    *regexp2.Regexp
	replacements    []mitmBodyReplacement
	jqRaw           string
	jqCode          *gojq.Code
}

type mitmMapLocalRule struct {
	raw            string
	patternStr     string
	pattern        *regexp2.Regexp
	requestHeadStr string
	requestHead    *regexp2.Regexp
	dataType       string // text, file, tiny-gif, base64
	data           string
	statusCode     int
	headers        http.Header
	isRequest      bool
}

type mitmScriptRule struct {
	raw            string
	name           string
	kind           string // http-request, http-response, cron, generic, event
	patternStr     string
	pattern        *regexp2.Regexp
	scriptPath     string
	requiresBody   bool
	maxSize        int
	binaryBodyMode bool
	timeout        time.Duration
	cronExp        string
	eventName      string
	argument       string
	argumentJSON   string
}

type compiledMitmRules struct {
	enable               bool
	autoQuicBlock        bool
	h2                   bool
	skipServerCertVerify bool
	decryptTLS           bool
	caFingerprint        string
	captureEntries       int

	hostnames           []mitmHostMatcher
	skipVerifyHostnames []mitmHostMatcher
	clientSources       []mitmSourceMatcher
	urlRewrites         []mitmURLRewriteRule
	headerRewrites      []mitmHeaderRewriteRule
	bodyRewrites        []mitmBodyRewriteRule
	mapLocals           []mitmMapLocalRule
	requestBodyMocks    []mitmMapLocalRule
	scripts             []mitmScriptRule
}

func compileMitmConfig(cfg *MitmConfig) *compiledMitmRules {
	out := &compiledMitmRules{
		autoQuicBlock:  true,
		decryptTLS:     true,
		captureEntries: defaultMitmCaptureEntries,
	}
	if cfg == nil {
		return out
	}
	out.enable = cfg.Enable
	if cfg.AutoQuicBlock != nil {
		out.autoQuicBlock = *cfg.AutoQuicBlock
	}
	out.h2 = cfg.H2
	out.skipServerCertVerify = cfg.SkipServerCertVerify
	if cfg.DecryptTLS != nil {
		out.decryptTLS = *cfg.DecryptTLS
	}
	out.caFingerprint = strings.TrimSpace(cfg.CAFingerprint)
	if cfg.Limits.CaptureEntries > 0 {
		out.captureEntries = cfg.Limits.CaptureEntries
	}

	for _, line := range cfg.Hostname {
		if items, err := parseMitmHostLine(line); err == nil {
			out.hostnames = append(out.hostnames, items...)
		}
	}
	for _, line := range cfg.SkipVerifyHostname {
		if items, err := parseMitmHostLine(line); err == nil {
			out.skipVerifyHostnames = append(out.skipVerifyHostnames, items...)
		}
	}
	for _, line := range cfg.ClientSourceAddress {
		if items, err := parseMitmSourceLine(line); err == nil {
			out.clientSources = append(out.clientSources, items...)
		}
	}
	for _, line := range cfg.URLRewrite {
		if rule, err := parseMitmURLRewriteLine(line); err == nil {
			out.urlRewrites = append(out.urlRewrites, rule)
		}
	}
	for _, line := range cfg.HeaderRewrite {
		if rule, err := parseMitmHeaderRewriteLine(line); err == nil {
			out.headerRewrites = append(out.headerRewrites, rule)
		}
	}
	for _, line := range cfg.BodyRewrite {
		if rule, err := parseMitmBodyRewriteLine(line); err == nil {
			out.bodyRewrites = append(out.bodyRewrites, rule)
		}
	}
	for _, line := range cfg.MapLocal {
		if rule, err := parseMitmMapLocalLine(line, false); err == nil {
			out.mapLocals = append(out.mapLocals, rule)
		}
	}
	for _, line := range cfg.RequestBodyMock {
		if rule, err := parseMitmMapLocalLine(line, true); err == nil {
			out.requestBodyMocks = append(out.requestBodyMocks, rule)
		}
	}
	for _, line := range cfg.Script {
		if rule, err := parseMitmScriptLine(line); err == nil {
			out.scripts = append(out.scripts, rule)
		}
	}
	return out
}

func validateMitmRules(input MitmRulesInput) map[string][]MitmValidateIssue {
	return validateMitmRulesWithViews(input).Issues
}

func validateMitmRulesWithViews(input MitmRulesInput) MitmValidateResult {
	res := MitmValidateResult{
		Issues: map[string][]MitmValidateIssue{},
		Views:  map[string][]MitmLineViewEntry{},
	}
	checkList := func(key string, lines []string, fn func(string) (any, error)) {
		var listIssues []MitmValidateIssue
		var listViews []MitmLineViewEntry
		for i, line := range lines {
			view, err := fn(line)
			if err != nil {
				listIssues = append(listIssues, MitmValidateIssue{Index: i, Message: err.Error()})
			} else if view != nil {
				listViews = append(listViews, MitmLineViewEntry{Index: i, View: view})
			}
		}
		if len(listIssues) > 0 {
			res.Issues[key] = listIssues
		}
		if len(listViews) > 0 {
			res.Views[key] = listViews
		}
	}
	hostView := func(s string) (any, error) {
		items, err := parseMitmHostLine(s)
		if err != nil {
			return nil, err
		}
		entries := make([]mitmHostViewEntry, 0, len(items))
		for _, it := range items {
			var p *int
			if it.port > 0 {
				v := it.port
				p = &v
			}
			entries = append(entries, mitmHostViewEntry{Host: it.pattern, Port: p, Exclude: it.exclude})
		}
		return map[string]any{"type": "hosts", "entries": entries}, nil
	}
	checkList("hostname", input.Hostname, hostView)
	checkList("skip-server-cert-verify-hostname", input.SkipVerifyHostname, hostView)
	checkList("client-source-address", input.ClientSourceAddress, func(s string) (any, error) {
		items, err := parseMitmSourceLine(s)
		if err != nil {
			return nil, err
		}
		entries := make([]mitmSourceViewEntry, 0, len(items))
		for _, it := range items {
			entries = append(entries, mitmSourceViewEntry{Network: it.prefix.String(), Exclude: it.exclude})
		}
		return map[string]any{"type": "sources", "entries": entries}, nil
	})
	checkList("url-rewrite", input.URLRewrite, func(s string) (any, error) {
		r, err := parseMitmURLRewriteLine(s)
		if err != nil {
			return nil, err
		}
		v := map[string]any{"type": "urlRewrite", "pattern": r.patternStr, "action": r.action}
		if r.replacement != "" {
			v["replacement"] = r.replacement
		}
		if r.requestHeadStr != "" {
			v["requestHead"] = r.requestHeadStr
		}
		return v, nil
	})
	checkList("header-rewrite", input.HeaderRewrite, func(s string) (any, error) {
		r, err := parseMitmHeaderRewriteLine(s)
		if err != nil {
			return nil, err
		}
		v := map[string]any{"type": "headerRewrite", "phase": r.phase, "pattern": r.patternStr, "action": r.action}
		if r.requestHeadStr != "" {
			v["requestHead"] = r.requestHeadStr
		}
		if r.responseHeadStr != "" {
			v["responseHead"] = r.responseHeadStr
		}
		if r.name != "" {
			v["name"] = r.name
		}
		if r.value != "" {
			v["value"] = r.value
		}
		if r.valueRegexStr != "" {
			v["regex"] = r.valueRegexStr
		}
		if r.replacement != "" {
			v["replacement"] = r.replacement
		}
		return v, nil
	})
	checkList("body-rewrite", input.BodyRewrite, func(s string) (any, error) {
		r, err := parseMitmBodyRewriteLine(s)
		if err != nil {
			return nil, err
		}
		reps := make([]mitmBodyReplacementView, 0, len(r.replacements))
		for _, rep := range r.replacements {
			reps = append(reps, mitmBodyReplacementView{Regex: rep.regexStr, Replacement: rep.replacement})
		}
		v := map[string]any{"type": "bodyRewrite", "phase": r.phase, "pattern": r.patternStr, "replacements": reps}
		if r.requestHeadStr != "" {
			v["requestHead"] = r.requestHeadStr
		}
		if r.responseHeadStr != "" {
			v["responseHead"] = r.responseHeadStr
		}
		if r.jqRaw != "" {
			v["jq"] = r.jqRaw
		}
		return v, nil
	})
	mapView := func(isReq bool) func(string) (any, error) {
		return func(s string) (any, error) {
			r, err := parseMitmMapLocalLine(s, isReq)
			if err != nil {
				return nil, err
			}
			v := map[string]any{"type": "mapLocal", "pattern": r.patternStr, "dataType": r.dataType, "data": r.data}
			if !isReq && r.statusCode > 0 {
				v["status"] = r.statusCode
			}
			if r.requestHeadStr != "" {
				v["requestHead"] = r.requestHeadStr
			}
			return v, nil
		}
	}
	checkList("map-local", input.MapLocal, mapView(false))
	checkList("request-body-mock", input.RequestBodyMock, mapView(true))
	checkList("script", input.Script, func(s string) (any, error) {
		r, err := parseMitmScriptLine(s)
		if err != nil {
			return nil, err
		}
		v := map[string]any{"type": "script", "name": r.name, "kind": r.kind}
		if r.patternStr != "" {
			v["pattern"] = r.patternStr
		}
		if r.cronExp != "" {
			v["cronexp"] = r.cronExp
		}
		if r.eventName != "" {
			v["event"] = r.eventName
		}
		return v, nil
	})
	return res
}

func (r *compiledMitmRules) matchHostname(host string, port int) bool {
	return matchHostList(r.hostnames, host, port)
}

func (r *compiledMitmRules) shouldSkipServerCertVerify(host string, port int) bool {
	if r.skipServerCertVerify {
		return true
	}
	return matchHostList(r.skipVerifyHostnames, host, port)
}

func (r *compiledMitmRules) matchClientSource(addr netip.Addr) bool {
	if len(r.clientSources) == 0 || !addr.IsValid() {
		return true
	}
	addr = addr.Unmap()
	hasInclude := false
	for _, m := range r.clientSources {
		if !m.exclude {
			hasInclude = true
		}
		if m.prefix.Contains(addr) {
			return !m.exclude
		}
	}
	return !hasInclude
}

func matchHostList(list []mitmHostMatcher, host string, port int) bool {
	if len(list) == 0 {
		return false
	}
	h := strings.TrimSuffix(strings.ToLower(strings.TrimSpace(host)), ".")
	if h == "" {
		return false
	}
	for _, m := range list {
		if m.port > 0 && port > 0 && m.port != port {
			continue
		}
		matched, err := m.regex.MatchString(h)
		if err == nil && matched {
			return !m.exclude
		}
	}
	return false
}

func compilePCRE(pattern string) (*regexp2.Regexp, error) {
	re, err := regexp2.Compile(pattern, regexp2.RE2|regexp2.IgnoreCase)
	if err != nil {
		// Retry without RE2 restriction to allow lookahead/lookbehind/backreferences.
		re, err = regexp2.Compile(pattern, regexp2.IgnoreCase)
		if err != nil {
			return nil, fmt.Errorf("invalid regex %q: %w", pattern, err)
		}
	}
	re.MatchTimeout = 2 * time.Second
	return re, nil
}

func parseMitmHostLine(line string) ([]mitmHostMatcher, error) {
	trimmed := strings.TrimSpace(line)
	if trimmed == "" {
		return nil, errors.New("empty hostname entry")
	}
	parts := strings.Split(trimmed, ",")
	var out []mitmHostMatcher
	for _, part := range parts {
		entry := strings.TrimSpace(part)
		if entry == "" {
			continue
		}
		if strings.HasPrefix(entry, "%") && strings.HasSuffix(entry, "%") {
			continue
		}
		exclude := false
		if strings.HasPrefix(entry, "-") {
			exclude = true
			entry = strings.TrimSpace(entry[1:])
		}
		if entry == "" {
			return nil, fmt.Errorf("empty hostname in %q", part)
		}
		hostPart := entry
		port := -1
		if strings.HasPrefix(entry, "[") {
			if h, p, err := net.SplitHostPort(entry); err == nil {
				hostPart = h
				pv, perr := parseHostPort(p)
				if perr != nil {
					return nil, perr
				}
				port = pv
			} else {
				hostPart = strings.Trim(entry, "[]")
			}
		} else if strings.Count(entry, ":") == 1 {
			idx := strings.LastIndex(entry, ":")
			hostPart = entry[:idx]
			pv, perr := parseHostPort(entry[idx+1:])
			if perr != nil {
				return nil, perr
			}
			port = pv
		}
		hostPart = strings.TrimSuffix(strings.ToLower(strings.TrimSpace(hostPart)), ".")
		if hostPart == "" {
			return nil, fmt.Errorf("empty host in %q", part)
		}
		if strings.ContainsAny(hostPart, " \t/\\") {
			return nil, fmt.Errorf("invalid hostname %q", hostPart)
		}
		regexStr := wildcardHostToRegex(hostPart)
		re, err := compilePCRE(regexStr)
		if err != nil {
			return nil, err
		}
		out = append(out, mitmHostMatcher{
			exclude: exclude,
			pattern: hostPart,
			port:    port,
			regex:   re,
		})
	}
	if len(out) == 0 {
		return nil, errors.New("empty hostname entry")
	}
	return out, nil
}

func parseHostPort(p string) (int, error) {
	p = strings.TrimSpace(p)
	if p == "*" || p == "0" || p == "" {
		return -1, nil
	}
	v, err := strconv.Atoi(p)
	if err != nil || v < 1 || v > 65535 {
		return 0, fmt.Errorf("invalid port %q", p)
	}
	return v, nil
}

func wildcardHostToRegex(pattern string) string {
	var b strings.Builder
	b.WriteByte('^')
	for i := 0; i < len(pattern); i++ {
		ch := pattern[i]
		switch ch {
		case '*':
			b.WriteString(".*")
		case '?':
			b.WriteByte('.')
		case '.', '+', '(', ')', '|', '^', '$', '[', ']', '{', '}', '\\':
			b.WriteByte('\\')
			b.WriteByte(ch)
		default:
			b.WriteByte(ch)
		}
	}
	b.WriteByte('$')
	return b.String()
}

func parseMitmSourceLine(line string) ([]mitmSourceMatcher, error) {
	trimmed := strings.TrimSpace(line)
	if trimmed == "" {
		return nil, errors.New("empty source address")
	}
	var out []mitmSourceMatcher
	for _, part := range strings.Split(trimmed, ",") {
		entry := strings.TrimSpace(part)
		if entry == "" {
			continue
		}
		exclude := false
		if strings.HasPrefix(entry, "-") {
			exclude = true
			entry = strings.TrimSpace(entry[1:])
		}
		if entry == "" {
			return nil, fmt.Errorf("empty address in %q", part)
		}
		if pfx, err := netip.ParsePrefix(entry); err == nil {
			out = append(out, mitmSourceMatcher{exclude: exclude, prefix: pfx.Masked()})
			continue
		}
		if addr, err := netip.ParseAddr(entry); err == nil {
			addr = addr.Unmap()
			bits := 32
			if addr.Is6() {
				bits = 128
			}
			out = append(out, mitmSourceMatcher{exclude: exclude, prefix: netip.PrefixFrom(addr, bits)})
			continue
		}
		return nil, fmt.Errorf("invalid IP or CIDR %q", entry)
	}
	if len(out) == 0 {
		return nil, errors.New("empty source address")
	}
	return out, nil
}

// tokenizeMitmLine splits a line on whitespace while respecting double-quoted tokens.
func tokenizeMitmLine(line string) ([]string, error) {
	var tokens []string
	var cur strings.Builder
	inToken := false
	inQuote := false
	escaped := false

	for i := 0; i < len(line); i++ {
		ch := line[i]
		if escaped {
			switch ch {
			case 'n':
				cur.WriteByte('\n')
			case 'r':
				cur.WriteByte('\r')
			case 't':
				cur.WriteByte('\t')
			default:
				cur.WriteByte(ch)
			}
			escaped = false
			inToken = true
			continue
		}
		if inQuote {
			if ch == '\\' {
				escaped = true
				continue
			}
			if ch == '"' {
				inQuote = false
				continue
			}
			cur.WriteByte(ch)
			continue
		}
		switch ch {
		case '"':
			inQuote = true
			inToken = true
		case ' ', '\t':
			if inToken {
				tokens = append(tokens, cur.String())
				cur.Reset()
				inToken = false
			}
		default:
			cur.WriteByte(ch)
			inToken = true
		}
	}
	if inQuote || escaped {
		return nil, errors.New("unterminated quote")
	}
	if inToken {
		tokens = append(tokens, cur.String())
	}
	return tokens, nil
}

func isRejectAction(action string) bool {
	switch strings.ToLower(action) {
	case "reject", "reject-200", "reject-img", "reject-dict", "reject-array",
		"reject-tinygif", "reject-drop", "reject-no-drop":
		return true
	default:
		return false
	}
}

func parseMitmURLRewriteLine(line string) (mitmURLRewriteRule, error) {
	tokens, err := tokenizeMitmLine(strings.TrimSpace(line))
	if err != nil {
		return mitmURLRewriteRule{}, err
	}
	if len(tokens) < 2 {
		return mitmURLRewriteRule{}, errors.New("url-rewrite requires at least pattern and action")
	}
	rule := mitmURLRewriteRule{raw: line, patternStr: tokens[0]}
	re, err := compilePCRE(tokens[0])
	if err != nil {
		return mitmURLRewriteRule{}, err
	}
	rule.pattern = re

	rest := tokens[1:]
	// Optional `request-head <regex>`
	if len(rest) >= 2 && strings.EqualFold(rest[0], "request-head") {
		hre, err := compilePCRE(rest[1])
		if err != nil {
			return mitmURLRewriteRule{}, err
		}
		rule.requestHeadStr = rest[1]
		rule.requestHead = hre
		rest = rest[2:]
	}
	// `<pattern> <head-regex> url-and-header <action> ...`
	if len(rest) >= 3 && strings.EqualFold(rest[1], "url-and-header") {
		hre, err := compilePCRE(rest[0])
		if err != nil {
			return mitmURLRewriteRule{}, err
		}
		rule.requestHeadStr = rest[0]
		rule.requestHead = hre
		rest = rest[2:]
	}
	if len(rest) == 0 {
		return mitmURLRewriteRule{}, errors.New("missing url-rewrite action")
	}

	// Handle Loon `url <action> [<replacement>]`
	if strings.EqualFold(rest[0], "url") && len(rest) >= 2 {
		rest = rest[1:]
	}
	// Handle `_ reject` / `- reject`
	if (rest[0] == "_" || rest[0] == "-") && len(rest) >= 2 {
		rest = rest[1:]
	}

	firstLower := strings.ToLower(rest[0])
	if isRejectAction(firstLower) {
		rule.action = firstLower
		return rule, nil
	}
	if (firstLower == "302" || firstLower == "307" || firstLower == "header" || firstLower == "request-header") && len(rest) >= 2 {
		if firstLower == "request-header" {
			firstLower = "header"
		}
		rule.action = firstLower
		rule.replacement = rest[1]
		return rule, nil
	}
	if len(rest) == 1 {
		// `<pattern> <replacement>` defaults to 302 redirect (unless replacement looks like unknown action).
		if strings.Contains(rest[0], "://") || strings.HasPrefix(rest[0], "/") || strings.Contains(rest[0], "$") {
			rule.action = "302"
			rule.replacement = rest[0]
			return rule, nil
		}
		return mitmURLRewriteRule{}, fmt.Errorf("unknown type %q", rest[0])
	}
	action := strings.ToLower(rest[1])
	switch action {
	case "302", "307", "header":
		rule.action = action
		rule.replacement = rest[0]
		return rule, nil
	case "request-header":
		rule.action = "header"
		rule.replacement = rest[0]
		return rule, nil
	default:
		if isRejectAction(action) {
			rule.action = action
			return rule, nil
		}
		return mitmURLRewriteRule{}, fmt.Errorf("unknown type %q", rest[1])
	}
}

func parseMitmHeaderRewriteLine(line string) (mitmHeaderRewriteRule, error) {
	tokens, err := tokenizeMitmLine(strings.TrimSpace(line))
	if err != nil {
		return mitmHeaderRewriteRule{}, err
	}
	if len(tokens) < 3 {
		return mitmHeaderRewriteRule{}, errors.New("header-rewrite requires phase, pattern, and action")
	}
	rule := mitmHeaderRewriteRule{raw: line, phase: "http-request"}
	idx := 0
	switch strings.ToLower(tokens[0]) {
	case "http-request", "http-response":
		rule.phase = strings.ToLower(tokens[0])
		idx = 1
	}
	if idx >= len(tokens) {
		return mitmHeaderRewriteRule{}, errors.New("missing pattern")
	}
	re, err := compilePCRE(tokens[idx])
	if err != nil {
		return mitmHeaderRewriteRule{}, err
	}
	rule.patternStr = tokens[idx]
	rule.pattern = re
	idx++

	for idx+1 < len(tokens) {
		key := strings.ToLower(tokens[idx])
		if key == "request-head" {
			hre, err := compilePCRE(tokens[idx+1])
			if err != nil {
				return mitmHeaderRewriteRule{}, err
			}
			rule.requestHeadStr = tokens[idx+1]
			rule.requestHead = hre
			idx += 2
		} else if key == "response-head" {
			hre, err := compilePCRE(tokens[idx+1])
			if err != nil {
				return mitmHeaderRewriteRule{}, err
			}
			rule.responseHeadStr = tokens[idx+1]
			rule.responseHead = hre
			idx += 2
		} else {
			break
		}
	}
	if idx >= len(tokens) {
		return mitmHeaderRewriteRule{}, errors.New("missing header-rewrite action")
	}
	action := strings.ToLower(tokens[idx])
	args := tokens[idx+1:]
	switch action {
	case "header-del":
		if len(args) < 1 {
			return mitmHeaderRewriteRule{}, errors.New("header-del requires header name")
		}
		rule.action = action
		rule.name = args[0]
	case "header-add", "header-replace":
		if len(args) < 2 {
			return mitmHeaderRewriteRule{}, fmt.Errorf("%s requires header name and value", action)
		}
		rule.action = action
		rule.name = args[0]
		rule.value = strings.Join(args[1:], " ")
	case "header-replace-regex":
		if len(args) < 3 {
			return mitmHeaderRewriteRule{}, errors.New("header-replace-regex requires header name, regex, and replacement")
		}
		vre, err := compilePCRE(args[1])
		if err != nil {
			return mitmHeaderRewriteRule{}, err
		}
		rule.action = action
		rule.name = args[0]
		rule.valueRegexStr = args[1]
		rule.valueRegex = vre
		rule.replacement = args[2]
	default:
		return mitmHeaderRewriteRule{}, fmt.Errorf("unknown header-rewrite action %q", tokens[idx])
	}
	return rule, nil
}

func parseMitmBodyRewriteLine(line string) (mitmBodyRewriteRule, error) {
	tokens, err := tokenizeMitmLine(strings.TrimSpace(line))
	if err != nil {
		return mitmBodyRewriteRule{}, err
	}
	if len(tokens) < 3 {
		return mitmBodyRewriteRule{}, errors.New("body-rewrite requires phase, pattern, and replacement")
	}
	rule := mitmBodyRewriteRule{raw: line}
	isJQ := false
	switch strings.ToLower(tokens[0]) {
	case "http-request":
		rule.phase = "http-request"
	case "http-response":
		rule.phase = "http-response"
	case "http-request-jq":
		rule.phase = "http-request"
		isJQ = true
	case "http-response-jq":
		rule.phase = "http-response"
		isJQ = true
	default:
		return mitmBodyRewriteRule{}, fmt.Errorf("unknown body-rewrite phase %q", tokens[0])
	}
	re, err := compilePCRE(tokens[1])
	if err != nil {
		return mitmBodyRewriteRule{}, err
	}
	rule.patternStr = tokens[1]
	rule.pattern = re

	idx := 2
	for idx+1 < len(tokens) {
		key := strings.ToLower(tokens[idx])
		if key == "request-head" {
			hre, err := compilePCRE(tokens[idx+1])
			if err != nil {
				return mitmBodyRewriteRule{}, err
			}
			rule.requestHeadStr = tokens[idx+1]
			rule.requestHead = hre
			idx += 2
		} else if key == "response-head" {
			hre, err := compilePCRE(tokens[idx+1])
			if err != nil {
				return mitmBodyRewriteRule{}, err
			}
			rule.responseHeadStr = tokens[idx+1]
			rule.responseHead = hre
			idx += 2
		} else {
			break
		}
	}
	rest := tokens[idx:]
	if isJQ {
		if len(rest) == 0 {
			return mitmBodyRewriteRule{}, errors.New("missing jq expression")
		}
		jqExpr := strings.Join(rest, " ")
		query, err := gojq.Parse(jqExpr)
		if err != nil {
			return mitmBodyRewriteRule{}, fmt.Errorf("invalid jq expression: %w", err)
		}
		code, err := gojq.Compile(query)
		if err != nil {
			return mitmBodyRewriteRule{}, fmt.Errorf("compile jq expression: %w", err)
		}
		rule.jqRaw = jqExpr
		rule.jqCode = code
		return rule, nil
	}

	if len(rest) < 2 || len(rest)%2 != 0 {
		return mitmBodyRewriteRule{}, errors.New("body-rewrite requires regex/replacement pairs")
	}
	for i := 0; i < len(rest); i += 2 {
		rre, err := compilePCRE(rest[i])
		if err != nil {
			return mitmBodyRewriteRule{}, err
		}
		rule.replacements = append(rule.replacements, mitmBodyReplacement{
			regexStr:    rest[i],
			regex:       rre,
			replacement: rest[i+1],
		})
	}
	return rule, nil
}

func parseMitmMapLocalLine(line string, isRequest bool) (mitmMapLocalRule, error) {
	tokens, err := tokenizeMitmLine(strings.TrimSpace(line))
	if err != nil {
		return mitmMapLocalRule{}, err
	}
	if len(tokens) < 2 {
		return mitmMapLocalRule{}, errors.New("map-local requires pattern and parameters")
	}
	re, err := compilePCRE(tokens[0])
	if err != nil {
		return mitmMapLocalRule{}, err
	}
	rule := mitmMapLocalRule{
		raw:        line,
		patternStr: tokens[0],
		pattern:    re,
		statusCode: http.StatusOK,
		headers:    make(http.Header),
		isRequest:  isRequest,
	}
	idx := 1
	if idx+1 < len(tokens) && strings.EqualFold(tokens[idx], "request-head") {
		hre, err := compilePCRE(tokens[idx+1])
		if err != nil {
			return mitmMapLocalRule{}, err
		}
		rule.requestHeadStr = tokens[idx+1]
		rule.requestHead = hre
		idx += 2
	}
	for _, tok := range tokens[idx:] {
		eq := strings.IndexByte(tok, '=')
		if eq <= 0 {
			return mitmMapLocalRule{}, fmt.Errorf("invalid map-local parameter %q", tok)
		}
		k := strings.ToLower(strings.TrimSpace(tok[:eq]))
		v := strings.TrimSpace(tok[eq+1:])
		switch k {
		case "data-type":
			rule.dataType = strings.ToLower(v)
		case "data":
			rule.data = v
		case "status-code":
			code, cerr := strconv.Atoi(v)
			if cerr != nil || code < 100 || code > 599 {
				return mitmMapLocalRule{}, fmt.Errorf("invalid status-code %q", v)
			}
			rule.statusCode = code
		case "header":
			parseMapLocalHeaders(v, rule.headers)
		}
	}
	switch rule.dataType {
	case "", "text":
		rule.dataType = "text"
	case "file", "tiny-gif", "base64":
	default:
		return mitmMapLocalRule{}, fmt.Errorf("unknown map-local data-type %q", rule.dataType)
	}
	if rule.dataType == "base64" {
		if _, err := base64.StdEncoding.DecodeString(rule.data); err != nil {
			return mitmMapLocalRule{}, fmt.Errorf("invalid base64 data: %w", err)
		}
	}
	return rule, nil
}

func parseMapLocalHeaders(raw string, dst http.Header) {
	// Supports "Key: Value|Key2: Value2" or "\r\n" separated headers.
	raw = strings.ReplaceAll(raw, `\r\n`, "\n")
	raw = strings.ReplaceAll(raw, "\r\n", "\n")
	for _, part := range strings.Split(raw, "\n") {
		for _, sub := range strings.Split(part, "|") {
			sub = strings.TrimSpace(sub)
			colon := strings.IndexByte(sub, ':')
			if colon <= 0 {
				continue
			}
			k := strings.TrimSpace(sub[:colon])
			v := strings.TrimSpace(sub[colon+1:])
			if k != "" {
				dst.Add(k, v)
			}
		}
	}
}

func parseMitmScriptLine(line string) (mitmScriptRule, error) {
	trimmed := strings.TrimSpace(line)
	eq := strings.IndexByte(trimmed, '=')
	if eq <= 0 {
		return mitmScriptRule{}, errors.New("script line must be 'name = key=value,...'")
	}
	name := strings.TrimSpace(trimmed[:eq])
	rhs := strings.TrimSpace(trimmed[eq+1:])
	if name == "" || rhs == "" {
		return mitmScriptRule{}, errors.New("script name and attributes are required")
	}
	fields, err := parseCommaKeyValues(rhs)
	if err != nil {
		return mitmScriptRule{}, err
	}
	rule := mitmScriptRule{
		raw:     line,
		name:    name,
		timeout: 10 * time.Second,
		maxSize: 512 * 1024,
	}
	for k, v := range fields {
		switch strings.ToLower(k) {
		case "type":
			rule.kind = strings.ToLower(v)
		case "pattern":
			re, err := compilePCRE(v)
			if err != nil {
				return mitmScriptRule{}, err
			}
			rule.patternStr = v
			rule.pattern = re
		case "script-path":
			rule.scriptPath = v
		case "requires-body":
			rule.requiresBody = parseBoolFlag(v)
		case "binary-body-mode":
			rule.binaryBodyMode = parseBoolFlag(v)
		case "max-size":
			if n, err := strconv.Atoi(v); err == nil && n > 0 {
				rule.maxSize = n
			}
		case "timeout":
			if sec, err := strconv.ParseFloat(v, 64); err == nil && sec > 0 {
				d := time.Duration(sec * float64(time.Second))
				if d > time.Hour {
					d = time.Hour
				}
				rule.timeout = d
			}
		case "cronexp":
			rule.cronExp = v
		case "event-name":
			rule.eventName = v
		case "argument":
			rule.argument = v
		case "argument-json":
			rule.argumentJSON = v
		}
	}
	switch rule.kind {
	case "http-request", "http-response":
		if rule.pattern == nil {
			return mitmScriptRule{}, errors.New("HTTP script requires pattern")
		}
	case "cron":
		if rule.cronExp == "" {
			return mitmScriptRule{}, errors.New("cron script requires cronexp")
		}
	case "generic", "event":
	default:
		return mitmScriptRule{}, fmt.Errorf("unknown script type %q", rule.kind)
	}
	if rule.scriptPath == "" {
		return mitmScriptRule{}, errors.New("script requires script-path")
	}
	return rule, nil
}

func parseCommaKeyValues(s string) (map[string]string, error) {
	out := map[string]string{}
	i := 0
	for i < len(s) {
		for i < len(s) && (s[i] == ' ' || s[i] == '\t' || s[i] == ',') {
			i++
		}
		if i >= len(s) {
			break
		}
		keyStart := i
		for i < len(s) && s[i] != '=' && s[i] != ',' {
			i++
		}
		if i >= len(s) || s[i] != '=' {
			return nil, fmt.Errorf("expected key=value near %q", s[keyStart:])
		}
		key := strings.TrimSpace(s[keyStart:i])
		i++ // skip '='
		for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
			i++
		}
		var val strings.Builder
		if i < len(s) && s[i] == '"' {
			i++
			escaped := false
			closed := false
			for i < len(s) {
				ch := s[i]
				i++
				if escaped {
					switch ch {
					case 'n':
						val.WriteByte('\n')
					case 'r':
						val.WriteByte('\r')
					case 't':
						val.WriteByte('\t')
					default:
						val.WriteByte(ch)
					}
					escaped = false
					continue
				}
				if ch == '\\' {
					escaped = true
					continue
				}
				if ch == '"' {
					closed = true
					break
				}
				val.WriteByte(ch)
			}
			if !closed {
				return nil, errors.New("unterminated quoted value in script")
			}
		} else {
			start := i
			for i < len(s) && s[i] != ',' {
				i++
			}
			val.WriteString(strings.TrimSpace(s[start:i]))
		}
		if key != "" {
			out[key] = val.String()
		}
	}
	return out, nil
}

func parseBoolFlag(v string) bool {
	switch strings.ToLower(strings.TrimSpace(v)) {
	case "1", "true", "yes", "on":
		return true
	default:
		return false
	}
}

func formatRequestHead(req *http.Request) string {
	var b strings.Builder
	b.WriteString(req.Method)
	b.WriteByte(' ')
	b.WriteString(req.URL.RequestURI())
	b.WriteByte(' ')
	b.WriteString(req.Proto)
	b.WriteString("\r\nHost: ")
	b.WriteString(req.Host)
	b.WriteString("\r\n")
	for k, vals := range req.Header {
		for _, v := range vals {
			b.WriteString(k)
			b.WriteString(": ")
			b.WriteString(v)
			b.WriteString("\r\n")
		}
	}
	return b.String()
}

func formatResponseHead(resp *http.Response) string {
	var b strings.Builder
	b.WriteString(resp.Proto)
	b.WriteByte(' ')
	b.WriteString(resp.Status)
	b.WriteString("\r\n")
	for k, vals := range resp.Header {
		for _, v := range vals {
			b.WriteString(k)
			b.WriteString(": ")
			b.WriteString(v)
			b.WriteString("\r\n")
		}
	}
	return b.String()
}

func regexMatches(re *regexp2.Regexp, s string) bool {
	if re == nil {
		return true
	}
	ok, err := re.MatchString(s)
	return err == nil && ok
}

func (r mitmMapLocalRule) loadData() ([]byte, error) {
	switch r.dataType {
	case "tiny-gif":
		return mitmTinyGIF, nil
	case "base64":
		return base64.StdEncoding.DecodeString(r.data)
	case "file":
		path := resolveMitmResourcePath(r.data)
		if path == "" {
			return nil, fmt.Errorf("map-local resource not found: %s", r.data)
		}
		info, err := os.Stat(path)
		if err != nil {
			return nil, err
		}
		if info.Size() > maxMitmResourceFileSize {
			return nil, fmt.Errorf("map-local resource exceeds %d bytes", maxMitmResourceFileSize)
		}
		return os.ReadFile(path)
	default:
		return []byte(r.data), nil
	}
}

func resolveMitmResourcePath(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return ""
	}
	if filepath.IsAbs(raw) {
		if _, err := os.Stat(raw); err == nil {
			return raw
		}
		return ""
	}
	home := C.Path.HomeDir()
	candidates := []string{
		filepath.Join(home, "mitm_modules", "resources", raw),
		filepath.Join(home, "mitm", "resources", raw),
		filepath.Join(home, raw),
	}
	for _, cand := range candidates {
		clean := filepath.Clean(cand)
		if !strings.HasPrefix(clean, filepath.Clean(home)) {
			continue
		}
		if _, err := os.Stat(clean); err == nil {
			return clean
		}
	}
	return ""
}

func buildRejectResponse(action string) (status int, headers http.Header, body []byte, drop bool) {
	headers = make(http.Header)
	switch action {
	case "reject-drop":
		return 0, headers, nil, true
	case "reject-200", "reject-no-drop":
		headers.Set("Content-Type", "text/plain; charset=utf-8")
		return http.StatusOK, headers, nil, false
	case "reject-dict":
		headers.Set("Content-Type", "application/json; charset=utf-8")
		return http.StatusOK, headers, []byte("{}"), false
	case "reject-array":
		headers.Set("Content-Type", "application/json; charset=utf-8")
		return http.StatusOK, headers, []byte("[]"), false
	case "reject-img", "reject-tinygif":
		headers.Set("Content-Type", "image/gif")
		return http.StatusOK, headers, mitmTinyGIF, false
	default: // reject
		headers.Set("Content-Type", "text/plain; charset=utf-8")
		return http.StatusForbidden, headers, nil, false
	}
}

func applyURLRewrite(rules []mitmURLRewriteRule, req *http.Request) (
	answer string,
	status int,
	headers http.Header,
	body []byte,
	drop bool,
	actions []MitmAction,
) {
	fullURL := req.URL.String()
	reqHead := ""
	for _, rule := range rules {
		if !regexMatches(rule.pattern, fullURL) {
			continue
		}
		if rule.requestHead != nil {
			if reqHead == "" {
				reqHead = formatRequestHead(req)
			}
			if !regexMatches(rule.requestHead, reqHead) {
				continue
			}
		}
		if isRejectAction(rule.action) {
			st, hdr, b, d := buildRejectResponse(rule.action)
			actions = append(actions, MitmAction{Kind: "url-rewrite", Phase: "request", Detail: rule.action})
			return "reject", st, hdr, b, d, actions
		}
		rewritten, err := rule.pattern.Replace(fullURL, rule.replacement, -1, -1)
		if err != nil || rewritten == "" {
			continue
		}
		switch rule.action {
		case "302", "307":
			code := http.StatusFound
			if rule.action == "307" {
				code = http.StatusTemporaryRedirect
			}
			hdr := make(http.Header)
			hdr.Set("Location", rewritten)
			actions = append(actions, MitmAction{Kind: "url-rewrite", Phase: "request", Detail: rule.action})
			return "redirect", code, hdr, nil, false, actions
		case "header":
			if parsed, perr := url.Parse(rewritten); perr == nil {
				req.URL = parsed
				if parsed.Host != "" {
					req.Host = parsed.Host
				}
				fullURL = req.URL.String()
				actions = append(actions, MitmAction{Kind: "url-rewrite", Phase: "request", Detail: "header"})
			}
		}
	}
	return "", 0, nil, nil, false, actions
}

func applyHeaderRewrites(rules []mitmHeaderRewriteRule, phase string, fullURL string, reqHead, respHead string, hdr http.Header) []MitmAction {
	var actions []MitmAction
	for _, rule := range rules {
		if rule.phase != phase {
			continue
		}
		if !regexMatches(rule.pattern, fullURL) {
			continue
		}
		if rule.requestHead != nil && !regexMatches(rule.requestHead, reqHead) {
			continue
		}
		if rule.responseHead != nil && !regexMatches(rule.responseHead, respHead) {
			continue
		}
		switch rule.action {
		case "header-add":
			hdr.Add(rule.name, rule.value)
			actions = append(actions, MitmAction{Kind: "header-rewrite", Phase: phaseShort(phase), Detail: "header-add " + rule.name + " " + rule.value})
		case "header-del":
			if hdr.Get(rule.name) != "" || len(hdr.Values(rule.name)) > 0 {
				hdr.Del(rule.name)
				actions = append(actions, MitmAction{Kind: "header-rewrite", Phase: phaseShort(phase), Detail: "header-del " + rule.name})
			}
		case "header-replace":
			hdr.Set(rule.name, rule.value)
			actions = append(actions, MitmAction{Kind: "header-rewrite", Phase: phaseShort(phase), Detail: "header-replace " + rule.name + " " + rule.value})
		case "header-replace-regex":
			vals := hdr.Values(rule.name)
			if len(vals) == 0 {
				continue
			}
			changed := false
			nextVals := make([]string, len(vals))
			for i, v := range vals {
				nv, err := rule.valueRegex.Replace(v, rule.replacement, -1, -1)
				if err == nil && nv != v {
					changed = true
					nextVals[i] = nv
				} else {
					nextVals[i] = v
				}
			}
			if changed {
				hdr.Del(rule.name)
				for _, v := range nextVals {
					hdr.Add(rule.name, v)
				}
				actions = append(actions, MitmAction{Kind: "header-rewrite", Phase: phaseShort(phase), Detail: "header-replace-regex " + rule.name})
			}
		}
	}
	return actions
}

func applyBodyRewrites(rules []mitmBodyRewriteRule, phase string, fullURL string, reqHead, respHead string, body []byte) ([]byte, []MitmAction) {
	var actions []MitmAction
	cur := body
	for _, rule := range rules {
		if rule.phase != phase {
			continue
		}
		if !regexMatches(rule.pattern, fullURL) {
			continue
		}
		if rule.requestHead != nil && !regexMatches(rule.requestHead, reqHead) {
			continue
		}
		if rule.responseHead != nil && !regexMatches(rule.responseHead, respHead) {
			continue
		}
		if rule.jqCode != nil {
			var doc any
			if err := json.Unmarshal(cur, &doc); err != nil {
				continue
			}
			iter := rule.jqCode.Run(doc)
			if v, ok := iter.Next(); ok {
				if _, isErr := v.(error); !isErr {
					if encoded, err := json.Marshal(v); err == nil && !bytes.Equal(encoded, cur) {
						cur = encoded
						actions = append(actions, MitmAction{Kind: "body-rewrite", Phase: phaseShort(phase), Detail: "jq " + rule.jqRaw})
					}
				}
			}
			continue
		}
		text := string(cur)
		changed := false
		for _, rep := range rule.replacements {
			nextText, err := rep.regex.Replace(text, rep.replacement, -1, -1)
			if err == nil && nextText != text {
				text = nextText
				changed = true
			}
		}
		if changed {
			cur = []byte(text)
			actions = append(actions, MitmAction{Kind: "body-rewrite", Phase: phaseShort(phase), Detail: "regex"})
		}
	}
	return cur, actions
}

func phaseShort(phase string) string {
	if phase == "http-response" {
		return "response"
	}
	return "request"
}
