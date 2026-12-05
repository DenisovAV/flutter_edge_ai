package main

/*
#include "any_shim.h"
*/
import "C"

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"sort"
	"strings"

	"github.com/anyproto/any-store/v2/anyenc"
	"github.com/anyproto/any-sync-sdk/space"

	editor "anyshim/third_party/any_editor"
)

// A location's manifest is a CREATED object of the location type whose
// `loc` property is the index name (0.1 derived it from a seed; derived
// objects can never be deleted). Two devices that publish the first
// manifest at once make two objects: the canonical one is the smallest
// id among the winner-typed manifests of the index name, and rag_merge
// copies every other one into it (leaves and tombstones only ever grow,
// so a copy is idempotent and a late copy loses nothing). Readers read
// the canonical manifest; writers write to it.

// The object-kind manifest properties whose leaves a merge copies.
var manifestLeafXKeys = []string{"core", "fields", "profiles", "textSearch"}

type manifestRef struct {
	Id   string `json:"id"`
	Root string `json:"root"`
}

// typedObjects lists the ids of the objects of type root whose filter
// matches, sorted.
func typedObjects(ctx context.Context, sp space.Space, root string, extra map[string]any) ([]string, error) {
	f := map[string]any{"any.type": root}
	for k, v := range extra {
		f[k] = v
	}
	rows, err := sp.QueryObjects().Filter(f).Sort("id").All(ctx)
	if err != nil {
		return nil, err
	}
	out := make([]string, 0, len(rows))
	for _, r := range rows {
		out = append(out, string(r.GetStringBytes("id")))
	}
	return out, nil
}

// locManifests lists the manifests of indexName under every claimed
// location root: the winner's first.
func locManifests(ctx context.Context, sp space.Space, loc installedBundle, indexName string) (winner, others []manifestRef, err error) {
	if !loc.Installed {
		return nil, nil, nil
	}
	w := loc.Winner.RootId
	roots := []string{w}
	for _, r := range loc.Roots {
		if r != w {
			roots = append(roots, r)
		}
	}
	for _, r := range roots {
		ids, err := typedObjects(ctx, sp, r, map[string]any{r + "." + bundlePropId(r, "loc"): indexName})
		if err != nil {
			return nil, nil, err
		}
		for _, id := range ids {
			if r == w {
				winner = append(winner, manifestRef{id, r})
			} else {
				others = append(others, manifestRef{id, r})
			}
		}
	}
	return winner, others, nil
}

// v1Present reports whether indexName is a 0.1 location in this space:
// the v1 location bundle is installed and the manifest 0.1 derived for
// the index name is here. Best effort: a v1 manifest that has not synced
// here yet is not seen.
func v1Present(ctx context.Context, sp space.Space, spaceId, indexName string) (bool, error) {
	_, err := sp.Bundles().Get(ctx, ragLocationBundleIdV1)
	if errors.Is(err, space.ErrBundleUnknown) || errors.Is(err, space.ErrBundleRootNotSynced) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	id, err := deriveObjectId(spaceId, manifestSeedV1Prefix+indexName)
	if err != nil {
		return false, err
	}
	st, _, err := objectState(ctx, sp, id)
	if err != nil {
		return false, err
	}
	return st == "ok", nil
}

func (a *account) ragManifests(spaceId, indexName string) (map[string]any, error) {
	if indexName == "" {
		return nil, invalid("index name is empty")
	}
	sp, err := a.space(spaceId)
	if err != nil {
		return nil, err
	}
	// The registry's roots only, not the definitions: a bind asks this
	// first (the 0.1 check comes before any gate), when a joining device
	// may know the install but not have its definitions yet. The property
	// ids are computed, so the manifests are found either way.
	loc, err := ragBundleRoots(a.ctx, sp, ragLocationBundle(), true)
	if err != nil {
		return nil, err
	}
	w, o, err := locManifests(a.ctx, sp, loc, indexName)
	if err != nil {
		return nil, err
	}
	v1, err := v1Present(a.ctx, sp, spaceId, indexName)
	if err != nil {
		return nil, err
	}
	var canonical any
	if len(w) > 0 {
		canonical = w[0].Id
	}
	all := append(append([]manifestRef{}, w...), o...)
	if all == nil {
		all = []manifestRef{}
	}
	return map[string]any{"canonical": canonical, "manifests": all, "v1Present": v1}, nil
}

// ------------------------------------------------------------------ merge

// mergeResult counts what one rag_merge did.
type mergeResult struct {
	ManifestsCopied int  `json:"manifestsCopied"`
	ManifestCreated bool `json:"manifestCreated"`
	DocumentsMoved  int  `json:"documentsMoved"`
	// Loser-typed documents whose doc has not arrived here yet: a later
	// merge moves them.
	Pending int          `json:"pending"`
	Errors  []mergeError `json:"errors"`
	// More: maxMoves was reached; call again. Unchanged: the space holds
	// what it held when Mark was returned, so nothing was done. Mark is
	// that fingerprint, "" while more is true.
	More      bool   `json:"more"`
	Unchanged bool   `json:"unchanged"`
	Mark      string `json:"mark"`
	// Next: with more, where the next call resumes (its after).
	Next string `json:"next,omitempty"`
}

// mergeError is one object a merge could not fold: its status code (as
// any_shim.h), the index name it is about when known, the text.
// CONFLICT (two values of one manifest leaf) and CORRUPT (a manifest
// property that is not an object) do not go away by retrying.
type mergeError struct {
	Code    int    `json:"code"`
	Loc     string `json:"loc,omitempty"`
	Message string `json:"message"`
}

// mergeRequest bounds one rag_merge call.
type mergeRequest struct {
	// Documents moved plus manifests copied before the call stops with
	// more: true. Default 50, at most 1000.
	MaxMoves int `json:"maxMoves"`
	// The mark the last call returned: equal to now means nothing to do.
	Mark string `json:"mark"`
	// The next the last call returned with more: the pass resumes after it
	// instead of starting again from the first index name.
	After string `json:"after"`
}

// mergeMidPassHook runs between the manifests and the documents of a
// merge; tests write there.
var mergeMidPassHook func()

// mergeKey orders a merge pass: the manifests by index name and id, then
// the loser documents by root and id. A cursor is the key of the last
// item a call finished, sent as a JSON array and compared as a tuple (an
// index name may hold any character).
type mergeKey [3]string

func (k mergeKey) after(c mergeKey) bool {
	for i := range k {
		if k[i] != c[i] {
			return k[i] > c[i]
		}
	}
	return false
}

func (k mergeKey) String() string {
	b, _ := json.Marshal([]string{k[0], k[1], k[2]})
	return string(b)
}

func parseMergeKey(s string) (mergeKey, error) {
	var a []string
	if err := json.Unmarshal([]byte(s), &a); err != nil || len(a) != 3 {
		return mergeKey{}, invalid("after %q is not a cursor rag_merge returned", s)
	}
	return mergeKey{a[0], a[1], a[2]}, nil
}

const (
	defaultMergeMoves = 50
	maxMergeMoves     = 1000
)

// mergeMark fingerprints what a merge reads: the winners, every
// loser-typed document, and every manifest that is not its name's
// canonical one with its tombstones. A merge with the same mark has
// nothing new to do. Writes to the canonical manifests and to
// winner-typed documents do not change it.
func mergeMark(ctx context.Context, sp space.Space, loc, doc installedBundle) (string, error) {
	h := sha256.New()
	w := func(parts ...string) {
		for _, p := range parts {
			h.Write([]byte(p))
			h.Write([]byte{0})
		}
		h.Write([]byte{1})
	}
	if doc.Installed {
		w("doc", doc.Winner.RootId)
		roots := append([]string{}, doc.Roots...)
		sort.Strings(roots)
		for _, r := range roots {
			if r == doc.Winner.RootId {
				continue
			}
			rows, err := sp.QueryObjects().Filter(map[string]any{"any.type": r}).Sort("id").All(ctx)
			if err != nil {
				return "", err
			}
			for _, row := range rows {
				w("d", r, row.String())
			}
		}
	}
	if loc.Installed {
		w("loc", loc.Winner.RootId)
		byName, names, err := allManifests(ctx, sp, loc)
		if err != nil {
			return "", err
		}
		for _, name := range names {
			ms := byName[name]
			if len(ms) == 1 && ms[0].Root == loc.Winner.RootId {
				continue
			}
			w("n", name)
			for i, m := range ms {
				if i == 0 && m.Root == loc.Winner.RootId {
					w("c", m.Id)
					continue
				}
				row, err := sp.Objects().Get(ctx, m.Id)
				if err != nil {
					return "", err
				}
				recs, err := sp.Query(m.Id, tombCollection(m.Root)).Sort("-_applySeq").Limit(1).All(ctx)
				if err != nil {
					return "", err
				}
				n, err := sp.Query(m.Id, tombCollection(m.Root)).Count(ctx)
				if err != nil {
					return "", err
				}
				top := ""
				if len(recs) > 0 {
					top = recs[0].String()
				}
				w("m", m.Id, row.String(), top, fmt.Sprint(n))
			}
		}
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// copyManifest copies src's leaves and tombstones into dst. Leaves dst
// already has are left alone (a leaf is written once by design); every
// tombstone rev is added ($addToSet).
func copyManifest(ctx context.Context, sp space.Space, src manifestRef, dst manifestRef) (wrote bool, err error) {
	row, err := sp.Objects().Get(ctx, src.Id)
	if err != nil {
		return wrote, err
	}
	drow, err := sp.Objects().Get(ctx, dst.Id)
	if err != nil {
		return wrote, err
	}
	var ops []space.Op
	// Leaves both have with other values (a leaf is written once by
	// design, so two values are a conflict every reader must see) and
	// properties that are not objects: reported after the copy of the rest.
	var problems []string
	malformed := false
	for _, x := range manifestLeafXKeys {
		sv := row.Get(src.Root, bundlePropId(src.Root, x))
		if sv == nil {
			continue
		}
		if sv.Type() != anyenc.TypeObject {
			problems = append(problems, fmt.Sprintf("property %s of %s is not an object", x, src.Id))
			malformed = true
			continue
		}
		obj, _ := sv.Object()
		var leaves []string
		obj.Visit(func(k []byte, _ *anyenc.Value) { leaves = append(leaves, string(k)) })
		sort.Strings(leaves)
		dp := bundlePropId(dst.Root, x)
		for _, l := range leaves {
			if have := drow.Get(dst.Root, dp, l); have != nil {
				hv, sv := goValue(have), goValue(obj.Get(l))
				switch {
				case reflect.DeepEqual(hv, sv):
				case leafFmt(sv) >= 1 && leafFmt(hv) >= 1 && leafFmt(sv) != leafFmt(hv):
					// The leaf in another format: the higher fmt wins,
					// whatever else differs (a newer format may change it).
					if leafFmt(sv) > leafFmt(hv) {
						ops = append(ops, space.Op{Type: space.OpSet, Path: dst.Root + "." + dp + "." + l, Value: sv})
					}
				default:
					problems = append(problems, fmt.Sprintf("leaf %s.%s differs between %s and %s", x, l, src.Id, dst.Id))
				}
				continue
			}
			ops = append(ops, space.Op{Type: space.OpSet, Path: dst.Root + "." + dp + "." + l, Value: goValue(obj.Get(l))})
		}
	}
	if len(ops) > 0 {
		r, err := sp.Modify(ctx, space.ModifyBatch{ObjectId: dst.Id, Dataset: objectsDataset,
			Records: []space.RecordModify{{Id: dst.Id, Upsert: true, Ops: ops}}})
		if err != nil {
			return wrote, writeErr(err)
		}
		if err := rejectionsErr(r.Rejections); err != nil {
			return wrote, err
		}
		wrote = true
	}
	recs, err := sp.Query(src.Id, tombCollection(src.Root)).Sort("id").All(ctx)
	if err != nil {
		return wrote, err
	}
	// What dst already has: only the rest is written, so a merge with
	// nothing new writes nothing (a change would wake every peer's
	// follower, whose pull merges again).
	have, err := sp.Query(dst.Id, tombCollection(dst.Root)).All(ctx)
	if err != nil {
		return wrote, err
	}
	haveKey := map[string]bool{}
	haveRevs := map[string]map[string]bool{}
	for _, rec := range have {
		id := string(rec.GetStringBytes("id"))
		haveKey[id] = rec.Get("key") != nil
		haveRevs[id] = map[string]bool{}
		if rv := rec.Get("revs"); rv != nil && rv.Type() == anyenc.TypeArray {
			arr, _ := rv.Array()
			for _, v := range arr {
				haveRevs[id][v.String()] = true
			}
		}
	}
	var mods []space.RecordModify
	for _, rec := range recs {
		id := string(rec.GetStringBytes("id"))
		var rops []space.Op
		if k := rec.Get("key"); k != nil && !haveKey[id] {
			rops = append(rops, space.Op{Type: space.OpSet, Path: "key", Value: goValue(k)})
		}
		if rv := rec.Get("revs"); rv != nil && rv.Type() == anyenc.TypeArray {
			arr, _ := rv.Array()
			for _, v := range arr {
				if haveRevs[id][v.String()] {
					continue
				}
				rops = append(rops, space.Op{Type: space.OpAddToSet, Path: "revs", Value: goValue(v)})
			}
		}
		if id != "" && len(rops) > 0 {
			mods = append(mods, space.RecordModify{Id: id, Upsert: true, Ops: rops})
		}
	}
	for i := 0; i < len(mods); i += 200 {
		end := min(i+200, len(mods))
		r, err := sp.Modify(ctx, space.ModifyBatch{ObjectId: dst.Id, Dataset: tombCollection(dst.Root), Records: mods[i:end]})
		if err != nil {
			return wrote, writeErr(err)
		}
		if err := rejectionsErr(r.Rejections); err != nil {
			return wrote, err
		}
		wrote = true
	}
	if len(problems) > 0 {
		code := codeConflict
		if malformed {
			code = codeCorrupt
		}
		return wrote, withCode(code, "%s", strings.Join(problems, "; "))
	}
	return wrote, nil
}

// moveDocument re-creates a loser-typed document under the winner type
// (the same doc value and vector leaves, in one change), copies its
// editor body when it has one, and only then deletes the old object.
// Copy-on-write makes that safe: a document's content is never written
// into an existing object, so only a vector leaf written to the old object
// meanwhile can be lost, and vectors are re-derivable. Idempotent: a
// winner-typed copy an interrupted merge left (same doc value) is reused,
// not made twice. A copy whose values did not all land is deleted again
// and the old object kept. A document whose doc has not arrived yet is
// skipped (false).
func moveDocument(ctx context.Context, sp space.Space, id, from string, to bundleIds, winnerDocs func() (map[string]string, error)) (bool, error) {
	row, err := sp.Objects().Get(ctx, id)
	if err != nil {
		if st, _, gerr := objectState(ctx, sp, id); gerr == nil && st == "deleted" {
			return false, nil
		}
		return false, err
	}
	doc := row.GetStringBytes(from, bundlePropId(from, "doc"))
	if len(doc) == 0 {
		return false, nil
	}
	docProp, vecsProp := to.Properties["doc"], to.Properties["vecs"]
	srcVecs := row.Get(from, bundlePropId(from, "vecs"))
	var leafOps []resolvedOp
	if srcVecs != nil && srcVecs.Type() == anyenc.TypeObject {
		obj, _ := srcVecs.Object()
		obj.Visit(func(k []byte, _ *anyenc.Value) {
			leafOps = append(leafOps, resolvedOp{propId: vecsProp, leaf: string(k), xkey: "vecs"})
		})
	}
	ops := append([]resolvedOp{{propId: docProp, xkey: "doc"}}, leafOps...)
	wd, err := winnerDocs()
	if err != nil {
		return false, err
	}
	nid, reused := wd[string(doc)]
	if reused {
		// A copy an interrupted merge here, or another device's merge,
		// made: give it the vector leaves it lacks, then check it as a new
		// copy is checked.
		crow, err := sp.Objects().Get(ctx, nid)
		if err != nil {
			return false, err
		}
		var set []space.Op
		if srcVecs != nil && srcVecs.Type() == anyenc.TypeObject {
			obj, _ := srcVecs.Object()
			obj.Visit(func(k []byte, v *anyenc.Value) {
				if crow.Get(to.RootId, vecsProp, string(k)) == nil {
					set = append(set, space.Op{Type: space.OpSet, Path: to.RootId + "." + vecsProp + "." + string(k), Value: goValue(v)})
				}
			})
		}
		if len(set) > 0 {
			r, err := sp.Modify(ctx, space.ModifyBatch{ObjectId: nid, Dataset: objectsDataset,
				Records: []space.RecordModify{{Id: nid, Upsert: true, Ops: set}}})
			if err != nil {
				return false, writeErr(err)
			}
			if err := rejectionsErr(r.Rejections); err != nil {
				return false, err
			}
		}
		if err := checkLandedHook(ctx, sp, nid, to.RootId, ops); err != nil {
			return false, err
		}
		// A body the other device wrote to its copy may not have arrived:
		// writing one here would give the copy two. The original stays until
		// it has (pending).
		srcBody, err := sp.Query(id, editor.Dataset).Count(ctx)
		if err != nil {
			return false, err
		}
		if srcBody > 0 {
			n, err := sp.Query(nid, editor.Dataset).Count(ctx)
			if err != nil {
				return false, err
			}
			if n == 0 {
				return false, nil
			}
		}
	} else {
		vals := map[string]any{docProp: string(doc)}
		if srcVecs != nil && srcVecs.Type() == anyenc.TypeObject {
			vals[vecsProp] = goValue(srcVecs)
		}
		nid, err = sp.Objects().Create(ctx, space.CreateObjectOpts{Type: to.RootId,
			InitialProperties: map[string]map[string]any{to.RootId: vals}})
		if err != nil {
			return false, writeErr(err)
		}
		if err := checkLandedHook(ctx, sp, nid, to.RootId, ops); err != nil {
			if derr := sp.Objects().Delete(ctx, nid); derr != nil && !errors.Is(derr, space.ErrObjectDeleted) {
				return false, fmt.Errorf("%w; deleting the copy %s: %v", err, nid, derr)
			}
			return false, err
		}
		if err := copyBodyHook(ctx, sp, id, nid, doc); err != nil {
			// A copy left without its body would be taken for another
			// device's copy whose body has not arrived, and wait for it
			// forever: it goes, and the next merge copies again.
			err = fmt.Errorf("body of %s: %w", id, err)
			if derr := sp.Objects().Delete(ctx, nid); derr != nil && !errors.Is(derr, space.ErrObjectDeleted) {
				return false, fmt.Errorf("%w; deleting the copy %s: %v", err, nid, derr)
			}
			return false, err
		}
		wd[string(doc)] = nid
	}
	if err := sp.Objects().Delete(ctx, id); err != nil && !errors.Is(err, space.ErrObjectDeleted) {
		return false, writeErr(err)
	}
	return true, nil
}

// winnerDocIndex lists the winner-typed documents by doc value, once per
// merge call (not a query per moved document).
func winnerDocIndex(ctx context.Context, sp space.Space, to bundleIds) func() (map[string]string, error) {
	var m map[string]string
	return func() (map[string]string, error) {
		if m != nil {
			return m, nil
		}
		rows, err := sp.QueryObjects().Filter(map[string]any{"any.type": to.RootId}).Sort("id").All(ctx)
		if err != nil {
			return nil, err
		}
		m = map[string]string{}
		for _, r := range rows {
			d := string(r.GetStringBytes(to.RootId, to.Properties["doc"]))
			if _, ok := m[d]; d != "" && !ok {
				m[d] = string(r.GetStringBytes("id"))
			}
		}
		return m, nil
	}
}

// copyBodyHook is copyBody; a test replaces it to make the copy fail.
var copyBodyHook = copyBody

// copyBody gives dst the editor body src has, written from the doc's
// content as object_set_body writes it; nothing when src has none or dst
// already has one.
func copyBody(ctx context.Context, sp space.Space, src, dst string, doc []byte) error {
	n, err := sp.Query(src, editor.Dataset).Count(ctx)
	if err != nil || n == 0 {
		return err
	}
	if m, err := sp.Query(dst, editor.Dataset).Count(ctx); err != nil || m > 0 {
		return err
	}
	var d struct {
		Content *string `json:"content"`
	}
	if err := json.Unmarshal(doc, &d); err != nil || d.Content == nil {
		return nil // a doc without content (a newer format): no body to write
	}
	return setBody(ctx, sp, dst, *d.Content)
}

// allManifests groups every manifest under every claimed location root
// by its index name; within a name the winner-typed ones come first, by
// id.
func allManifests(ctx context.Context, sp space.Space, loc installedBundle) (map[string][]manifestRef, []string, error) {
	out := map[string][]manifestRef{}
	if !loc.Installed {
		return out, nil, nil
	}
	w := loc.Winner.RootId
	roots := []string{w}
	for _, r := range loc.Roots {
		if r != w {
			roots = append(roots, r)
		}
	}
	for _, r := range roots {
		rows, err := sp.QueryObjects().Filter(map[string]any{"any.type": r}).Sort("id").All(ctx)
		if err != nil {
			return nil, nil, err
		}
		for _, row := range rows {
			name := string(row.GetStringBytes(r, bundlePropId(r, "loc")))
			if name == "" {
				continue // a manifest whose first change has not arrived
			}
			out[name] = append(out[name], manifestRef{string(row.GetStringBytes("id")), r})
		}
	}
	names := make([]string, 0, len(out))
	for n := range out {
		names = append(names, n)
	}
	sort.Strings(names)
	return out, names, nil
}

// ragMerge folds what concurrent installs and publishes split, for the
// whole space: every manifest of an index name into that name's
// canonical one (created under the winner when only loser-typed ones
// exist) and every loser-typed document into the winner type.
// Idempotent. It never calls ResolveLoser: deleting a loser root purges
// its collections (the tombstones of its manifests among them) and parks
// every later write under it for good, so a device that has not seen the
// merge would lose its removes. Loser roots stay as definition objects
// and a later merge copies what was written under them meanwhile.
func (a *account) ragMerge(spaceId, reqJSON string) (mergeResult, error) {
	res := mergeResult{Errors: []mergeError{}}
	var req mergeRequest
	if reqJSON != "" {
		if err := decodeStrict(reqJSON, &req); err != nil {
			return res, err
		}
	}
	if req.MaxMoves < 0 || req.MaxMoves > maxMergeMoves {
		return res, invalid("maxMoves %d is outside 0..%d", req.MaxMoves, maxMergeMoves)
	}
	if req.MaxMoves == 0 {
		req.MaxMoves = defaultMergeMoves
	}
	sp, err := a.space(spaceId)
	if err != nil {
		return res, err
	}
	ctx := a.ctx
	loc, err := ragBundle(ctx, sp, ragLocationBundle(), false, true)
	if err != nil {
		return res, err
	}
	doc, err := ragBundle(ctx, sp, ragDocumentBundle(), false, false)
	if err != nil {
		return res, err
	}
	note := func(loc string, err error, format string, args ...any) {
		c := codeOf(err)
		if c == codeOK {
			c = codeInternal
		}
		res.Errors = append(res.Errors, mergeError{Code: c, Loc: loc, Message: fmt.Sprintf(format, args...) + ": " + err.Error()})
	}
	// The mark of the state this call starts from: what it returns, so a
	// write that lands while it runs is still new to the next call (a mark
	// taken at the end would cover it without it having been merged).
	startMark, err := mergeMark(ctx, sp, loc, doc)
	if err != nil {
		return res, err
	}
	if req.Mark != "" && startMark == req.Mark {
		res.Unchanged, res.Mark = true, startMark
		return res, nil
	}
	// Only writes count against maxMoves: copies that find nothing new
	// cost reads, not moves, so a call always gets past them (counting
	// them made a pass with more than maxMoves duplicates start over at
	// the first name forever).
	moves := 0
	full := func() bool {
		if moves >= req.MaxMoves {
			res.More = true
		}
		return res.More
	}
	var cursor mergeKey
	if req.After != "" {
		c, err := parseMergeKey(req.After)
		if err != nil {
			return res, err
		}
		cursor = c
	}
	done := func(key mergeKey) bool { return req.After != "" && !key.after(cursor) }

	// Manifests, per index name.
	if loc.Installed {
		byName, names, err := allManifests(ctx, sp, loc)
		if err != nil {
			return res, err
		}
		wr := loc.Winner
		for _, name := range names {
			if full() {
				break
			}
			ms := byName[name]
			if ms[0].Root != wr.RootId {
				moves++
				id, err := sp.Objects().Create(ctx, space.CreateObjectOpts{Type: wr.RootId,
					InitialProperties: map[string]map[string]any{wr.RootId: {wr.Properties["loc"]: name}}})
				if err != nil {
					note(name, writeErr(err), "manifest of %s", name)
					continue
				}
				if err := checkLandedHook(ctx, sp, id, wr.RootId, []resolvedOp{{propId: wr.Properties["loc"], xkey: "loc"}}); err != nil {
					if derr := sp.Objects().Delete(ctx, id); derr != nil && !errors.Is(derr, space.ErrObjectDeleted) {
						err = fmt.Errorf("%w; deleting it: %v", err, derr)
					}
					note(name, err, "manifest of %s", name)
					continue
				}
				res.ManifestCreated = true
				ms = append([]manifestRef{{id, wr.RootId}}, ms...)
				// The creation may be the write that fills the call: its
				// cursor sorts before every manifest of the name, so the next
				// call copies them all into what was created. When a name
				// gains its winner manifest mid-pass, this moves the cursor
				// back to that name on purpose; it is bounded, since a name is
				// created once (the next pass finds it winner-typed).
				res.Next = mergeKey{"m", name, ""}.String()
			}
			rest := append([]manifestRef{}, ms[1:]...)
			sort.Slice(rest, func(i, j int) bool { return rest[i].Id < rest[j].Id })
			for _, m := range rest {
				key := mergeKey{"m", name, m.Id}
				if done(key) {
					continue
				}
				if full() {
					break
				}
				wrote, err := copyManifest(ctx, sp, m, ms[0])
				if wrote {
					moves++
				}
				res.Next = key.String()
				if err != nil {
					note(name, err, "manifest %s", m.Id)
					continue
				}
				res.ManifestsCopied++
			}
		}
	}

	if mergeMidPassHook != nil {
		mergeMidPassHook()
	}

	// Documents under every claimed document root but the winner.
	if doc.Installed {
		winnerDocs := winnerDocIndex(ctx, sp, *doc.Winner)
		// Sorted: the cursor compares (root, id) as a tuple, so the pass
		// must walk the roots in that order or a resumed call skips one.
		docRoots := append([]string{}, doc.Roots...)
		sort.Strings(docRoots)
		for _, r := range docRoots {
			if r == doc.Winner.RootId {
				continue
			}
			ids, err := typedObjects(ctx, sp, r, nil)
			if err != nil {
				return res, err
			}
			for _, id := range ids {
				key := mergeKey{"n", r, id}
				if done(key) {
					continue
				}
				if full() {
					break
				}
				res.Next = key.String()
				moved, err := moveDocument(ctx, sp, id, r, *doc.Winner, winnerDocs)
				if err != nil {
					note(docLoc(ctx, sp, id, r), err, "document %s", id)
					continue
				}
				if moved {
					res.DocumentsMoved++
					moves++
				} else if st, _, _ := objectState(ctx, sp, id); st != "deleted" {
					res.Pending++ // its doc has not arrived: not yet
				}
			}
		}
	}

	if !res.More {
		res.Next = ""
	}
	// A mark certifies a whole pass from its start: never after errors (a
	// failed copy is retried by the next call), and never from a call that
	// resumed one (its start mark does not cover what earlier calls of the
	// pass read, nor their errors). The pass after a resumed one is whole.
	// Nor over a pending move: what it waits for (a copy's body, a doc)
	// may not change anything the mark reads.
	if !res.More && len(res.Errors) == 0 && res.Pending == 0 && req.After == "" {
		res.Mark = startMark
	}
	return res, nil
}

//export any_shim_rag_manifests
func any_shim_rag_manifests(h C.uint64_t, spaceID, indexName *C.char, outJSON, outErr **C.char) C.any_shim_status {
	return guard(outErr, func() error {
		return withAccount(h, func(a *account) error {
			r, err := a.ragManifests(goStr(spaceID), goStr(indexName))
			if err != nil {
				return err
			}
			return putJSON(outJSON, r)
		})
	})
}

//export any_shim_rag_merge
func any_shim_rag_merge(h C.uint64_t, spaceID, requestJSON *C.char, outJSON, outErr **C.char) C.any_shim_status {
	return guard(outErr, func() error {
		return withAccount(h, func(a *account) error {
			r, err := a.ragMerge(goStr(spaceID), goStr(requestJSON))
			if err != nil {
				return err
			}
			return putJSON(outJSON, r)
		})
	})
}

// leafFmt is a manifest leaf's fmt, 0 for a leaf that is not an object
// with a numeric one (malformed: never wins by format).
func leafFmt(v any) float64 {
	if m, ok := v.(map[string]any); ok {
		if f, ok := m["fmt"].(float64); ok {
			return f
		}
	}
	return 0
}

// docLoc is the index name a loser document belongs to, read from its doc,
// or "" when it cannot be read.
func docLoc(ctx context.Context, sp space.Space, id, root string) string {
	row, err := sp.Objects().Get(ctx, id)
	if err != nil {
		return ""
	}
	var d struct {
		Loc string `json:"loc"`
	}
	if json.Unmarshal(row.GetStringBytes(root, bundlePropId(root, "doc")), &d) != nil {
		return ""
	}
	return d.Loc
}

// ragBundleRoots is a bundle's install as the registry has it, with
// computed ids, without checking its definitions are here.
func ragBundleRoots(ctx context.Context, sp space.Space, req space.EnsureBundleRequest, withTombs bool) (installedBundle, error) {
	b, err := sp.Bundles().Get(ctx, req.Id)
	if errors.Is(err, space.ErrBundleUnknown) || errors.Is(err, space.ErrBundleRootNotSynced) {
		return installedBundle{Losers: []bundleIds{}, Roots: []string{}}, nil
	}
	if err != nil {
		return installedBundle{}, err
	}
	xkeys := make([]string, 0, len(req.Properties))
	for _, d := range req.Properties {
		xkeys = append(xkeys, d.XKey)
	}
	w := computedIds(b.RootId, xkeys, withTombs)
	out := installedBundle{Installed: true, Winner: &w, Losers: []bundleIds{}, Roots: append([]string{}, b.Roots...)}
	if len(out.Roots) == 0 {
		out.Roots = []string{b.RootId}
	}
	losers := append([]string{}, b.Losers...)
	sort.Strings(losers)
	for _, l := range losers {
		out.Losers = append(out.Losers, computedIds(l, xkeys, withTombs))
	}
	for _, r := range testExtraLosers[req.Id] {
		out.Roots = append(out.Roots, r)
		out.Losers = append(out.Losers, computedIds(r, xkeys, withTombs))
	}
	return out, nil
}
