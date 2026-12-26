package core

import (
	"net/netip"
	"testing"
	"time"

	"github.com/metacubex/tailscale/ipn/ipnstate"
	"github.com/metacubex/tailscale/tailcfg"
	"github.com/metacubex/tailscale/types/key"
)

func TestTailnetStoppedStatusAndDisabledRPCs(t *testing.T) {
	managedTailnet.Stop()

	status := handleTailnetStatus()
	if status.State != "stopped" {
		t.Fatalf("expected stopped state, got %q", status.State)
	}
	if status.Login.State != "idle" {
		t.Fatalf("expected idle login state, got %q", status.Login.State)
	}
	if err := handleTailnetLogin(); err == nil {
		t.Fatal("expected error when calling login while disabled")
	}
	if _, err := handleTailnetPing(MeshPingParams{Addr: "not-an-ip"}); err == nil {
		t.Fatal("expected error for invalid ping address")
	}
	if _, err := handleTailnetPing(MeshPingParams{Addr: "100.64.0.1"}); err == nil {
		t.Fatal("expected error when pinging while disabled")
	}
}

func TestTailnetBuildMeshStatus(t *testing.T) {
	now := time.UnixMilli(1700000000000)
	expiry := now.Add(24 * time.Hour)
	peerKey := key.NewNode().Public()
	st := &ipnstate.Status{
		BackendState: "Running",
		CurrentTailnet: &ipnstate.TailnetStatus{
			Name: "example.ts.net",
		},
		Self: &ipnstate.PeerStatus{
			ID:           "self-id",
			HostName:     "macbook",
			DNSName:      "macbook.example.ts.net.",
			TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.1")},
			OS:           "macOS",
			Online:       true,
			KeyExpiry:    &expiry,
		},
		ExitNodeStatus: &ipnstate.ExitNodeStatus{
			ID: "peer-1",
		},
		Peer: map[key.NodePublic]*ipnstate.PeerStatus{
			peerKey: {
				ID:             "peer-1",
				HostName:       "exit-tokyo",
				DNSName:        "exit-tokyo.example.ts.net.",
				TailscaleIPs:   []netip.Addr{netip.MustParseAddr("100.64.0.2")},
				OS:             "linux",
				Online:         true,
				ExitNodeOption: true,
				LastSeen:       now,
				RxBytes:        1024,
				TxBytes:        2048,
			},
		},
	}

	got := buildMeshStatus(st, stoppedMeshStatus())
	if got.State != "running" {
		t.Fatalf("expected running, got %q", got.State)
	}
	if got.Name != "example.ts.net" {
		t.Fatalf("expected tailnet name example.ts.net, got %q", got.Name)
	}
	if got.ExitNode != "peer-1" {
		t.Fatalf("expected exitNode peer-1, got %q", got.ExitNode)
	}
	if got.Own == nil || got.Own.ID != "self-id" || got.Own.KeyExpiry != expiry.UnixMilli() {
		t.Fatalf("unexpected own peer: %+v", got.Own)
	}
	if len(got.Peers) != 1 || got.Peers[0].ID != "peer-1" || !got.Peers[0].ExitOption {
		t.Fatalf("unexpected peers: %+v", got.Peers)
	}
	if got.Peers[0].Rx != 1024 || got.Peers[0].Tx != 2048 {
		t.Fatalf("unexpected peer traffic: rx=%d tx=%d", got.Peers[0].Rx, got.Peers[0].Tx)
	}
}

func TestTailnetNormalizePortsAndIdentity(t *testing.T) {
	ports := normalizePorts([]int{8080, 0, -1, 443, 8080, 70000, 80})
	expected := []int{80, 443, 8080}
	if len(ports) != len(expected) {
		t.Fatalf("expected %v, got %v", expected, ports)
	}
	for i := range expected {
		if ports[i] != expected[i] {
			t.Fatalf("expected %v, got %v", expected, ports)
		}
	}

	a := TailscaleParams{Enable: true, Hostname: "a", ExitNode: "100.64.0.2"}
	b := TailscaleParams{Enable: true, Hostname: "a", ExitNode: "100.64.0.3"}
	if !a.identityEqual(b) {
		t.Fatal("exit node change should preserve identity")
	}
	if a.prefsEqual(b) {
		t.Fatal("exit node change should mark prefs changed")
	}
	_ = tailcfg.PingDisco
}
