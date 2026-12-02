package main

/*
#include "any_shim.h"
*/
import "C"

import (
	"context"
	"errors"
	"fmt"
	"sort"

	"github.com/anyproto/any-store/v2/anyenc"
	"github.com/anyproto/any-sync-sdk/space"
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
	loc, err := ragBundle(a.ctx, sp, ragLocationBundle(), false, true)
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
	ManifestsCopied int      `json:"manifestsCopied"`
	ManifestCreated bool     `json:"manifestCreated"`
	DocumentsMoved  int      `json:"documentsMoved"`
	Resolved        []string `json:"resolved"`
	Pending         []string `json:"pending"`
	Errors          []string `json:"errors"`
}

// resolveLoserHook is Bundles().ResolveLoser; tests replace it to merge
// from a root that is not a registry loser.
var resolveLoserHook = func(ctx context.Context, sp space.Space, bundleId, root string) error {
	return sp.Bundles().ResolveLoser(ctx, bundleId, root)
}

// copyManifest copies src's leaves and tombstones into dst. Leaves dst
// already has are left alone (a leaf is written once by design); every
// tombstone rev is added ($addToSet).
func copyManifest(ctx context.Context, sp space.Space, src manifestRef, dst manifestRef) error {
	row, err := sp.Objects().Get(ctx, src.Id)
	if err != nil {
		return err
	}
	drow, err := sp.Objects().Get(ctx, dst.Id)
	if err != nil {
		return err
	}
	var ops []space.Op
	for _, x := range manifestLeafXKeys {
		sv := row.Get(src.Root, bundlePropId(src.Root, x))
		if sv == nil || sv.Type() != anyenc.TypeObject {
			continue
		}
		obj, _ := sv.Object()
		var leaves []string
		obj.Visit(func(k []byte, _ *anyenc.Value) { leaves = append(leaves, string(k)) })
		sort.Strings(leaves)
		dp := bundlePropId(dst.Root, x)
		for _, l := range leaves {
			if drow.Get(dst.Root, dp, l) != nil {
				continue
			}
			ops = append(ops, space.Op{Type: space.OpSet, Path: dst.Root + "." + dp + "." + l, Value: goValue(obj.Get(l))})
		}
	}
	if len(ops) > 0 {
		r, err := sp.Modify(ctx, space.ModifyBatch{ObjectId: dst.Id, Dataset: objectsDataset,
			Records: []space.RecordModify{{Id: dst.Id, Upsert: true, Ops: ops}}})
		if err != nil {
			return writeErr(err)
		}
		if err := rejectionsErr(r.Rejections); err != nil {
			return err
		}
	}
	recs, err := sp.Query(src.Id, tombCollection(src.Root)).Sort("id").All(ctx)
	if err != nil {
		return err
	}
	// What dst already has: only the rest is written, so a merge with
	// nothing new writes nothing (a change would wake every peer's
	// follower, whose pull merges again).
	have, err := sp.Query(dst.Id, tombCollection(dst.Root)).All(ctx)
	if err != nil {
		return err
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
			return writeErr(err)
		}
		if err := rejectionsErr(r.Rejections); err != nil {
			return err
		}
	}
	return nil
}

// moveDocument re-creates a loser-typed document under the winner type
// (the same doc value and vector leaves, in one change) and deletes the
// old object. Copy-on-write makes that safe: a document's content is
// never written into an existing object, so only a vector leaf written
// to the old object meanwhile can be lost, and vectors are re-derivable.
// A document whose doc has not arrived yet is skipped (false).
func moveDocument(ctx context.Context, sp space.Space, id, from string, to bundleIds) (bool, error) {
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
	vals := map[string]any{to.Properties["doc"]: string(doc)}
	if v := row.Get(from, bundlePropId(from, "vecs")); v != nil && v.Type() == anyenc.TypeObject {
		vals[to.Properties["vecs"]] = goValue(v)
	}
	if _, err := sp.Objects().Create(ctx, space.CreateObjectOpts{Type: to.RootId,
		InitialProperties: map[string]map[string]any{to.RootId: vals}}); err != nil {
		return false, writeErr(err)
	}
	if err := sp.Objects().Delete(ctx, id); err != nil && !errors.Is(err, space.ErrObjectDeleted) {
		return true, writeErr(err)
	}
	return true, nil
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
// exist), every loser-typed document into the winner type, then
// ResolveLoser for each live loser this device holds nothing unmerged
// of. Idempotent; a device runs it on every pull while the registry has
// losers or a location has several manifests.
func (a *account) ragMerge(spaceId string) (mergeResult, error) {
	res := mergeResult{Resolved: []string{}, Pending: []string{}, Errors: []string{}}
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
	note := func(format string, args ...any) { res.Errors = append(res.Errors, fmt.Sprintf(format, args...)) }

	// Manifests, per index name.
	locFailed := false
	if loc.Installed {
		byName, names, err := allManifests(ctx, sp, loc)
		if err != nil {
			return res, err
		}
		wr := loc.Winner
		for _, name := range names {
			ms := byName[name]
			if ms[0].Root != wr.RootId {
				id, err := sp.Objects().Create(ctx, space.CreateObjectOpts{Type: wr.RootId,
					InitialProperties: map[string]map[string]any{wr.RootId: {wr.Properties["loc"]: name}}})
				if err != nil {
					note("manifest of %s: %v", name, writeErr(err))
					locFailed = true
					continue
				}
				res.ManifestCreated = true
				ms = append([]manifestRef{{id, wr.RootId}}, ms...)
			}
			for _, m := range ms[1:] {
				if err := copyManifest(ctx, sp, m, ms[0]); err != nil {
					note("manifest %s: %v", m.Id, err)
					locFailed = true
					continue
				}
				res.ManifestsCopied++
			}
		}
	}

	// Documents under every claimed document root but the winner.
	docLeft := map[string]bool{}
	if doc.Installed {
		for _, r := range doc.Roots {
			if r == doc.Winner.RootId {
				continue
			}
			ids, err := typedObjects(ctx, sp, r, nil)
			if err != nil {
				return res, err
			}
			for _, id := range ids {
				moved, err := moveDocument(ctx, sp, id, r, *doc.Winner)
				if err != nil {
					note("document %s: %v", id, err)
					docLeft[r] = true
					continue
				}
				if moved {
					res.DocumentsMoved++
				} else if st, _, _ := objectState(ctx, sp, id); st != "deleted" {
					docLeft[r] = true // its doc has not arrived: not yet
				}
			}
		}
	}

	resolve := func(bundleId string, b installedBundle, left func(root string) bool) {
		if !b.Installed {
			return
		}
		for _, l := range b.Losers {
			if left(l.RootId) {
				res.Pending = append(res.Pending, l.RootId)
				continue
			}
			err := resolveLoserHook(ctx, sp, bundleId, l.RootId)
			switch {
			case err == nil:
				res.Resolved = append(res.Resolved, l.RootId)
			case errors.Is(err, space.ErrLoserNotSynced):
				res.Pending = append(res.Pending, l.RootId)
			default:
				note("resolve %s: %v", l.RootId, err)
			}
		}
	}
	// A location loser's manifests stay (writes made on a device that has
	// not seen the merge yet still land in them, and the next merge copies
	// them); only its definition root goes.
	resolve(ragLocationBundleId, loc, func(string) bool { return locFailed })
	resolve(ragDocumentBundleId, doc, func(root string) bool { return docLeft[root] })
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
func any_shim_rag_merge(h C.uint64_t, spaceID *C.char, outJSON, outErr **C.char) C.any_shim_status {
	return guard(outErr, func() error {
		return withAccount(h, func(a *account) error {
			r, err := a.ragMerge(goStr(spaceID))
			if err != nil {
				return err
			}
			return putJSON(outJSON, r)
		})
	})
}
