//go:build darwin

package main

import (
	"context"
	"encoding/json"
	"path/filepath"
	"testing"
	"time"
)

// Two devices of one account in this process, discovering each other
// through the dns_sd driver (mDNSResponder) and syncing a space: B learns
// the space from the tech space, resolves it and reads A's document.
// Skipped with -short; outside the command sandbox only.
func TestTwoAccountsOverDnssd(t *testing.T) {
	typ := requireDnssd(t)
	m := newMnemonic(t)
	base := t.TempDir()
	A := openAt(t, acctCfg{base: filepath.Join(base, "A"), mnemonic: m, nodeConf: deadNodeConf(t), service: typ, p2p: true, token: "A"})
	sid := mustCreateSpace(t, A, "dnssd")
	ids := mustRagBundles(t, A, sid, true)
	doc, err := patch(A, sid, map[string]any{"create": map[string]any{"type": ids.doc}},
		[]any{map[string]any{"xkey": "doc", "value": `{"fmt":1,"key":"dnssd"}`}})
	if err != nil {
		t.Fatal(err)
	}
	docId := doc["id"].(string)

	B := openAt(t, acctCfg{base: filepath.Join(base, "B"), mnemonic: m, nodeConf: deadNodeConf(t), service: typ, p2p: true, token: "B"})
	for _, x := range []*account{A, B} {
		p2p := x.info()["p2p"].(map[string]any)
		if p2p["discovery"] != "dns_sd" {
			t.Fatalf("info().p2p %v: not the dns_sd driver", p2p)
		}
	}
	requireLANPeer(t, A, B)
	if p := A.info()["p2p"].(map[string]any)["probe"]; p != "possible" {
		t.Fatalf("probe verdict %v", p)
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
		if err != nil {
			t.Fatal(err)
		}
		it := rr["items"].([]map[string]any)[0]
		if it["state"] == "ok" {
			if it["props"].(map[string]any)["doc"] != `{"fmt":1,"key":"dnssd"}` {
				t.Fatalf("B reads %v", it)
			}
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("B never saw the document: %v", it)
		}
		time.Sleep(200 * time.Millisecond)
	}
	t.Logf("B read A's document %v after the peers met", time.Since(t0))
}
