//go:build experiment

// The README's disk numbers: flutter_edge_ai_any 0.2.0 on any-sync-sdk
// v0.8.3 / any-store v2.6.1, the questions 0.1.0's X5 and LAN runs
// answered on v0.7.4 / v2.4.3. Not part of `go test ./...`:
//
//	go test -tags experiment -run 'TestExp(Disk|Lan|Joiner)' -v .
package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"math/rand"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/anyproto/any-sync-sdk/space"
)

func expDirSize(p string) int64 {
	var n int64
	_ = filepath.Walk(p, func(_ string, fi os.FileInfo, err error) error {
		if err == nil && !fi.IsDir() {
			n += fi.Size()
		}
		return nil
	})
	return n
}

func mb(n int64) string { return fmt.Sprintf("%.1f MB", float64(n)/1e6) }

// Disk, measured after the account is closed (WAL checkpointed): (a) 1,000
// realistic documents (one create change: doc JSON with 320 B of text and
// one 384-dim vector leaf); (b) 10,000 created objects with one $set
// change each (0.1.0's X5), then all deleted.
func TestExpDisk(t *testing.T) {
	m := newMnemonic(t)
	base := t.TempDir()
	cfg := acctCfg{base: base, mnemonic: m, nodeConf: deadNodeConf(t)}
	data := filepath.Join(base, "data")
	A := openAt(t, cfg)
	sid := mustCreateSpace(t, A, "disk")
	ids := mustRagBundles(t, A, sid, true)
	_ = A.closeNow()
	empty := expDirSize(data)
	reopen := func() *account {
		a, err := openAccount(acctOpts(t, cfg))
		if err != nil {
			t.Fatal(err)
		}
		return a
	}

	A = reopen()
	vec := make([]byte, 384*4)
	rand.Read(vec)
	leaf := map[string]any{"v": base64.StdEncoding.EncodeToString(vec), "h": strings.Repeat("a", 64)}
	content := strings.Repeat("lorem ipsum dolor sit amet ", 12) // ~320 B
	start := time.Now()
	for i := 0; i < 1000; i++ {
		doc := fmt.Sprintf(`{"fmt":1,"loc":"notes","key":"k%d","rev":%d,"mod":"text","content":%q,"meta":null}`, i, 1000+i, content)
		if _, err := patch(A, sid, map[string]any{"create": map[string]any{"type": ids.doc}},
			[]any{map[string]any{"xkey": "doc", "value": doc}, map[string]any{"xkey": "vecs", "leaf": "p1-384", "value": leaf}}); err != nil {
			t.Fatal(err)
		}
	}
	took := time.Since(start)
	_ = A.closeNow()
	docs := expDirSize(data)
	t.Logf("DOCS1000: written in %v; after close %s -> %s = %.1f KB per document", took, mb(empty), mb(docs), float64(docs-empty)/1000/1e3)

	A = reopen()
	sp, _ := A.space(sid)
	n := 10000
	var created []string
	start = time.Now()
	for i := 0; i < n; i++ {
		o, err := sp.Objects().Create(A.ctx, space.CreateObjectOpts{Type: ids.doc})
		if err != nil {
			t.Fatal(err)
		}
		created = append(created, o)
		if _, err := sp.Modify(A.ctx, space.ModifyBatch{ObjectId: o, Dataset: "objects", Records: []space.RecordModify{{Id: o, Upsert: true,
			Ops: []space.Op{{Type: space.OpSet, Path: ids.doc + "." + ids.docProp, Value: fmt.Sprint(i)}}}}}); err != nil {
			t.Fatal(err)
		}
	}
	took = time.Since(start)
	_ = A.closeNow()
	x5 := expDirSize(data)
	t.Logf("X5: %d objects in %v; after close %s -> %s = %.1f KB per object", n, took, mb(docs), mb(x5), float64(x5-docs)/float64(n)/1e3)

	A = reopen()
	sp, _ = A.space(sid)
	start = time.Now()
	for i, o := range created {
		if err := sp.Objects().Delete(A.ctx, o); err != nil {
			t.Fatalf("delete %d: %v", i, err)
		}
	}
	took = time.Since(start)
	_ = A.closeNow()
	del := expDirSize(data)
	t.Logf("X5 deletes: %d in %v; after close %s -> %s (%+.1f MB)", n, took, mb(x5), mb(del), float64(del-x5)/1e6)
	A = reopen()
	time.Sleep(70 * time.Second)
	_ = A.closeNow()
	t.Logf("X5 after a reopen, 70 s and a close: %s", mb(expDirSize(data)))
	files, _ := filepath.Glob(filepath.Join(data, "*"))
	for _, f := range files {
		t.Logf("  %s %s", filepath.Base(f), mb(expDirSize(f)))
	}
}

// LAN: the first-open distribution of a second device (B resolves a space A
// created), and write -> visible latency once both have it.
func TestExpLan(t *testing.T) {
	rounds := 6
	var firsts []time.Duration
	for r := 0; r < rounds; r++ {
		m := newMnemonic(t)
		svc := fmt.Sprintf("_fea%x._tcp", rand.Int31())
		base := t.TempDir()
		A := openAt(t, acctCfg{base: filepath.Join(base, "A"), mnemonic: m, nodeConf: deadNodeConf(t), service: svc, p2p: true, token: "A"})
		sid := mustCreateSpace(t, A, "lan")
		ids := mustRagBundles(t, A, sid, true)
		if r == 0 {
			// 1,000 documents written and deleted before B ever joins.
			spA, _ := A.space(sid)
			for i := 0; i < 1000; i++ {
				res, err := patch(A, sid, map[string]any{"create": map[string]any{"type": ids.doc}},
					[]any{map[string]any{"xkey": "doc", "value": strings.Repeat("x", 300)}})
				if err != nil {
					t.Fatal(err)
				}
				if err := spA.Objects().Delete(A.ctx, res["id"].(string)); err != nil {
					t.Fatal(err)
				}
			}
		}
		B := openAt(t, acctCfg{base: filepath.Join(base, "B"), mnemonic: m, nodeConf: deadNodeConf(t), service: svc, p2p: true, token: "B"})
		requireLANPeer(t, A, B)
		t0 := time.Now()
		for {
			if known, _ := B.knows(sid); known {
				break
			}
			h := B.startOp(func(ctx context.Context) (any, error) { return B.spaceListSync(ctx, 5*time.Second) })
			waitOpDone(t, h, 10*time.Second)
		}
		h := B.startOp(func(ctx context.Context) (any, error) { return B.resolve(ctx, sid) })
		if _, err := waitOpDone(t, h, 4*time.Minute); err != nil {
			t.Fatal(err)
		}
		d := time.Since(t0)
		firsts = append(firsts, d)
		t.Logf("LAN round %d: B resolved the space after %v", r, d)
		if r == 0 {
			time.Sleep(15 * time.Second)
			t.Logf("LAN joiner after 1000 deleted documents: A data %s, B data %s",
				mb(expDirSize(filepath.Join(base, "A", "data"))), mb(expDirSize(filepath.Join(base, "B", "data"))))
		}
		if r == rounds-1 {
			// write -> visible on B, 10 writes
			spB, _ := B.space(sid)
			var lats []time.Duration
			for i := 0; i < 10; i++ {
				w0 := time.Now()
				res, err := patch(A, sid, map[string]any{"create": map[string]any{"type": ids.doc}},
					[]any{map[string]any{"xkey": "doc", "value": fmt.Sprintf(`{"i":%d}`, i)}})
				if err != nil {
					t.Fatal(err)
				}
				id := res["id"].(string)
				for {
					if _, err := spB.Objects().Get(B.ctx, id); err == nil {
						break
					}
					if time.Since(w0) > time.Minute {
						t.Fatalf("write %d never reached B", i)
					}
					time.Sleep(time.Millisecond)
				}
				lats = append(lats, time.Since(w0))
				time.Sleep(200 * time.Millisecond)
			}
			sort.Slice(lats, func(i, j int) bool { return lats[i] < lats[j] })
			t.Logf("LAN write->visible on B (10): min %v median %v max %v", lats[0], lats[5], lats[9])
		}
		_ = A.closeNow()
		_ = B.closeNow()
	}
	sort.Slice(firsts, func(i, j int) bool { return firsts[i] < firsts[j] })
	t.Logf("LAN first open (%d rounds, sorted): %v", rounds, firsts)
}

// A device joining after 1,000 documents were written and deleted: its data
// directory after both accounts closed, against an empty space's.
func TestExpJoiner(t *testing.T) {
	m := newMnemonic(t)
	svc := fmt.Sprintf("_fea%x._tcp", rand.Int31())
	base := t.TempDir()
	cfgA := acctCfg{base: filepath.Join(base, "A"), mnemonic: m, nodeConf: deadNodeConf(t), service: svc, p2p: true, token: "A"}
	cfgB := acctCfg{base: filepath.Join(base, "B"), mnemonic: m, nodeConf: deadNodeConf(t), service: svc, p2p: true, token: "B"}
	A := openAt(t, cfgA)
	sid := mustCreateSpace(t, A, "joiner")
	ids := mustRagBundles(t, A, sid, true)
	spA, _ := A.space(sid)
	keep, err := patch(A, sid, map[string]any{"create": map[string]any{"type": ids.doc}}, []any{map[string]any{"xkey": "doc", "value": "kept"}})
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 1000; i++ {
		res, err := patch(A, sid, map[string]any{"create": map[string]any{"type": ids.doc}},
			[]any{map[string]any{"xkey": "doc", "value": strings.Repeat("x", 300)}})
		if err != nil {
			t.Fatal(err)
		}
		if err := spA.Objects().Delete(A.ctx, res["id"].(string)); err != nil {
			t.Fatal(err)
		}
	}
	B := openAt(t, cfgB)
	requireLANPeer(t, A, B)
	for {
		if known, _ := B.knows(sid); known {
			break
		}
		h := B.startOp(func(ctx context.Context) (any, error) { return B.spaceListSync(ctx, 5*time.Second) })
		waitOpDone(t, h, 10*time.Second)
	}
	h := B.startOp(func(ctx context.Context) (any, error) { return B.resolve(ctx, sid) })
	if _, err := waitOpDone(t, h, 4*time.Minute); err != nil {
		t.Fatal(err)
	}
	spB, _ := B.space(sid)
	until := time.Now().Add(2 * time.Minute)
	for {
		if _, err := spB.Objects().Get(B.ctx, keep["id"].(string)); err == nil {
			break
		}
		if time.Now().After(until) {
			t.Fatal("B never got the kept document")
		}
		time.Sleep(50 * time.Millisecond)
	}
	time.Sleep(10 * time.Second)
	n, _ := spB.QueryObjects().Filter(map[string]any{"any.type": ids.doc}).Count(B.ctx)
	_ = A.closeNow()
	_ = B.closeNow()
	t.Logf("JOINER: B sees %d document(s); after close A data %s, B data %s", n,
		mb(expDirSize(filepath.Join(base, "A", "data"))), mb(expDirSize(filepath.Join(base, "B", "data"))))
}

// After 10,000 objects were deleted (and the account reopened), do 10,000
// new ones reuse the freed space? The data directory's growth against the
// same 10,000 writes into a store that never deleted anything.
func TestExpDiskReuse(t *testing.T) {
	run := func(deleteFirst bool) (before, after int64) {
		m := newMnemonic(t)
		base := t.TempDir()
		cfg := acctCfg{base: base, mnemonic: m, nodeConf: deadNodeConf(t)}
		data := filepath.Join(base, "data")
		A := openAt(t, cfg)
		sid := mustCreateSpace(t, A, "reuse")
		ids := mustRagBundles(t, A, sid, true)
		write := func(a *account, n int) []string {
			h := a.startOp(func(ctx context.Context) (any, error) { return a.resolve(ctx, sid) })
			if _, err := waitOpDone(t, h, time.Minute); err != nil {
				t.Fatal(err)
			}
			sp, err := a.space(sid)
			if err != nil {
				t.Fatal(err)
			}
			var out []string
			for i := 0; i < n; i++ {
				o, err := sp.Objects().Create(a.ctx, space.CreateObjectOpts{Type: ids.doc})
				if err != nil {
					t.Fatal(err)
				}
				if _, err := sp.Modify(a.ctx, space.ModifyBatch{ObjectId: o, Dataset: "objects", Records: []space.RecordModify{{Id: o, Upsert: true,
					Ops: []space.Op{{Type: space.OpSet, Path: ids.doc + "." + ids.docProp, Value: fmt.Sprint(i)}}}}}); err != nil {
					t.Fatal(err)
				}
				out = append(out, o)
			}
			return out
		}
		reopen := func() *account {
			a, err := openAccount(acctOpts(t, cfg))
			if err != nil {
				t.Fatal(err)
			}
			return a
		}
		if deleteFirst {
			created := write(A, 10000)
			sp, err := A.space(sid)
			if err != nil {
				t.Fatal(err)
			}
			for _, o := range created {
				if err := sp.Objects().Delete(A.ctx, o); err != nil {
					t.Fatal(err)
				}
			}
		}
		_ = A.closeNow()
		A = reopen()
		_ = A.closeNow()
		before = expDirSize(data)
		A = reopen()
		write(A, 10000)
		_ = A.closeNow()
		after = expDirSize(data)
		return before, after
	}
	fb, fa := run(false)
	t.Logf("REUSE fresh store: %s -> %s (+%s for 10,000 new objects)", mb(fb), mb(fa), mb(fa-fb))
	db, da := run(true)
	t.Logf("REUSE after 10,000 deletes: %s -> %s (+%s for 10,000 new objects)", mb(db), mb(da), mb(da-db))
}

// One device of a two-process LAN run (the 60 s first-open capture): run
// with ANY_LAN_ROLE=A or B and the same ANY_LAN_DIR, B after A. Each process
// logs the SDK at debug to its stderr and writes its events to
// <dir>/<role>.events.jsonl.
func TestExpLanDevice(t *testing.T) {
	role, dir := os.Getenv("ANY_LAN_ROLE"), os.Getenv("ANY_LAN_DIR")
	if role == "" || dir == "" {
		t.Skip("ANY_LAN_ROLE and ANY_LAN_DIR")
	}
	ev, err := os.OpenFile(filepath.Join(dir, role+".events.jsonl"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	defer ev.Close()
	event := func(name string, kv ...any) {
		m := map[string]any{"ts": time.Now().UTC().Format(time.RFC3339Nano), "event": name}
		for i := 0; i+1 < len(kv); i += 2 {
			m[fmt.Sprint(kv[i])] = kv[i+1]
		}
		b, _ := json.Marshal(m)
		ev.Write(append(b, '\n'))
	}
	type shared struct{ Mnemonic, Space, Service string }
	state := filepath.Join(dir, "shared.json")
	open := func(m, svc string) *account {
		var o map[string]any
		_ = json.Unmarshal([]byte(acctOpts(t, acctCfg{base: filepath.Join(dir, role), mnemonic: m, nodeConf: deadNodeConf(t), service: svc, p2p: true, token: role})), &o)
		o["logLevel"] = "debug"
		b, _ := json.Marshal(o)
		a, err := openAccount(string(b))
		if err != nil {
			t.Fatal(err)
		}
		event("account_open", "peerId", a.sdk.PeerId())
		return a
	}
	if role == "A" {
		m := newMnemonic(t)
		svc := fmt.Sprintf("_fea%x._tcp", rand.Int31())
		a := open(m, svc)
		defer a.closeNow()
		sid := mustCreateSpace(t, a, "lan60")
		event("space_created", "spaceId", sid)
		ids := mustRagBundles(t, a, sid, true)
		for i := 0; i < 6; i++ {
			if _, err := patch(a, sid, map[string]any{"create": map[string]any{"type": ids.doc}},
				[]any{map[string]any{"xkey": "doc", "value": fmt.Sprintf(`{"i":%d}`, i)}}); err != nil {
				t.Fatal(err)
			}
		}
		event("objects_written", "count", 6)
		b, _ := json.Marshal(shared{m, sid, svc})
		if err := os.WriteFile(state, b, 0o600); err != nil {
			t.Fatal(err)
		}
		for deadline := time.Now().Add(4 * time.Minute); time.Now().Before(deadline); time.Sleep(200 * time.Millisecond) {
			if _, err := os.Stat(filepath.Join(dir, "B.done")); err == nil {
				event("b_done_seen")
				return
			}
		}
		event("timeout")
		return
	}
	var sh shared
	for deadline := time.Now().Add(time.Minute); ; time.Sleep(100 * time.Millisecond) {
		if b, err := os.ReadFile(state); err == nil && json.Unmarshal(b, &sh) == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("A never wrote its state")
		}
	}
	b := open(sh.Mnemonic, sh.Service)
	defer b.closeNow()
	t0 := time.Now()
	for {
		if known, _ := b.knows(sh.Space); known {
			break
		}
		h := b.startOp(func(ctx context.Context) (any, error) { return b.spaceListSync(ctx, 5*time.Second) })
		waitOpDone(t, h, 10*time.Second)
	}
	event("space_learned", "afterMs", time.Since(t0).Milliseconds())
	t1 := time.Now()
	h := b.startOp(func(ctx context.Context) (any, error) { return b.resolve(ctx, sh.Space) })
	if _, err := waitOpDone(t, h, 4*time.Minute); err != nil {
		t.Fatal(err)
	}
	event("space_opened", "openMs", time.Since(t1).Milliseconds())
	sp, _ := b.space(sh.Space)
	for deadline := time.Now().Add(3 * time.Minute); ; time.Sleep(50 * time.Millisecond) {
		n, _ := sp.QueryObjects().Count(b.ctx)
		if n > 0 {
			event("first_objects", "count", n, "afterOpenMs", time.Since(t1).Milliseconds())
			break
		}
		if time.Now().After(deadline) {
			event("no_objects")
			break
		}
	}
	_ = os.WriteFile(filepath.Join(dir, "B.done"), nil, 0o644)
}
