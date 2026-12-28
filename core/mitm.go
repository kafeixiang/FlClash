package core

import (
	"context"
	"fmt"
	"os"
	"strings"
	"sync/atomic"

	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
	"go.yaml.in/yaml/v3"
)

type mitmManager struct {
	ca        *mitmCAState
	store     *mitmCaptureStore
	kv        *mitmPersistentStore
	rules     atomic.Pointer[compiledMitmRules]
	capturing atomic.Bool
}

func newMitmManager() *mitmManager {
	m := &mitmManager{
		ca:    newMitmCAState(),
		store: newMitmCaptureStore(),
		kv:    newMitmPersistentStore(),
	}
	m.rules.Store(compileMitmConfig(nil))
	return m
}

var (
	managedMitm       = newMitmManager()
	mitmInboundTunnel = newMitmTunnel(tunnel.Tunnel, managedMitm)
)

type yamlMitmEnvelope struct {
	Mitm *MitmConfig `yaml:"mitm"`
}

func extractMitmConfigFromYAML(raw []byte) *MitmConfig {
	if len(raw) == 0 {
		return nil
	}
	var env yamlMitmEnvelope
	if err := yaml.Unmarshal(raw, &env); err != nil {
		log.Warnln("[MITM] parse mitm config section failed: %v", err)
		return nil
	}
	return env.Mitm
}

func loadMitmConfigForSetup(params *SetupParams) *MitmConfig {
	if params != nil && params.Base != nil && params.Base.Overlay != "" {
		if cfg := extractMitmConfigFromYAML([]byte(params.Base.Overlay)); cfg != nil {
			return cfg
		}
	}
	raw, err := os.ReadFile(runningConfigPath())
	if err != nil {
		return nil
	}
	return extractMitmConfigFromYAML(raw)
}

func (m *mitmManager) ApplyConfig(cfg *MitmConfig) {
	compiled := compileMitmConfig(cfg)
	m.rules.Store(compiled)
	capturing := m.capturing.Load() && compiled.enable
	m.store.Configure(capturing, compiled.captureEntries)
	if compiled.enable {
		log.Infoln(
			"[MITM] enabled hosts=%d url=%d header=%d body=%d mapLocal=%d scripts=%d capture=%v h2=%v",
			len(compiled.hostnames),
			len(compiled.urlRewrites),
			len(compiled.headerRewrites),
			len(compiled.bodyRewrites),
			len(compiled.mapLocals),
			len(compiled.scripts),
			capturing,
			compiled.h2,
		)
	}
}

func (m *mitmManager) SetCapture(capturing bool) {
	m.capturing.Store(capturing)
	compiled := m.rules.Load()
	maxEntries := defaultMitmCaptureEntries
	enabled := false
	if compiled != nil {
		enabled = compiled.enable
		maxEntries = compiled.captureEntries
	}
	m.store.Configure(capturing && enabled, maxEntries)
}

func (m *mitmManager) SetPressure(level int32) {
	m.store.SetPressure(level)
}

func (m *mitmManager) canDecryptTLS(rules *compiledMitmRules) bool {
	if rules == nil || !rules.enable || !rules.decryptTLS {
		return false
	}
	fp := m.ca.Fingerprint()
	if fp == "" {
		return false
	}
	if rules.caFingerprint != "" && !strings.EqualFold(rules.caFingerprint, fp) {
		return false
	}
	return true
}

func (m *mitmManager) RunScriptByName(ctx context.Context, name string) (MitmScriptOutput, error) {
	target := strings.TrimSpace(name)
	if target == "" {
		return MitmScriptOutput{}, &MethodError{Code: "invalid_arguments", Message: "script name is empty"}
	}
	rules := m.rules.Load()
	if rules == nil {
		return MitmScriptOutput{}, &MethodError{Code: "not_found", Message: "script not found"}
	}
	var found *mitmScriptRule
	for i := range rules.scripts {
		if rules.scripts[i].name == target {
			found = &rules.scripts[i]
			break
		}
	}
	if found == nil {
		return MitmScriptOutput{}, &MethodError{Code: "not_found", Message: fmt.Sprintf("script %q not found", target)}
	}
	res := executeMitmScript(ctx, *found, nil, nil, m.kv, mitmInboundTunnel.dialUpstream)
	out := MitmScriptOutput{
		Logs:   res.Logs,
		Result: res.RawResult,
	}
	if out.Logs == nil {
		out.Logs = []string{}
	}
	if res.Err != nil {
		out.Error = res.Err.Error()
	}
	return out, nil
}

// RPC handlers wired in method.go.
func handleMitmCertificate() (*MitmCertificate, error) {
	return managedMitm.ca.Get()
}

func handleMitmGenerateCertificate() (*MitmCertificate, error) {
	return managedMitm.ca.Generate()
}

func handleMitmValidate(params MitmRulesInput) map[string][]MitmValidateIssue {
	return validateMitmRules(params)
}

func handleMitmIssueCertificate(params MitmIssueCertParams) (string, error) {
	return managedMitm.ca.IssuePEM(params.Host)
}

func handleMitmRunScript(params MitmRunScriptParams) (MitmScriptOutput, error) {
	return managedMitm.RunScriptByName(context.Background(), params.Name)
}

func handleMitmExchanges(params MitmExchangesParams) MitmExchangeList {
	id := params.ID
	if id == "" && params.Connection != nil {
		id = fmt.Sprint(params.Connection)
	}
	return managedMitm.store.ListForConnection(id)
}

func handleMitmQuery(params MitmQueryParams) MitmQueryPage {
	return managedMitm.store.Query(params)
}

func handleMitmExchange(params MitmExchangeParams) *MitmExchange {
	return managedMitm.store.GetExchange(params.ID)
}

func handleMitmBody(params MitmBodyParams) *MitmBody {
	return managedMitm.store.GetBody(params.ID, params.Response)
}
