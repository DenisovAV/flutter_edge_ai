package main

import (
	editor "anyshim/third_party/any_editor"
	"errors"

	"context"
	"encoding/json"
	"fmt"
	"math/rand"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/anyproto/any-sync-sdk/space"
)

// ------------------------------------------------------------ helpers

func mkManifest(t *testing.T, a *account, sid, root, name string, ops ...any) string {
	t.Helper()
	all := append([]any{map[string]any{"xkey": "loc", "value": name}}, ops...)
	m, err := patch(a, sid, map[string]any{"create": map[string]any{"type": root}}, all)
	if err != nil {
		t.Fatal(err)
	}
	return m["id"].(string)
}

func leaf(x, l string, v any) any { return map[string]any{"xkey": x, "leaf": l, "value": v} }

func manifests(t *testing.T, a *account, sid, name string) (canonical any, refs []manifestRef, v1 bool) {
	t.Helper()
	r, err := a.ragManifests(sid, name)
	if err != nil {
		t.Fatal(err)
	}
	return r["canonical"], r["manifests"].([]manifestRef), r["v1Present"].(bool)
}

func tombs(t *testing.T, a *account, sid, obj, coll string) map[string][]float64 {
	t.Helper()
	r, err := a.recordsRead(sid, obj, coll, "", 0, 0)
	if err != nil {
		t.Fatal(err)
	}
	out := map[string][]float64{}
	for _, rec := range r["records"].([]map[string]any) {
		var revs []float64
		for _, v := range rec["revs"].([]any) {
			revs = append(revs, toF(v))
		}
		sort.Float64s(revs)
		out[rec["id"].(string)] = revs
	}
	return out
}

func toF(v any) float64 {
	switch x := v.(type) {
	case float64:
		return x
	case int:
		return float64(x)
	case int64:
		return float64(x)
	}
	panic(fmt.Sprintf("%T", v))
}

func props(t *testing.T, a *account, sid, id string, xkeys ...string) map[string]any {
	t.Helper()
	req, _ := json.Marshal(map[string]any{"ids": []string{id}, "xkeys": xkeys})
	r, err := a.objectRead(sid, string(req))
	if err != nil {
		t.Fatal(err)
	}
	return r["items"].([]map[string]any)[0]["props"].(map[string]any)
}

// ------------------------------------------------------------ manifests

func TestRagManifestsCanonical(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "man")
	if c, refs, v1 := manifests(t, a, sid, "main"); c != nil || len(refs) != 0 || v1 {
		t.Fatalf("before install: %v %v %v", c, refs, v1)
	}
	ids := mustRagBundles(t, a, sid, true)
	if c, _, _ := manifests(t, a, sid, "main"); c != nil {
		t.Fatalf("no manifest yet: %v", c)
	}
	m1 := mkManifest(t, a, sid, ids.loc, "main")
	m2 := mkManifest(t, a, sid, ids.loc, "main")
	mkManifest(t, a, sid, ids.loc, "other")
	c, refs, _ := manifests(t, a, sid, "main")
	want := min(m1, m2)
	if c != want || len(refs) != 2 || refs[0].Id != want {
		t.Fatalf("canonical %v refs %v, want %s first", c, refs, want)
	}
	if _, err := a.ragManifests(sid, ""); codeOf(err) != codeInvalidArgument {
		t.Fatalf("empty name: %v", err)
	}
}

// Two manifests of one location (two first publishes at once) that
// conflict: a merge copies the other one's leaves and tombstones into the
// canonical one, never overwrites a leaf it has, keeps the other one while
// the conflict stands, and is idempotent.
func TestRagMergeDuplicateManifests(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "dup")
	ids := mustRagBundles(t, a, sid, true)
	m1 := mkManifest(t, a, sid, ids.loc, "main", leaf("core", "text", map[string]any{"fmt": 1}), leaf("profiles", "p1", map[string]any{"dim": 4}))
	m2 := mkManifest(t, a, sid, ids.loc, "main", leaf("fields", "a-string", map[string]any{"fmt": 1}), leaf("profiles", "p1", map[string]any{"dim": 8}), leaf("textSearch", "on", true))
	canon, other := min(m1, m2), max(m1, m2)
	k := strings.Repeat("a", 64)
	k2 := strings.Repeat("b", 64)
	if err := a.recordsModify(sid, m1, ids.tombstones, `[{"id":"`+k+`","set":{"key":"x"},"addToSet":{"revs":1}}]`); err != nil {
		t.Fatal(err)
	}
	if err := a.recordsModify(sid, m2, ids.tombstones, `[{"id":"`+k+`","set":{"key":"x"},"addToSet":{"revs":2}},{"id":"`+k2+`","set":{"key":"y"},"addToSet":{"revs":3}}]`); err != nil {
		t.Fatal(err)
	}
	canonProfile := props(t, a, sid, canon, "profiles")["profiles"].(map[string]any)["p1"]
	head := func() any {
		r, err := a.changesSince(sid, 0, 1)
		if err != nil {
			t.Fatal(err)
		}
		return r["maxApplySeq"]
	}
	var after1 any
	for i := 0; i < 2; i++ {
		r, err := a.ragMerge(sid, "")
		if err != nil {
			t.Fatal(err)
		}
		// The two manifests give profile p1 different values: everything
		// else is copied, the conflict is an error, and the other manifest
		// stays (it is deleted only once folded).
		if r.ManifestsCopied != 0 || len(r.Errors) != 1 || !strings.Contains(r.Errors[0].Message, "profiles.p1 differs") || r.Errors[0].Code != codeConflict || r.Errors[0].Loc != "main" || r.ManifestCreated {
			t.Fatalf("merge %d: %+v", i, r)
		}
		if i == 0 {
			after1 = head()
		} else if h := head(); h != after1 {
			// A merge with nothing to copy writes nothing: a change would
			// wake every peer's follower, whose pull merges again.
			t.Fatalf("a second merge changed the space: head %v -> %v", after1, h)
		}
	}
	p := props(t, a, sid, canon, "core", "fields", "profiles", "textSearch")
	if p["core"].(map[string]any)["text"] == nil || p["fields"].(map[string]any)["a-string"] == nil || p["textSearch"].(map[string]any)["on"] != true {
		t.Fatalf("canonical after merge: %v", p)
	}
	if !reflect.DeepEqual(p["profiles"].(map[string]any)["p1"], canonProfile) {
		t.Fatalf("a leaf the canonical had was overwritten: %v, was %v", p["profiles"], canonProfile)
	}
	got := tombs(t, a, sid, canon, ids.tombstones)
	if !reflect.DeepEqual(got, map[string][]float64{k: {1, 2}, k2: {3}}) {
		t.Fatalf("canonical tombstones %v", got)
	}
	if st, _, _ := objectState(a.ctx, mustSpace(t, a, sid), other); st != "ok" {
		t.Fatalf("the other manifest was %s; it must stay", st)
	}
}

// fakeResolve stands in for Bundles().ResolveLoser in tests whose losers
// are testExtraLosers (not registry losers): it records the root and
// drops it from the losers, as a resolved loser leaves the registry's.
func fakeResolve(t *testing.T) *[]string {
	t.Helper()
	var got []string
	orig := resolveLoserHook
	resolveLoserHook = func(_ context.Context, _ space.Space, bundleId, root string) error {
		got = append(got, root)
		var keep []string
		for _, r := range testExtraLosers[bundleId] {
			if r != root {
				keep = append(keep, r)
			}
		}
		testExtraLosers[bundleId] = keep
		return nil
	}
	t.Cleanup(func() { resolveLoserHook = orig })
	return &got
}

// keepLosers records resolutions but keeps the losers, for tests that
// write under a loser again after a pass emptied it.
func keepLosers(t *testing.T) {
	t.Helper()
	orig := resolveLoserHook
	resolveLoserHook = func(context.Context, space.Space, string, string) error { return nil }
	t.Cleanup(func() { resolveLoserHook = orig })
}

// A duplicate manifest without a conflict is folded into the canonical
// one and deleted, so the next merge has nothing to do.
func TestRagMergeDuplicateFoldedAndDeleted(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "dup2")
	ids := mustRagBundles(t, a, sid, true)
	m1 := mkManifest(t, a, sid, ids.loc, "main", leaf("core", "text", map[string]any{"fmt": 1}))
	m2 := mkManifest(t, a, sid, ids.loc, "main", leaf("fields", "a-string", map[string]any{"fmt": 1}))
	canon, other := min(m1, m2), max(m1, m2)
	// Without resolve (the caller's gate not passed): copied, kept.
	r, err := a.ragMerge(sid, "")
	if err != nil || r.ManifestsCopied != 1 || r.AwaitingResolve != 1 || len(r.Errors) != 0 {
		t.Fatalf("merge: %+v %v", r, err)
	}
	if st, _, _ := objectState(a.ctx, mustSpace(t, a, sid), other); st != "ok" {
		t.Fatalf("a folded manifest was deleted without resolve: %s", st)
	}
	r, err = a.ragMerge(sid, `{"resolve":true}`)
	if err != nil || len(r.Errors) != 0 || len(r.ResolveErrors) != 0 {
		t.Fatalf("resolve merge: %+v %v", r, err)
	}
	if st, _, _ := objectState(a.ctx, mustSpace(t, a, sid), other); st != "deleted" {
		t.Fatalf("the folded manifest is %s", st)
	}
	p := props(t, a, sid, canon, "core", "fields")
	if p["core"].(map[string]any)["text"] == nil || p["fields"].(map[string]any)["a-string"] == nil {
		t.Fatalf("canonical after merge: %v", p)
	}
	if c, refs, _ := manifests(t, a, sid, "main"); c != canon || len(refs) != 1 {
		t.Fatalf("manifests after merge: %v %v", c, refs)
	}
	if r, err := a.ragMerge(sid, ""); err != nil || r.ManifestsCopied != 0 || r.AwaitingResolve != 0 || len(r.Errors) != 0 {
		t.Fatalf("second merge: %+v %v", r, err)
	}
}

func mustSpace(t *testing.T, a *account, sid string) space.Space {
	t.Helper()
	sp, err := a.space(sid)
	if err != nil {
		t.Fatal(err)
	}
	return sp
}

// A losing root (simulated: a second install of the same declarations
// under a test id, reported as a loser): its manifests are copied into a
// winner manifest created for them and deleted, its documents re-created
// under the winner type and deleted, and a loser with nothing left under
// it is resolved. A document whose doc has not arrived stays pending and
// keeps its loser until it moves.
func TestRagMergeLoserRoots(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "fork")
	ids := mustRagBundles(t, a, sid, true)
	sp := mustSpace(t, a, sid)
	lreq := ragLocationBundle()
	lreq.Id, lreq.XKey = "test.loser.location", "test.loser.location"
	dreq := ragDocumentBundle()
	dreq.Id, dreq.XKey = "test.loser.document", "test.loser.document"
	lb, _, err := sp.Bundles().Ensure(a.ctx, lreq)
	if err != nil {
		t.Fatal(err)
	}
	db, _, err := sp.Bundles().Ensure(a.ctx, dreq)
	if err != nil {
		t.Fatal(err)
	}
	L, D := lb.RootId, db.RootId
	testExtraLosers[ragLocationBundleId] = []string{L}
	testExtraLosers[ragDocumentBundleId] = []string{D}
	t.Cleanup(func() {
		delete(testExtraLosers, ragLocationBundleId)
		delete(testExtraLosers, ragDocumentBundleId)
	})
	resolved := fakeResolve(t)

	lm := mkManifest(t, a, sid, L, "main", leaf("core", "text", map[string]any{"fmt": 1}), leaf("textSearch", "on", true))
	k := strings.Repeat("c", 64)
	if err := a.recordsModify(sid, lm, tombCollection(L), `[{"id":"`+k+`","set":{"key":"z"},"addToSet":{"revs":7}}]`); err != nil {
		t.Fatal(err)
	}
	ld, err := patch(a, sid, map[string]any{"create": map[string]any{"type": D}},
		[]any{map[string]any{"xkey": "doc", "value": `{"fmt":1,"key":"k1","rev":5}`}, leaf("vecs", "h1", map[string]any{"dim": 2})})
	if err != nil {
		t.Fatal(err)
	}
	// A loser document whose doc has not arrived (vector leaf only).
	half, err := patch(a, sid, map[string]any{"create": map[string]any{"type": D}}, []any{leaf("vecs", "h1", map[string]any{"dim": 2})})
	if err != nil {
		t.Fatal(err)
	}

	// Without resolve: copied and moved, nothing deleted or resolved.
	r, err := a.ragMerge(sid, "")
	if err != nil {
		t.Fatal(err)
	}
	if !r.ManifestCreated || r.ManifestsCopied != 1 || r.DocumentsMoved != 1 || len(r.Errors) != 0 || r.LosersResolved != 0 || r.AwaitingResolve != 1 {
		t.Fatalf("merge: %+v", r)
	}
	if len(*resolved) != 0 {
		t.Fatalf("resolved %v without resolve", *resolved)
	}
	if st, _, _ := objectState(a.ctx, sp, lm); st != "ok" {
		t.Fatalf("the loser manifest is %s before a resolve pass", st)
	}
	r, err = a.ragMerge(sid, `{"resolve":true}`)
	if err != nil {
		t.Fatal(err)
	}
	if r.ManifestCreated || r.LosersResolved != 1 || len(r.Errors) != 0 || len(r.ResolveErrors) != 0 {
		t.Fatalf("resolve merge: %+v", r)
	}
	// The location loser is empty and resolved; the document loser holds
	// the half object and stays.
	if !reflect.DeepEqual(*resolved, []string{L}) {
		t.Fatalf("resolved %v, want the location loser only", *resolved)
	}
	if r.Pending != 1 {
		t.Fatalf("pending %d: the document loser has a half object left", r.Pending)
	}
	c, _, _ := manifests(t, a, sid, "main")
	canon, _ := c.(string)
	if canon == "" {
		t.Fatal("no winner manifest after the merge")
	}
	p := props(t, a, sid, canon, "core", "textSearch", "loc")
	if p["loc"] != "main" || p["core"].(map[string]any)["text"] == nil || p["textSearch"].(map[string]any)["on"] != true {
		t.Fatalf("winner manifest %v", p)
	}
	if got := tombs(t, a, sid, canon, ids.tombstones); !reflect.DeepEqual(got, map[string][]float64{k: {7}}) {
		t.Fatalf("winner tombstones %v", got)
	}
	if st, _, _ := objectState(a.ctx, sp, ld["id"].(string)); st != "deleted" {
		t.Fatalf("the moved loser document is %s", st)
	}
	if st, _, _ := objectState(a.ctx, sp, lm); st != "deleted" {
		t.Fatalf("the folded loser manifest is %s", st)
	}
	moved, err := typedObjects(a.ctx, sp, ids.doc, nil)
	if err != nil || len(moved) != 1 {
		t.Fatalf("winner documents %v %v", moved, err)
	}
	mp := props(t, a, sid, moved[0], "doc", "vecs")
	if mp["doc"] != `{"fmt":1,"key":"k1","rev":5}` || mp["vecs"].(map[string]any)["h1"] == nil {
		t.Fatalf("moved document %v", mp)
	}

	// The doc arrives on the half object: the next merge moves it and
	// resolves the document loser; nothing is copied twice into a new
	// manifest.
	if _, err := patch(a, sid, map[string]any{"id": half["id"].(string)}, []any{map[string]any{"xkey": "doc", "value": `{"fmt":1,"key":"k2","rev":6}`}}); err != nil {
		t.Fatal(err)
	}
	// Without resolve the emptied document loser waits for the gate.
	r, err = a.ragMerge(sid, "")
	if err != nil {
		t.Fatal(err)
	}
	if r.DocumentsMoved != 1 || r.Pending != 0 || r.LosersResolved != 0 || r.AwaitingResolve != 1 || len(*resolved) != 1 {
		t.Fatalf("second merge: %+v, resolved %v", r, *resolved)
	}
	r, err = a.ragMerge(sid, `{"resolve":true}`)
	if err != nil {
		t.Fatal(err)
	}
	if r.ManifestCreated || r.DocumentsMoved != 0 || r.Pending != 0 || len(r.Errors) != 0 || r.LosersResolved != 1 {
		t.Fatalf("resolve after the move: %+v", r)
	}
	if !reflect.DeepEqual(*resolved, []string{L, D}) {
		t.Fatalf("resolved %v, want both losers", *resolved)
	}
	// Nothing left: the next merge does nothing.
	if r, err = a.ragMerge(sid, `{"resolve":true}`); err != nil || r.DocumentsMoved != 0 || r.ManifestsCopied != 0 || r.LosersResolved != 0 || len(r.Errors) != 0 {
		t.Fatalf("third merge: %+v %v", r, err)
	}
}

// A 0.1 location: the v1 bundle installed and its derived manifest for
// the index name present.
func TestV1Present(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "v1")
	sp := mustSpace(t, a, sid)
	b, _, err := sp.Bundles().Ensure(a.ctx, space.EnsureBundleRequest{Id: ragLocationBundleIdV1, DerivedRoot: true,
		XKey: "flutter_edge_ai.rag.location", Hidden: true,
		Properties: []space.PropertyDraft{{Name: "core", XKey: "core", Kind: space.PropertyKindObject}}})
	if err != nil {
		t.Fatal(err)
	}
	if _, _, v1 := manifests(t, a, sid, "main"); v1 {
		t.Fatal("v1 reported without a v1 manifest")
	}
	if _, err := sp.Objects().Derive(a.ctx, space.DeriveObjectOpts{Seed: []byte(manifestSeedV1Prefix + "main"), Type: b.RootId}); err != nil {
		t.Fatal(err)
	}
	if _, _, v1 := manifests(t, a, sid, "main"); !v1 {
		t.Fatal("a 0.1 location not reported")
	}
	if _, _, v1 := manifests(t, a, sid, "other"); v1 {
		t.Fatal("another index name reported as 0.1")
	}
}

// ------------------------------------------------------------ LAN fork

// A real fork: two devices of one account install the bundles while
// apart; once they meet, the registry has a loser, and a merge on one of
// them folds it: the loser's manifest and documents end up under the
// winner on both devices. The loser stays in the registry, and a remove B
// writes through its old manifest afterwards still reaches the winner.
func TestForkOverLAN(t *testing.T) {
	if testing.Short() {
		t.Skip("network")
	}
	m := newMnemonic(t)
	svc := fmt.Sprintf("_fea%x._tcp", rand.Int31())
	base := t.TempDir()
	cfgA := acctCfg{base: filepath.Join(base, "A"), mnemonic: m, nodeConf: deadNodeConf(t), service: svc, p2p: true, token: "A"}
	cfgB := acctCfg{base: filepath.Join(base, "B"), mnemonic: m, nodeConf: deadNodeConf(t), service: svc, p2p: true, token: "B"}
	A := openAt(t, cfgA)
	sid := mustCreateSpace(t, A, "fork")
	B, err := openAccount(acctOpts(t, cfgB))
	if err != nil {
		t.Fatal(err)
	}
	// Closed before the temp dir is removed, also when the test skips: on
	// Windows an open account's files keep the directory (a cleanup error
	// that turned a skip into a failure).
	t.Cleanup(func() { _ = B.closeNow() })
	requireLANPeer(t, A, B)
	waitResolved(t, B, sid)
	if err := B.closeNow(); err != nil {
		t.Fatal(err)
	}

	// Apart: A installs and writes; B, offline, installs and writes too.
	idsA := mustRagBundles(t, A, sid, true)
	mA := mkManifest(t, A, sid, idsA.loc, "main", leaf("core", "text", map[string]any{"fmt": 1}))
	if _, err := patch(A, sid, map[string]any{"create": map[string]any{"type": idsA.doc}}, []any{map[string]any{"xkey": "doc", "value": `{"fmt":1,"key":"a"}`}}); err != nil {
		t.Fatal(err)
	}
	off := cfgB
	off.p2p = false
	B, err = openAccount(acctOpts(t, off))
	if err != nil {
		t.Fatal(err)
	}
	bOff := B
	t.Cleanup(func() { _ = bOff.closeNow() })
	waitResolved(t, B, sid)
	// B's own gate is taken as passed (offline, its index cannot converge;
	// a device whose index converged before A's install reached it is the
	// case this stands for).
	origWait := waitIndexSyncedHook
	waitIndexSyncedHook = func(context.Context, space.Space) error { return nil }
	idsB := mustRagBundles(t, B, sid, true)
	waitIndexSyncedHook = origWait
	if idsB.loc == idsA.loc {
		t.Fatal("B adopted A's install while apart: no fork to test")
	}
	mB := mkManifest(t, B, sid, idsB.loc, "main", leaf("fields", "b-string", map[string]any{"fmt": 1}))
	k := strings.Repeat("d", 64)
	if err := B.recordsModify(sid, mB, idsB.tombstones, `[{"id":"`+k+`","set":{"key":"gone"},"addToSet":{"revs":9}}]`); err != nil {
		t.Fatal(err)
	}
	if _, err := patch(B, sid, map[string]any{"create": map[string]any{"type": idsB.doc}}, []any{map[string]any{"xkey": "doc", "value": `{"fmt":1,"key":"b"}`}}); err != nil {
		t.Fatal(err)
	}
	if err := B.closeNow(); err != nil {
		t.Fatal(err)
	}
	B = openAt(t, cfgB)
	requireLANPeer(t, A, B)

	// They meet: both registries name one winner and one loser.
	var winner, loser, docLoser string
	deadline := time.Now().Add(3 * time.Minute)
	for {
		syncBoth(t, A, B, sid)
		ra, _ := A.ragBundles(sid, false)
		rb, _ := B.ragBundles(sid, false)
		if ra != nil && rb != nil {
			la, lb := ra["location"].(installedBundle), rb["location"].(installedBundle)
			da := ra["document"].(installedBundle)
			if la.Installed && lb.Installed && len(la.Losers) == 1 && len(lb.Losers) == 1 && la.Winner.RootId == lb.Winner.RootId && len(da.Losers) == 1 {
				winner, loser, docLoser = la.Winner.RootId, la.Losers[0].RootId, da.Losers[0].RootId
				break
			}
		}
		if time.Now().After(deadline) {
			t.Fatalf("the registries never showed the fork: A %v B %v", ra, rb)
		}
		time.Sleep(500 * time.Millisecond)
	}
	t.Logf("fork: winner %s loser %s", winner, loser)

	// Merge on the device that holds the loser's objects too, until done.
	deadline = time.Now().Add(3 * time.Minute)
	for {
		syncBoth(t, A, B, sid)
		// Both devices synced just before: the gate a caller runs.
		r, err := A.ragMerge(sid, `{"resolve":true}`)
		if err != nil {
			t.Fatal(err)
		}
		t.Logf("merge on A: %+v", r)
		if len(r.Errors) != 0 {
			t.Fatalf("merge errors: %v", r.Errors)
		}
		if r.DocumentsMoved+r.Pending == 0 && countType(t, A, sid, docLoser) == 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("the loser was never folded: %+v", r)
		}
		time.Sleep(time.Second)
	}

	// Both devices: one canonical manifest under the winner with both
	// leaves and B's tombstone; both documents under the winner type.
	for name, x := range map[string]*account{"A": A, "B": B} {
		deadline := time.Now().Add(3 * time.Minute)
		for {
			syncBoth(t, A, B, sid)
			ok := func() bool {
				ids := idsOf(t, mustRB(t, x, sid))
				c, _, _ := manifests(t, x, sid, "main")
				canon, _ := c.(string)
				if canon == "" {
					return false
				}
				p := props(t, x, sid, canon, "core", "fields")
				core, _ := p["core"].(map[string]any)
				fields, _ := p["fields"].(map[string]any)
				if core["text"] == nil || fields["b-string"] == nil {
					return false
				}
				if !reflect.DeepEqual(tombs(t, x, sid, canon, ids.tombstones), map[string][]float64{k: {9}}) {
					return false
				}
				docs, _ := typedObjects(x.ctx, mustSpace(t, x, sid), ids.doc, nil)
				return len(docs) == 2
			}()

			if ok {
				break
			}
			if time.Now().After(deadline) {
				t.Fatalf("device %s never converged on the merge (manifest A %s, B %s)", name, mA, mB)
			}
			time.Sleep(time.Second)
		}
	}

	// The merge resolved both losers: neither registry names one any more.
	for name, x := range map[string]*account{"A": A, "B": B} {
		deadline := time.Now().Add(3 * time.Minute)
		for {
			syncBoth(t, A, B, sid)
			r := mustRB(t, x, sid)
			if len(r["location"].(installedBundle).Losers) == 0 && len(r["document"].(installedBundle).Losers) == 0 {
				break
			}
			if time.Now().After(deadline) {
				t.Fatalf("device %s still lists losers (location loser %s, document loser %s): %+v", name, loser, docLoser, r)
			}
			time.Sleep(time.Second)
		}
	}
	_ = winner
}

func mustRB(t *testing.T, a *account, sid string) map[string]any {
	t.Helper()
	r, err := a.ragBundles(sid, false)
	if err != nil {
		t.Fatal(err)
	}
	return r
}

func waitResolved(t *testing.T, a *account, sid string) {
	t.Helper()
	t0 := time.Now()
	for {
		known, _ := a.knows(sid)
		if known {
			break
		}
		h := a.startOp(func(ctx context.Context) (any, error) { return a.spaceListSync(ctx, 5*time.Second) })
		waitOpDone(t, h, 10*time.Second)
		if time.Since(t0) > 3*time.Minute {
			t.Fatal("never learned the space")
		}
	}
	h := a.startOp(func(ctx context.Context) (any, error) { return a.resolve(ctx, sid) })
	if _, err := waitOpDone(t, h, 4*time.Minute); err != nil {
		t.Fatalf("resolve: %v", err)
	}
}

func syncBoth(t *testing.T, a, b *account, sid string) {
	t.Helper()
	for _, x := range []*account{a, b} {
		sp, err := x.space(sid)
		if err != nil {
			t.Fatal(err)
		}
		h := x.startOp(func(ctx context.Context) (any, error) { return x.syncHeads(ctx, sp, 5*time.Second) })
		waitOpDone(t, h, 10*time.Second)
	}
}

// A v2 bundle some other build installed on a derived root is refused:
// this build installs on created roots only, and a derived root can never
// be deleted.
func TestRagBundlesDerivedRootRefused(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "derived")
	sp, err := a.space(sid)
	if err != nil {
		t.Fatal(err)
	}
	req := ragLocationBundle()
	req.DerivedRoot = true
	if _, _, err := sp.Bundles().Ensure(a.ctx, req); err != nil {
		t.Fatalf("ensure on a derived root: %v", err)
	}
	_, err = a.ragBundles(sid, false)
	if codeOf(err) != codeRefused {
		t.Fatalf("rag_bundles on a derived install: %v, want REFUSED", err)
	}
}

// One rag_merge call does at most maxMoves moves and says more; repeated,
// it finishes, and the end of the pass resolves the emptied losers. A
// merge after that has nothing to do and writes nothing.
func TestRagMergeBounded(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "bounded")
	ids := mustRagBundles(t, a, sid, true)
	sp := mustSpace(t, a, sid)
	lreq := ragLocationBundle()
	lreq.Id, lreq.XKey = "test.loser.location", "test.loser.location"
	dreq := ragDocumentBundle()
	dreq.Id, dreq.XKey = "test.loser.document", "test.loser.document"
	lb, _, err := sp.Bundles().Ensure(a.ctx, lreq)
	if err != nil {
		t.Fatal(err)
	}
	db, _, err := sp.Bundles().Ensure(a.ctx, dreq)
	if err != nil {
		t.Fatal(err)
	}
	L, D := lb.RootId, db.RootId
	testExtraLosers[ragLocationBundleId] = []string{L}
	testExtraLosers[ragDocumentBundleId] = []string{D}
	t.Cleanup(func() {
		delete(testExtraLosers, ragLocationBundleId)
		delete(testExtraLosers, ragDocumentBundleId)
	})
	resolved := fakeResolve(t)
	mkManifest(t, a, sid, ids.loc, "main", leaf("core", "text", map[string]any{"fmt": 1}))
	mkManifest(t, a, sid, L, "main", leaf("textSearch", "on", true))
	for i := 0; i < 5; i++ {
		if _, err := patch(a, sid, map[string]any{"create": map[string]any{"type": D}},
			[]any{map[string]any{"xkey": "doc", "value": fmt.Sprintf(`{"fmt":1,"key":"k%d","rev":5}`, i)}}); err != nil {
			t.Fatal(err)
		}
	}
	moved, calls := 0, 0
	var next string
	for {
		r, err := a.ragMerge(sid, mergeReq(t, map[string]any{"maxMoves": 2, "after": next, "resolve": true}))
		if err != nil || len(r.Errors) != 0 {
			t.Fatalf("merge: %+v %v", r, err)
		}
		next = r.Next
		calls++
		moved += r.DocumentsMoved
		if r.DocumentsMoved > 2 {
			t.Fatalf("one call moved %d documents, maxMoves 2", r.DocumentsMoved)
		}
		if r.More {
			if r.LosersResolved != 0 {
				t.Fatalf("a call with more resolved losers: %+v", r)
			}
			continue
		}
		break
	}
	if moved != 5 || calls < 3 || len(*resolved) != 2 {
		t.Fatalf("moved %d in %d calls, resolved %v", moved, calls, *resolved)
	}
	head := func() any {
		r, err := a.changesSince(sid, 0, 1)
		if err != nil {
			t.Fatal(err)
		}
		return r["maxApplySeq"]
	}
	before := head()
	if r, err := a.ragMerge(sid, ""); err != nil || r.DocumentsMoved != 0 || r.ManifestsCopied != 0 || r.LosersResolved != 0 || head() != before {
		t.Fatalf("a merge after the fork is gone: %+v %v (head %v -> %v)", r, err, before, head())
	}
	if _, err := a.ragMerge(sid, `{"maxMoves":1001}`); codeOf(err) != codeInvalidArgument {
		t.Fatalf("maxMoves 1001: %v", err)
	}
	if _, err := a.ragMerge(sid, `{"mark":"x"}`); codeOf(err) != codeInvalidArgument {
		t.Fatalf("a request with the removed mark: %v", err)
	}
}

// moveDocument: a copy an interrupted merge left is reused (one winner
// copy, not two); a copy whose values did not land is deleted and the old
// document kept; an editor body moves with the document.
func TestRagMergeMoveDocument(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "move")
	ids := mustRagBundles(t, a, sid, true)
	sp := mustSpace(t, a, sid)
	dreq := ragDocumentBundle()
	dreq.Id, dreq.XKey = "test.loser.document", "test.loser.document"
	db, _, err := sp.Bundles().Ensure(a.ctx, dreq)
	if err != nil {
		t.Fatal(err)
	}
	D := db.RootId
	testExtraLosers[ragDocumentBundleId] = []string{D}
	t.Cleanup(func() { delete(testExtraLosers, ragDocumentBundleId) })
	keepLosers(t)
	mk := func(key string) string {
		r, err := patch(a, sid, map[string]any{"create": map[string]any{"type": D}},
			[]any{map[string]any{"xkey": "doc", "value": `{"fmt":1,"key":"` + key + `","rev":5,"content":"line one\nline two"}`}})
		if err != nil {
			t.Fatal(err)
		}
		return r["id"].(string)
	}
	winnerCopies := func(key string) []string {
		got, err := typedObjects(a.ctx, sp, ids.doc, map[string]any{ids.doc + "." + ids.docProp: `{"fmt":1,"key":"` + key + `","rev":5,"content":"line one\nline two"}`})
		if err != nil {
			t.Fatal(err)
		}
		return got
	}

	// Interrupted: the copy exists, the old one was not deleted.
	old := mk("a")
	if _, err := patch(a, sid, map[string]any{"create": map[string]any{"type": ids.doc}},
		[]any{map[string]any{"xkey": "doc", "value": `{"fmt":1,"key":"a","rev":5,"content":"line one\nline two"}`}}); err != nil {
		t.Fatal(err)
	}
	if r, err := a.ragMerge(sid, ""); err != nil || len(r.Errors) != 0 || r.DocumentsMoved != 1 {
		t.Fatalf("merge: %+v %v", r, err)
	}
	if c := winnerCopies("a"); len(c) != 1 {
		t.Fatalf("an interrupted move was copied again: %v", c)
	}
	if st, _, _ := objectState(a.ctx, sp, old); st != "deleted" {
		t.Fatalf("the old document is %s", st)
	}

	// The copy's values do not land: the copy goes, the old one stays.
	old = mk("b")
	orig := checkLandedHook
	checkLandedHook = func(context.Context, space.Space, string, string, []resolvedOp) error {
		return withCode(codeRefused, "injected")
	}
	r, err := a.ragMerge(sid, "")
	checkLandedHook = orig
	if err != nil || len(r.Errors) != 1 || r.DocumentsMoved != 0 {
		t.Fatalf("merge with a refused copy: %+v %v", r, err)
	}
	if c := winnerCopies("b"); len(c) != 0 {
		t.Fatalf("a refused copy was kept: %v", c)
	}
	if st, _, _ := objectState(a.ctx, sp, old); st != "ok" {
		t.Fatalf("the old document is %s after a refused copy", st)
	}

	// The body moves with it.
	if err := setBody(a.ctx, sp, old, "line one\nline two"); err != nil {
		t.Fatal(err)
	}
	// The body's copy fails: the copy goes (a bodiless copy would read as
	// another device's whose body has not arrived, pending forever), the
	// old one stays, and the next merge moves it with its body.
	origBody := copyBodyHook
	copyBodyHook = func(context.Context, space.Space, string, string, []byte) error {
		return withCode(codeRefused, "injected")
	}
	r, err = a.ragMerge(sid, "")
	copyBodyHook = origBody
	if err != nil || len(r.Errors) != 1 || r.DocumentsMoved != 0 {
		t.Fatalf("merge with a failed body copy: %+v %v", r, err)
	}
	if c := winnerCopies("b"); len(c) != 0 {
		t.Fatalf("a copy without its body was kept: %v", c)
	}
	if st, _, _ := objectState(a.ctx, sp, old); st != "ok" {
		t.Fatalf("the old document is %s after a failed body copy", st)
	}
	if r, err := a.ragMerge(sid, ""); err != nil || len(r.Errors) != 0 || r.DocumentsMoved != 1 {
		t.Fatalf("merge: %+v %v", r, err)
	}
	c := winnerCopies("b")
	if len(c) != 1 {
		t.Fatalf("winner copies %v", c)
	}
	if n, _ := sp.Query(c[0], editor.Dataset).Count(a.ctx); n != 2 {
		t.Fatalf("the moved document has %d body blocks, want 2", n)
	}
}

// The SDK's index gate before an install: a deadline is "not synced"
// (NOT_FOUND, retryable for the Dart side) and installs nothing; any other
// error is returned as it is, never swallowed.
func TestRagBundlesWaitIndexGate(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "gate")
	orig, origWait := waitIndexSyncedHook, waitIndexForEnsure
	t.Cleanup(func() { waitIndexSyncedHook, waitIndexForEnsure = orig, origWait })
	waitIndexForEnsure = 50 * time.Millisecond
	waitIndexSyncedHook = func(ctx context.Context, _ space.Space) error {
		<-ctx.Done()
		return ctx.Err()
	}
	_, err := a.ragBundles(sid, true)
	if codeOf(err) != codeNotFound || !strings.Contains(err.Error(), "have not synced") {
		t.Fatalf("a deadline: %v, want NOT_FOUND not synced", err)
	}
	waitIndexSyncedHook = func(context.Context, space.Space) error { return errors.New("injected") }
	_, err = a.ragBundles(sid, true)
	if err == nil || codeOf(err) == codeNotFound || !strings.Contains(err.Error(), "injected") {
		t.Fatalf("another error: %v, want it returned", err)
	}
	r, err := a.ragBundles(sid, false)
	if err != nil || r["location"].(installedBundle).Installed || r["document"].(installedBundle).Installed {
		t.Fatalf("installed despite the gate: %+v %v", r, err)
	}
}

// A document whose type's definitions are missing here (not synced yet,
// or one removed) still reads its doc: our bundles' property ids are a
// pure function of the root and the XKey. deleteLocation finds documents
// by it.
func TestObjectReadWithoutDefinitions(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "nodefs")
	ids := mustRagBundles(t, a, sid, true)
	sp := mustSpace(t, a, sid)
	r, err := patch(a, sid, map[string]any{"create": map[string]any{"type": ids.doc}},
		[]any{map[string]any{"xkey": "doc", "value": `{"fmt":1,"loc":"n","key":"k"}`}})
	if err != nil {
		t.Fatal(err)
	}
	if err := sp.Types().RemoveProperty(a.ctx, ids.doc, ids.docProp); err != nil {
		t.Fatal(err)
	}
	req, _ := json.Marshal(map[string]any{"type": ids.doc, "xkeys": []string{"doc"}})
	page, err := a.objectRead(sid, string(req))
	if err != nil {
		t.Fatal(err)
	}
	items := page["items"].([]map[string]any)
	if len(items) != 1 || items[0]["id"] != r["id"] || items[0]["props"].(map[string]any)["doc"] != `{"fmt":1,"loc":"n","key":"k"}` {
		t.Fatalf("type page without the doc definition: %v", items)
	}
}

// A manifest a merge creates under the winner is checked: one whose loc
// did not land is deleted again and the merge reports it.
func TestRagMergeCreatedManifestChecked(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "created")
	_ = mustRagBundles(t, a, sid, true)
	sp := mustSpace(t, a, sid)
	lreq := ragLocationBundle()
	lreq.Id, lreq.XKey = "test.loser.location", "test.loser.location"
	lb, _, err := sp.Bundles().Ensure(a.ctx, lreq)
	if err != nil {
		t.Fatal(err)
	}
	L := lb.RootId
	testExtraLosers[ragLocationBundleId] = []string{L}
	t.Cleanup(func() { delete(testExtraLosers, ragLocationBundleId) })
	fakeResolve(t)
	mkManifest(t, a, sid, L, "main", leaf("core", "text", map[string]any{"fmt": 1}))
	orig := checkLandedHook
	checkLandedHook = func(context.Context, space.Space, string, string, []resolvedOp) error {
		return withCode(codeRefused, "injected")
	}
	r, err := a.ragMerge(sid, "")
	checkLandedHook = orig
	if err != nil || r.ManifestCreated || len(r.Errors) != 1 || !strings.Contains(r.Errors[0].Message, "injected") || r.Errors[0].Loc != "main" {
		t.Fatalf("merge with a refused manifest: %+v %v", r, err)
	}
	if c, _, _ := manifests(t, a, sid, "main"); c != nil {
		t.Fatalf("a refused winner manifest was kept: %v", c)
	}
}

// A loser manifest with more tombstones than one records batch (200):
// all of them reach the canonical one.
func TestRagMergeManyTombstones(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "many")
	ids := mustRagBundles(t, a, sid, true)
	sp := mustSpace(t, a, sid)
	lreq := ragLocationBundle()
	lreq.Id, lreq.XKey = "test.loser.location", "test.loser.location"
	lb, _, err := sp.Bundles().Ensure(a.ctx, lreq)
	if err != nil {
		t.Fatal(err)
	}
	L := lb.RootId
	testExtraLosers[ragLocationBundleId] = []string{L}
	t.Cleanup(func() { delete(testExtraLosers, ragLocationBundleId) })
	fakeResolve(t)
	canon := mkManifest(t, a, sid, ids.loc, "main", leaf("core", "text", map[string]any{"fmt": 1}))
	lm := mkManifest(t, a, sid, L, "main")
	const n = 450
	var recs []string
	for i := 0; i < n; i++ {
		recs = append(recs, fmt.Sprintf(`{"id":"%064x","set":{"key":"k%d"},"addToSet":{"revs":%d}}`, i, i, i+1))
	}
	for i := 0; i < n; i += 150 {
		if err := a.recordsModify(sid, lm, tombCollection(L), "["+strings.Join(recs[i:i+150], ",")+"]"); err != nil {
			t.Fatal(err)
		}
	}
	if r, err := a.ragMerge(sid, ""); err != nil || len(r.Errors) != 0 || r.ManifestsCopied != 1 {
		t.Fatalf("merge: %+v %v", r, err)
	}
	got := tombs(t, a, sid, canon, ids.tombstones)
	if len(got) != n {
		t.Fatalf("%d of %d tombstones copied", len(got), n)
	}
	for i := 0; i < n; i++ {
		if r := got[fmt.Sprintf("%064x", i)]; len(r) != 1 || r[0] != float64(i+1) {
			t.Fatalf("tombstone %d: %v", i, r)
		}
	}
}

// More duplicate manifests than maxMoves: a pass resumes after its cursor
// and gets to the last one (counting copies that write nothing made each
// call stop at maxMoves on the first names, forever).
func TestRagMergeResumes(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "resume")
	ids := mustRagBundles(t, a, sid, true)
	sp := mustSpace(t, a, sid)
	lreq := ragLocationBundle()
	lreq.Id, lreq.XKey = "test.loser.location", "test.loser.location"
	lb, _, err := sp.Bundles().Ensure(a.ctx, lreq)
	if err != nil {
		t.Fatal(err)
	}
	L := lb.RootId
	testExtraLosers[ragLocationBundleId] = []string{L}
	t.Cleanup(func() { delete(testExtraLosers, ragLocationBundleId) })
	fakeResolve(t)
	canon := mkManifest(t, a, sid, ids.loc, "main", leaf("core", "text", map[string]any{"fmt": 1}))
	for i := 0; i < 3; i++ {
		mkManifest(t, a, sid, L, "main", leaf("fields", fmt.Sprintf("f%d-string", i), map[string]any{"fmt": 1}))
	}
	next, calls, copied := "", 0, 0
	for {
		r, err := a.ragMerge(sid, mergeReq(t, map[string]any{"maxMoves": 2, "after": next, "resolve": true}))
		if err != nil || len(r.Errors) != 0 {
			t.Fatalf("merge: %+v %v", r, err)
		}
		calls++
		copied += r.ManifestsCopied
		if !r.More {
			break
		}
		if r.Next == "" || r.Next == next {
			t.Fatalf("more without a new cursor: %+v", r)
		}
		next = r.Next
		if calls > 5 {
			t.Fatal("the merge never finished")
		}
	}
	if calls < 2 {
		t.Fatalf("one call merged 3 manifests with maxMoves 2")
	}
	if copied != 3 {
		t.Fatalf("%d copies in a pass over 3 manifests: a resumed call started over", copied)
	}
	f := props(t, a, sid, canon, "fields")["fields"].(map[string]any)
	for i := 0; i < 3; i++ {
		if f[fmt.Sprintf("f%d-string", i)] == nil {
			t.Fatalf("manifest %d was never copied: %v", i, f)
		}
	}
	// Copied and deleted already: a pass from the start has nothing to do.
	if r, err := a.ragMerge(sid, `{"maxMoves":2}`); err != nil || r.More || r.ManifestsCopied != 0 {
		t.Fatalf("a pass over copied manifests: %+v %v", r, err)
	}
	if _, err := a.ragMerge(sid, `{"after":"not a cursor"}`); codeOf(err) != codeInvalidArgument {
		t.Fatalf("a made-up cursor: %v", err)
	}
}

func mergeReq(t *testing.T, m map[string]any) string {
	t.Helper()
	b, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

// Loser manifests of one name under two loser roots: a resumed pass orders
// them by id across the roots, so the cursor never skips one.
func TestRagMergeResumesAcrossRoots(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "roots")
	ids := mustRagBundles(t, a, sid, true)
	sp := mustSpace(t, a, sid)
	var roots []string
	for _, n := range []string{"one", "two"} {
		req := ragLocationBundle()
		req.Id, req.XKey = "test.loser.location."+n, "test.loser.location."+n
		b, _, err := sp.Bundles().Ensure(a.ctx, req)
		if err != nil {
			t.Fatal(err)
		}
		roots = append(roots, b.RootId)
	}
	testExtraLosers[ragLocationBundleId] = roots
	t.Cleanup(func() { delete(testExtraLosers, ragLocationBundleId) })
	fakeResolve(t)
	canon := mkManifest(t, a, sid, ids.loc, "main", leaf("core", "text", map[string]any{"fmt": 1}))
	for i := 0; i < 8; i++ {
		mkManifest(t, a, sid, roots[i%2], "main", leaf("fields", fmt.Sprintf("f%d-string", i), map[string]any{"fmt": 1}))
	}
	next, copied := "", 0
	for calls := 0; ; calls++ {
		r, err := a.ragMerge(sid, mergeReq(t, map[string]any{"maxMoves": 1, "after": next}))
		if err != nil || len(r.Errors) != 0 {
			t.Fatalf("merge: %+v %v", r, err)
		}
		copied += r.ManifestsCopied
		if !r.More {
			break
		}
		next = r.Next
		if calls > 20 {
			t.Fatal("never finished")
		}
	}
	f := props(t, a, sid, canon, "fields")["fields"].(map[string]any)
	for i := 0; i < 8; i++ {
		if f[fmt.Sprintf("f%d-string", i)] == nil {
			t.Fatalf("manifest %d was skipped by the cursor: %v", i, f)
		}
	}
	if copied != 8 {
		t.Fatalf("%d copies for 8 manifests", copied)
	}
}

// A leaf two manifests hold in two formats is not a conflict: the higher
// fmt wins.
func TestRagMergeLeafFormats(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "fmt")
	ids := mustRagBundles(t, a, sid, true)
	m1 := mkManifest(t, a, sid, ids.loc, "main", leaf("profiles", "p1", map[string]any{"fmt": 1, "dim": 4}))
	m2 := mkManifest(t, a, sid, ids.loc, "main", leaf("profiles", "p1", map[string]any{"fmt": 2, "dim": 4}))
	canon := min(m1, m2)
	r, err := a.ragMerge(sid, "")
	if err != nil || len(r.Errors) != 0 {
		t.Fatalf("merge: %+v %v", r, err)
	}
	p := props(t, a, sid, canon, "profiles")["profiles"].(map[string]any)["p1"].(map[string]any)
	if toF(p["fmt"]) != 2 {
		t.Fatalf("the canonical leaf after the merge: %v, want fmt 2", p)
	}
}

// A winner copy another device made (same doc) is reused: it gets the
// vector leaves it lacks, and while the original has a body the copy's
// body has not arrived, the original stays (pending) so the copy never
// gets two.
func TestRagMergeReusedCopy(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "reuse")
	ids := mustRagBundles(t, a, sid, true)
	sp := mustSpace(t, a, sid)
	dreq := ragDocumentBundle()
	dreq.Id, dreq.XKey = "test.loser.document", "test.loser.document"
	db, _, err := sp.Bundles().Ensure(a.ctx, dreq)
	if err != nil {
		t.Fatal(err)
	}
	D := db.RootId
	testExtraLosers[ragDocumentBundleId] = []string{D}
	t.Cleanup(func() { delete(testExtraLosers, ragDocumentBundleId) })
	fakeResolve(t)
	const docv = `{"fmt":1,"loc":"n","key":"k","rev":5,"content":"one"}`
	old, err := patch(a, sid, map[string]any{"create": map[string]any{"type": D}},
		[]any{map[string]any{"xkey": "doc", "value": docv}, leaf("vecs", "h1", map[string]any{"dim": 2})})
	if err != nil {
		t.Fatal(err)
	}
	if err := setBody(a.ctx, sp, old["id"].(string), "one"); err != nil {
		t.Fatal(err)
	}
	copyR, err := patch(a, sid, map[string]any{"create": map[string]any{"type": ids.doc}},
		[]any{map[string]any{"xkey": "doc", "value": docv}})
	if err != nil {
		t.Fatal(err)
	}
	cid := copyR["id"].(string)
	r, err := a.ragMerge(sid, "")
	if err != nil || len(r.Errors) != 0 || r.DocumentsMoved != 0 || r.Pending != 1 {
		t.Fatalf("merge while the copy's body has not arrived: %+v %v", r, err)
	}
	if st, _, _ := objectState(a.ctx, sp, old["id"].(string)); st != "ok" {
		t.Fatalf("the original is %s before the copy's body arrived", st)
	}
	if p := props(t, a, sid, cid, "vecs")["vecs"].(map[string]any); p["h1"] == nil {
		t.Fatalf("the reused copy did not get the vector leaf: %v", p)
	}
	if n, _ := sp.Query(cid, editor.Dataset).Count(a.ctx); n != 0 {
		t.Fatalf("a body was written to the reused copy: %d blocks", n)
	}
	// The other device's body arrives: the original goes.
	if err := setBody(a.ctx, sp, cid, "one"); err != nil {
		t.Fatal(err)
	}
	if r, err := a.ragMerge(sid, ""); err != nil || r.DocumentsMoved != 1 || r.Pending != 0 {
		t.Fatalf("merge after the body arrived: %+v %v", r, err)
	}
	if c, _ := typedObjects(a.ctx, sp, ids.doc, nil); len(c) != 1 {
		t.Fatalf("winner copies %v", c)
	}
}

// A reused copy whose values do not check is an error; the original stays.
func TestRagMergeReusedCopyChecked(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "reusecheck")
	ids := mustRagBundles(t, a, sid, true)
	sp := mustSpace(t, a, sid)
	dreq := ragDocumentBundle()
	dreq.Id, dreq.XKey = "test.loser.document", "test.loser.document"
	db, _, err := sp.Bundles().Ensure(a.ctx, dreq)
	if err != nil {
		t.Fatal(err)
	}
	testExtraLosers[ragDocumentBundleId] = []string{db.RootId}
	t.Cleanup(func() { delete(testExtraLosers, ragDocumentBundleId) })
	fakeResolve(t)
	const docv = `{"fmt":1,"loc":"n","key":"k","rev":5}`
	old, err := patch(a, sid, map[string]any{"create": map[string]any{"type": db.RootId}}, []any{map[string]any{"xkey": "doc", "value": docv}})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := patch(a, sid, map[string]any{"create": map[string]any{"type": ids.doc}}, []any{map[string]any{"xkey": "doc", "value": docv}}); err != nil {
		t.Fatal(err)
	}
	orig := checkLandedHook
	checkLandedHook = func(context.Context, space.Space, string, string, []resolvedOp) error {
		return withCode(codeRefused, "injected")
	}
	r, err := a.ragMerge(sid, "")
	checkLandedHook = orig
	if err != nil || len(r.Errors) != 1 || r.DocumentsMoved != 0 {
		t.Fatalf("merge with a refused reused copy: %+v %v", r, err)
	}
	if st, _, _ := objectState(a.ctx, sp, old["id"].(string)); st != "ok" {
		t.Fatalf("the original is %s", st)
	}
}

// rag_manifests answers without the location bundle's definitions (a
// joining device that knows the install but not its definitions yet; here
// one definition removed, which a definitions check refuses).
func TestRagManifestsWithoutDefinitions(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "nodefs-m")
	ids := mustRagBundles(t, a, sid, true)
	m := mkManifest(t, a, sid, ids.loc, "main")
	sp := mustSpace(t, a, sid)
	if err := sp.Types().RemoveProperty(a.ctx, ids.loc, ids.core); err != nil {
		t.Fatal(err)
	}
	if _, err := a.ragBundles(sid, false); err == nil {
		t.Fatal("rag_bundles took a bundle with a definition missing")
	}
	c, _, v1 := manifests(t, a, sid, "main")
	if c != m || v1 {
		t.Fatalf("rag_manifests without the definitions: canonical %v v1 %v", c, v1)
	}
}

// Two loser document roots claimed in reverse lexical order: a pass the
// cursor resumes moves every document of both (the cursor compares roots
// as sorted, so the pass must walk them sorted).
func TestRagMergeResumesAcrossDocumentRoots(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "docroots")
	ids := mustRagBundles(t, a, sid, true)
	sp := mustSpace(t, a, sid)
	var roots []string
	for _, n := range []string{"one", "two"} {
		req := ragDocumentBundle()
		req.Id, req.XKey = "test.loser.document."+n, "test.loser.document."+n
		b, _, err := sp.Bundles().Ensure(a.ctx, req)
		if err != nil {
			t.Fatal(err)
		}
		roots = append(roots, b.RootId)
	}
	sort.Sort(sort.Reverse(sort.StringSlice(roots)))
	testExtraLosers[ragDocumentBundleId] = roots
	t.Cleanup(func() { delete(testExtraLosers, ragDocumentBundleId) })
	fakeResolve(t)
	for i := 0; i < 6; i++ {
		if _, err := patch(a, sid, map[string]any{"create": map[string]any{"type": roots[i%2]}},
			[]any{map[string]any{"xkey": "doc", "value": fmt.Sprintf(`{"fmt":1,"loc":"n","key":"k%d","rev":5}`, i)}}); err != nil {
			t.Fatal(err)
		}
	}
	next, moved := "", 0
	for calls := 0; ; calls++ {
		r, err := a.ragMerge(sid, mergeReq(t, map[string]any{"maxMoves": 1, "after": next}))
		if err != nil || len(r.Errors) != 0 {
			t.Fatalf("merge: %+v %v", r, err)
		}
		moved += r.DocumentsMoved
		if !r.More {
			break
		}
		next = r.Next
		if calls > 20 {
			t.Fatal("never finished")
		}
	}
	if moved != 6 {
		t.Fatalf("one resumed pass moved %d of 6 documents", moved)
	}
	if c, _ := typedObjects(a.ctx, sp, ids.doc, nil); len(c) != 6 {
		t.Fatalf("winner documents %d", len(c))
	}
}

// Leaves of one key in two formats: the higher fmt wins whatever the rest
// of the value. A loser manifest property that is not an object (here a
// test bundle declaring "fields" as a string) is CORRUPT.
func TestRagMergeFmtWinsAndCorrupt(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "fmt2")
	ids := mustRagBundles(t, a, sid, true)
	m1 := mkManifest(t, a, sid, ids.loc, "main", leaf("profiles", "p1", map[string]any{"fmt": 1, "dim": 4}))
	m2 := mkManifest(t, a, sid, ids.loc, "main", leaf("profiles", "p1", map[string]any{"fmt": 2, "dim": 8, "extra": true}))
	canon := min(m1, m2)
	if r, err := a.ragMerge(sid, ""); err != nil || len(r.Errors) != 0 {
		t.Fatalf("merge: %+v %v", r, err)
	}
	p := props(t, a, sid, canon, "profiles")["profiles"].(map[string]any)["p1"].(map[string]any)
	if toF(p["fmt"]) != 2 || toF(p["dim"]) != 8 {
		t.Fatalf("the canonical leaf after the merge: %v, want the fmt 2 value", p)
	}

	sp := mustSpace(t, a, sid)
	req := ragLocationBundle()
	req.Id, req.XKey = "test.loser.location.flat", "test.loser.location.flat"
	for i := range req.Properties {
		if req.Properties[i].XKey == "fields" {
			req.Properties[i].Kind = space.PropertyKindString
		}
	}
	b, _, err := sp.Bundles().Ensure(a.ctx, req)
	if err != nil {
		t.Fatal(err)
	}
	testExtraLosers[ragLocationBundleId] = []string{b.RootId}
	t.Cleanup(func() { delete(testExtraLosers, ragLocationBundleId) })
	fakeResolve(t)
	if _, err := patch(a, sid, map[string]any{"create": map[string]any{"type": b.RootId}},
		[]any{map[string]any{"xkey": "loc", "value": "main"}, map[string]any{"xkey": "fields", "value": "flat"}}); err != nil {
		t.Fatal(err)
	}
	r, err := a.ragMerge(sid, "")
	if err != nil || len(r.Errors) != 1 || r.Errors[0].Code != codeCorrupt || r.Errors[0].Loc != "main" {
		t.Fatalf("merge with a malformed loser manifest: %+v %v", r, err)
	}
}

// The write that fills a call's maxMoves is the creation of a winner
// manifest: the call still records a cursor, and the next one resumes
// there and copies the loser manifests into it.
func TestRagMergeCreationFillsThePage(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "createpage")
	ids := mustRagBundles(t, a, sid, true)
	sp := mustSpace(t, a, sid)
	lreq := ragLocationBundle()
	lreq.Id, lreq.XKey = "test.loser.location", "test.loser.location"
	lb, _, err := sp.Bundles().Ensure(a.ctx, lreq)
	if err != nil {
		t.Fatal(err)
	}
	L := lb.RootId
	testExtraLosers[ragLocationBundleId] = []string{L}
	t.Cleanup(func() { delete(testExtraLosers, ragLocationBundleId) })
	fakeResolve(t)
	for i := 0; i < 2; i++ {
		mkManifest(t, a, sid, L, "main", leaf("fields", fmt.Sprintf("f%d-string", i), map[string]any{"fmt": 1}))
	}
	r, err := a.ragMerge(sid, mergeReq(t, map[string]any{"maxMoves": 1}))
	if err != nil || !r.ManifestCreated || !r.More || r.Next == "" {
		t.Fatalf("the creating call: %+v %v", r, err)
	}
	next := r.Next
	for calls := 0; r.More; calls++ {
		if r, err = a.ragMerge(sid, mergeReq(t, map[string]any{"maxMoves": 1, "after": next})); err != nil || len(r.Errors) != 0 {
			t.Fatalf("merge: %+v %v", r, err)
		}
		if r.More && r.Next == next {
			t.Fatalf("more without a new cursor: %+v", r)
		}
		next = r.Next
		if calls > 10 {
			t.Fatal("never finished")
		}
	}
	c, _, _ := manifests(t, a, sid, "main")
	f := props(t, a, sid, c.(string), "fields")["fields"].(map[string]any)
	if f["f0-string"] == nil || f["f1-string"] == nil {
		t.Fatalf("the created manifest after the pass: %v", f)
	}
	_ = ids
}

// "The higher fmt wins" needs two well-formed leaves (objects with a
// numeric fmt >= 1): a malformed source leaf against a well-formed one is
// a conflict, and nothing is overwritten.
func TestRagMergeMalformedLeafIsAConflict(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "malformedleaf")
	ids := mustRagBundles(t, a, sid, true)
	good := map[string]any{"fmt": 1, "dim": 4}
	m1 := mkManifest(t, a, sid, ids.loc, "main", leaf("profiles", "p1", good))
	m2 := mkManifest(t, a, sid, ids.loc, "main", leaf("profiles", "p1", "not an object"))
	canon := min(m1, m2)
	before := props(t, a, sid, canon, "profiles")["profiles"].(map[string]any)["p1"]
	r, err := a.ragMerge(sid, "")
	if err != nil || len(r.Errors) != 1 || r.Errors[0].Code != codeConflict {
		t.Fatalf("merge with a malformed leaf: %+v %v", r, err)
	}
	after := props(t, a, sid, canon, "profiles")["profiles"].(map[string]any)["p1"]
	if !reflect.DeepEqual(before, after) {
		t.Fatalf("the canonical leaf changed: %v -> %v", before, after)
	}
}
