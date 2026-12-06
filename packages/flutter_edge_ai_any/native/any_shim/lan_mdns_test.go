//go:build anymdns

package main

// Design §6.2: the Android discovery backend on a desktop host. Two devices
// of one account in this process sync a space over LAN p2p with OUR mDNS
// driver and probe, while the SDK's interface enumeration fails as it does
// in an Android app (netlink denied). The SDK's OwnAddresses are therefore
// empty on both sides: the sync works only because the receiving side
// records the caller's observed QUIC address and dials back (research
// §1.4). Both devices share one address, so their mDNS reaches each other
// by multicast loopback on the host's interface.
//
// Run outside any sandbox that blocks multicast:
//   go test -tags anymdns -run TestTwoDevicesOverLANWithMDNSDriver -v .

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math/rand"
	"net"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	sdkp2p "github.com/anyproto/any-sync-sdk/p2p"

	"anyshim/mdns"
)

func TestTwoDevicesOverLANWithMDNSDriver(t *testing.T) {
	if testing.Short() {
		t.Skip("network")
	}
	table, err := readIfTable()
	if err != nil || len(mdns.Usable(table)) == 0 {
		t.Skipf("no usable interface (%v)", err)
	}
	// The platform backend installs itself at the first account open (on
	// darwin the dns_sd driver): install it now so it cannot replace ours.
	installDiscovery()
	var drivers, probes atomic.Int32
	sdkp2p.SetDriverFactory(func() sdkp2p.Driver { drivers.Add(1); return newMDNSDriver() })
	sdkp2p.SetPossibilityProbe(func(ctx context.Context, port int) sdkp2p.Possibility {
		probes.Add(1)
		return mdnsProbe(ctx, port)
	})
	errNetlink := errors.New("route ip+net: netlinkrib: permission denied")
	sdkp2p.SetInterfaceProvider(func() ([]net.Interface, error) { return nil, errNetlink })
	t.Cleanup(func() {
		sdkp2p.SetDriverFactory(nil)
		sdkp2p.SetPossibilityProbe(nil)
		sdkp2p.SetInterfaceProvider(nil)
		platformInstallDiscovery() // back to this target's own backend
	})
	if _, err := sdkp2p.InterfaceProvider()(); err == nil {
		t.Fatal("the SDK still enumerates interfaces")
	}

	m := newMnemonic(t)
	svc := fmt.Sprintf("_fea%x._tcp", rand.Int31())
	base := t.TempDir()
	A := openAt(t, acctCfg{base: filepath.Join(base, "A"), mnemonic: m, nodeConf: deadNodeConf(t), service: svc, p2p: true, token: "A"})
	sid := mustCreateSpace(t, A, "lan-mdns")
	ids := mustRagBundles(t, A, sid, true)
	doc, err := patch(A, sid, map[string]any{"create": map[string]any{"type": ids.doc}},
		[]any{map[string]any{"xkey": "doc", "value": `{"fmt":1,"key":"m"}`}})
	if err != nil {
		t.Fatal(err)
	}
	docId := doc["id"].(string)

	B := openAt(t, acctCfg{base: filepath.Join(base, "B"), mnemonic: m, nodeConf: deadNodeConf(t), service: svc, p2p: true, token: "B"})
	if drivers.Load() != 2 {
		t.Fatalf("our driver made %d times, want once per SDK", drivers.Load())
	}
	requireLANPeer(t, A, B)
	if probes.Load() == 0 {
		t.Fatal("the SDK never asked our probe")
	}
	t0 := time.Now()
	if !learnSpace(t, B, sid, t0.Add(3*time.Minute)) {
		t.Fatal("B never learned the space")
	}
	h := B.startOp(func(ctx context.Context) (any, error) { return B.resolve(ctx, sid) })
	if _, err := waitOpDone(t, h, 4*time.Minute); err != nil {
		t.Fatalf("resolve on B: %v", err)
	}
	req, _ := json.Marshal(map[string]any{"ids": []string{docId}, "xkeys": []string{"doc"}})
	deadline := time.Now().Add(2 * time.Minute)
	for {
		rr, err := B.objectRead(sid, string(req))
		if err != nil && codeOf(err) != codeNotFound {
			t.Fatal(err)
		}
		if err == nil {
			it := rr["items"].([]map[string]any)[0]
			if it["state"] == "ok" {
				if it["props"].(map[string]any)["doc"] != `{"fmt":1,"key":"m"}` {
					t.Fatalf("B reads %v", it)
				}
				break
			}
		}
		if time.Now().After(deadline) {
			t.Fatal("B never saw the document")
		}
		time.Sleep(200 * time.Millisecond)
	}
	t.Logf("B read A's document %v after discovery (OwnAddresses empty on both)", time.Since(t0))
}
