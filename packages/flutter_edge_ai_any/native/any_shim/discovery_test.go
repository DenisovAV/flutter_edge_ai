package main

import (
	"runtime"
	"testing"
)

// info().p2p names the discovery backend of this build target.
func TestInfoNamesDiscoveryBackend(t *testing.T) {
	a := openOffline(t)
	defer a.closeNow()
	p2p := a.info()["p2p"].(map[string]any)
	want := map[string]string{"darwin": "dns_sd", "android": "android-mdns"}[runtime.GOOS] // each driver adds its target here
	if want == "" {
		want = "sdk"
	}
	if p2p["discovery"] != want {
		t.Fatalf("info().p2p.discovery = %v, want %q", p2p["discovery"], want)
	}
	if p, ok := p2p["possibility"].(string); !ok || p == "" {
		t.Fatalf("info().p2p.possibility = %v", p2p["possibility"])
	}
	if _, ok := p2p["peers"]; !ok {
		t.Fatal("info().p2p lost its SDK fields")
	}
}
