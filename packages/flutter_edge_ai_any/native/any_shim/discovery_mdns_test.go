//go:build anymdns

package main

// Host tests of the Android discovery backend (go test -tags anymdns):
// the getifaddrs table, the probe and the silence warning run on Linux and
// macOS as on Android.

import (
	"context"
	"net"
	"testing"
	"time"

	sdkp2p "github.com/anyproto/any-sync-sdk/p2p"

	"anyshim/mdns"
)

func TestReadIfTableOnHost(t *testing.T) {
	table, err := readIfTable()
	if err != nil {
		t.Fatal(err)
	}
	var lo bool
	for _, f := range table {
		if f.Loopback {
			lo = true
			if f.Usable() {
				t.Fatalf("loopback usable: %+v", f)
			}
			// The netmask is read: 127.0.0.1/8 holds 127.0.0.2.
			if f.Index == 0 || len(f.IPv4) == 0 || !f.OnLink(net.IPv4(127, 0, 0, 2)) {
				t.Fatalf("loopback row %+v", f)
			}
		}
	}
	if !lo {
		t.Fatalf("no loopback in %+v", table)
	}
	usable := mdns.Usable(table)
	if len(usable) == 0 {
		t.Skip("no usable interface on this host")
	}
	for _, f := range usable {
		if len(f.Subnets) != len(f.IPv4) {
			t.Fatalf("subnets %+v", f)
		}
	}
	t.Logf("usable: %+v", usable)
}

func TestMDNSProbeOnHost(t *testing.T) {
	table, _ := readIfTable()
	want := sdkp2p.PossibilityPossible
	if len(mdns.Usable(table)) == 0 {
		want = sdkp2p.PossibilityNoInterfaces
	}
	if got := mdnsProbe(context.Background(), 0); got != want {
		t.Fatalf("probe %v, want %v", got, want)
	}
	for v, p := range map[mdns.Verdict]sdkp2p.Possibility{
		mdns.Possible:     sdkp2p.PossibilityPossible,
		mdns.NoInterfaces: sdkp2p.PossibilityNoInterfaces,
		mdns.Restricted:   sdkp2p.PossibilityRestricted,
		mdns.Unknown:      sdkp2p.PossibilityUnknown,
	} {
		if possibilityOf(v) != p {
			t.Fatalf("%v → %v", v, possibilityOf(v))
		}
	}
}

// A session that hears nothing from another device for rxSilenceAfter says
// multicast does not reach this device; the warning goes once a packet
// from another device arrives.
func TestRxSilenceWarning(t *testing.T) {
	table, _ := readIfTable()
	if len(mdns.Usable(table)) == 0 {
		t.Skip("no usable interface on this host")
	}
	var rx int64
	oldCount, oldAfter := rxCount, rxSilenceAfter
	rxCount, rxSilenceAfter = func() int64 { return rx }, 30*time.Millisecond
	t.Cleanup(func() { rxCount, rxSilenceAfter = oldCount, oldAfter })

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	watchRxSilence(ctx)
	if l, ok := mdnsDiscoveryInfo()["multicastLock"].(string); !ok || l == "" {
		t.Fatalf("info has no multicastLock: %v", mdnsDiscoveryInfo())
	}
	if w := mdnsDiscoveryInfo()["multicastWarning"]; w != multicastSilenceWarning {
		t.Fatalf("no warning after a silent session: %v", mdnsDiscoveryInfo())
	}
	rx++
	if _, ok := mdnsDiscoveryInfo()["multicastWarning"]; ok {
		t.Fatal("warning kept after a packet from another device")
	}
	// A session that hears something raises nothing.
	rxSilence.raised = false
	go func() { time.Sleep(5 * time.Millisecond); rx++ }()
	watchRxSilence(ctx)
	if _, ok := mdnsDiscoveryInfo()["multicastWarning"]; ok {
		t.Fatal("warning raised although a packet arrived")
	}
}
