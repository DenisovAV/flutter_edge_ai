package main

/*
#include "any_shim.h"
*/
import "C"

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"sort"
	"time"

	"github.com/anyproto/any-sync-sdk/handler"
	"github.com/anyproto/any-sync-sdk/space"
	"github.com/mr-tron/base58/base58"
	"github.com/zeebo/xxh3"

	editor "anyshim/third_party/any_editor"
)

// The two RAG bundles, v2. Both are installed on CREATED roots (Ensure
// with a declaration and neither NewRoot nor DerivedRoot: the SDK mints
// the root), never on derived ones: a derived root can never be deleted
// and the SDK reserves it for content whose fork cannot be merged
// (any-sync-sdk space/bundles.go, EnsureBundleRequest.DerivedRoot). Two
// devices that install while apart fork into two roots; the registry
// picks the winner, rag_merge copies the loser's objects into it and then
// resolves the emptied loser (ResolveLoser, see ragMerge).
//
// The declarations are frozen from the first publish on: a change needs
// a new bundle id. TestRagBundleDeclarationsFrozen pins every field.
const (
	ragLocationBundleId = "flutter_edge_ai.rag.location/v2"
	ragDocumentBundleId = "flutter_edge_ai.rag.document/v2"

	// The 0.1 bundle a v1 location lives under; only read, to refuse it.
	ragLocationBundleIdV1 = "flutter_edge_ai.rag.location/v1"
	// The seed 0.1 derived a location's manifest from.
	manifestSeedV1Prefix = "flutter_edge_ai.rag/manifest/"

	tombstonesDatasetKey = "tombstones"
)

// The properties each bundle declares, by XKey, in declaration order.
var (
	locationXKeys = []string{"core", "fields", "profiles", "textSearch", "loc"}
	documentXKeys = []string{"doc", "vecs"}
)

func ragLocationBundle() space.EnsureBundleRequest {
	return space.EnsureBundleRequest{
		Id:     ragLocationBundleId,
		Name:   "RAG location",
		XKey:   "flutter_edge_ai.rag.location",
		Hidden: true,
		Properties: []space.PropertyDraft{
			// One leaf per modality: core.<text|image|audio> = {"fmt":1}.
			// Two leaves are a conflict every reader sees.
			{Name: "core", XKey: "core", Kind: space.PropertyKindObject},
			{Name: "fields", XKey: "fields", Kind: space.PropertyKindObject},
			{Name: "profiles", XKey: "profiles", Kind: space.PropertyKindObject},
			// Monotone: textSearch.on = true, never unset.
			{Name: "textSearch", XKey: "textSearch", Kind: space.PropertyKindObject},
			// The location's index name: a manifest is found by it, not
			// derived from it.
			{Name: "loc", XKey: "loc", Kind: space.PropertyKindString},
		},
		Parts: []space.PartDraft{{
			Key:    "tomb",
			Name:   "Tombstones",
			Hidden: true,
			Datasets: []space.DatasetDraft{{
				Key:    tombstonesDatasetKey,
				Module: space.RecordsModule,
				IdRule: space.IdUser,
				// sha256(key), or a reserved name such as "clear"
				// (readers ignore reserved ids they do not know).
				IdPattern: `[0-9a-f]{64}|[a-z][a-z0-9_]{0,31}`,
				IdMaxLen:  64,
				DeleteBy:  space.DeleteByNone,
				Fields: []space.DatasetFieldDraft{
					// Re-written by every remove of the key, so mutable.
					{Key: "key", Kind: space.PropertyKindString, Shape: handler.Leaf(handler.PropertyKindString), MutableBy: space.MutableByAnyone},
					// Written only with $addToSet: a commutative max.
					{Key: "revs", Kind: space.PropertyKindArray, Shape: revsShape(), MutableBy: space.MutableByAnyone},
				},
			}},
		}},
	}
}

// revsShape: an array of numbers.
func revsShape() *handler.FieldShape {
	s := handler.Leaf(handler.PropertyKindArray)
	s.Items = handler.Leaf(handler.PropertyKindNumber)
	return s
}

func ragDocumentBundle() space.EnsureBundleRequest {
	return space.EnsureBundleRequest{
		Id:     ragDocumentBundleId,
		Name:   "RAG document",
		XKey:   "flutter_edge_ai.rag.document",
		Hidden: true,
		Properties: []space.PropertyDraft{
			{Name: "doc", XKey: "doc", Kind: space.PropertyKindString},
			{Name: "vecs", XKey: "vecs", Kind: space.PropertyKindObject},
		},
		Parts: []space.PartDraft{{
			Key:  "body",
			Name: "Body",
			// The editor's canonical dataset, so object_set_body writes a
			// body `any` renders. Declared always; written only when the
			// app asks for display bodies.
			UI:       map[string]any{"type": "document"},
			Datasets: []space.DatasetDraft{{Module: editor.Module}},
		}},
	}
}

// bundlePropId is the id the SDK gives a property a bundle declares: a
// pure function of (root, XKey), any-sync-sdk v0.8.3
// internal/spaceimpl/bundles.go bundlePropertyId over
// internal/crdt/idderive.go DeriveRecordId. Computing it lets a device
// read the values of a losing root's objects after the root itself was
// deleted. TestBundlePropIdMatchesSDK holds it to the SDK.
func bundlePropId(rootId, xkey string) string {
	var buf [8]byte
	binary.BigEndian.PutUint64(buf[:], xxh3.HashString("bundle-property:"+rootId+":"+xkey))
	return base58.FastBase58Encoding(buf[:])
}

// tombCollection is the collection of a location root's tombstones
// dataset (a namespaced records dataset: `<typeId>_<key>`).
func tombCollection(rootId string) string { return rootId + "_" + tombstonesDatasetKey }

// bundleIds is what a caller needs of one install root.
type bundleIds struct {
	RootId     string            `json:"rootId"`
	Properties map[string]string `json:"properties"`
	Tombstones string            `json:"tombstones,omitempty"`
}

// computedIds are a root's ids without reading anything.
func computedIds(rootId string, xkeys []string, withTombs bool) bundleIds {
	out := bundleIds{RootId: rootId, Properties: map[string]string{}}
	for _, x := range xkeys {
		out.Properties[x] = bundlePropId(rootId, x)
	}
	if withTombs {
		out.Tombstones = tombCollection(rootId)
	}
	return out
}

// readBundleIds checks the winner's definitions are here and as declared:
// missing definitions are ANY_SHIM_ERR_NOT_SYNCED (not here yet); a
// definition of another kind, or one removed, is ANY_SHIM_ERR_REFUSED.
// The ids are the computed ones, which a live definition must carry.
func readBundleIds(ctx context.Context, sp space.Space, req space.EnsureBundleRequest, root string, withTombs bool) (bundleIds, error) {
	xkeys := make([]string, 0, len(req.Properties))
	for _, d := range req.Properties {
		xkeys = append(xkeys, d.XKey)
	}
	out := computedIds(root, xkeys, withTombs)
	// Absence is an empty list (the SDK's answer for a root it has no
	// definitions of yet); an error is a real failure and stays one.
	props, err := sp.Types().Properties(ctx, root)
	if err != nil {
		return out, fmt.Errorf("bundle %s: properties of %s: %w", req.Id, root, err)
	}
	if len(props) == 0 {
		return out, withCode(codeNotSynced, "bundle %s: the definitions of %s have not synced here", req.Id, root)
	}
	byId := map[string]space.PropertyDef{}
	for _, p := range props {
		byId[p.Id] = p
	}
	for _, d := range req.Properties {
		p, ok := byId[out.Properties[d.XKey]]
		if !ok {
			// A bundle's definitions arrive together: the SDK declares
			// every missing one in ONE change (any-sync-sdk v0.8.3
			// internal/spaceimpl/bundles.go declareProperties), so a
			// device never holds some without the others. Missing here
			// means removed (RemoveProperty). TestRagBundlesRemovedPropertyRefused.
			return out, withCode(codeRefused, "bundle %s: property %q is declared by this build but missing from the root's definitions (removed)", req.Id, d.XKey)
		}
		if p.Kind != d.Kind {
			return out, withCode(codeRefused, "bundle %s: property %q has kind %d, this build declares %d", req.Id, d.XKey, p.Kind, d.Kind)
		}
	}
	if withTombs {
		dss, err := sp.Types().Datasets(ctx, root)
		if err != nil {
			return out, fmt.Errorf("bundle %s: datasets of %s: %w", req.Id, root, err)
		}
		found := false
		for _, ds := range dss {
			if ds.Key == tombstonesDatasetKey && ds.Collection == out.Tombstones {
				found = true
			}
		}
		if !found {
			return out, withCode(codeNotSynced, "bundle %s: dataset %q has not synced here", req.Id, tombstonesDatasetKey)
		}
	}
	return out, nil
}

// installedBundle is one bundle as rag_bundles reports it.
type installedBundle struct {
	Installed bool        `json:"installed"`
	Winner    *bundleIds  `json:"winner,omitempty"`
	Losers    []bundleIds `json:"losers"`
	// Roots is every root ever claimed (the registry's add-only set):
	// what an object's type may name and still be one of ours.
	Roots []string `json:"roots"`
}

// waitIndexForEnsure bounds the SDK's convergence gate before an install.
// The caller has already run its own gate (a converged round with a peer,
// or the creator's exception); this is the SDK's own. On an index this
// device seeded (a space it created) it returns at once; on a joined space
// it waits for the space's index to converge, which offline it never does,
// hence the short bound (a deadline is "not synced", never an install).
var waitIndexForEnsure = 2 * time.Second

// waitIndexSyncedHook is Space.WaitIndexSynced; tests replace it.
var waitIndexSyncedHook = func(ctx context.Context, sp space.Space) error { return sp.WaitIndexSynced(ctx) }

// ragBundle reads one bundle, installing it when ensure is set and the
// registry has no install.
func ragBundle(ctx context.Context, sp space.Space, req space.EnsureBundleRequest, ensure, withTombs bool) (installedBundle, error) {
	xkeys := make([]string, 0, len(req.Properties))
	for _, d := range req.Properties {
		xkeys = append(xkeys, d.XKey)
	}
	b, err := sp.Bundles().Get(ctx, req.Id)
	if errors.Is(err, space.ErrBundleUnknown) {
		if !ensure {
			return installedBundle{Losers: []bundleIds{}, Roots: []string{}}, nil
		}
		wctx, cancel := context.WithTimeout(ctx, waitIndexForEnsure)
		werr := waitIndexSyncedHook(wctx, sp)
		cancel()
		switch {
		case werr == nil:
		case errors.Is(werr, context.DeadlineExceeded) && ctx.Err() == nil:
			// Installing now could fork a bundle a peer installed that has
			// not reached this device's index yet.
			return installedBundle{}, withCode(codeNotSynced, "bundle %s: the definitions have not synced here: the space's index did not converge in %v; retry", req.Id, waitIndexForEnsure)
		default:
			return installedBundle{}, fmt.Errorf("bundle %s: waiting for the space's index: %w", req.Id, werr)
		}
		b, _, err = sp.Bundles().Ensure(ctx, req)
		if err != nil {
			return installedBundle{}, writeErr(err)
		}
	} else if err != nil && !errors.Is(err, space.ErrBundleRootNotSynced) {
		return installedBundle{}, err
	} else if errors.Is(err, space.ErrBundleRootNotSynced) {
		return installedBundle{}, withCode(codeNotSynced, "bundle %s: the install root has not synced here", req.Id)
	}
	if b.Derived {
		return installedBundle{}, withCode(codeRefused, "bundle %s is installed on a derived root %s: this build installs on created roots only", req.Id, b.RootId)
	}
	w, err := readBundleIds(ctx, sp, req, b.RootId, withTombs)
	if err != nil {
		return installedBundle{}, err
	}
	out := installedBundle{Installed: true, Winner: &w, Losers: []bundleIds{}, Roots: append([]string{}, b.Roots...)}
	losers := append([]string{}, b.Losers...)
	sort.Strings(losers)
	for _, l := range losers {
		out.Losers = append(out.Losers, computedIds(l, xkeys, withTombs))
	}
	if len(out.Roots) == 0 {
		out.Roots = []string{b.RootId}
	}
	// Tests add roots that are not registry losers (a fork needs two
	// devices); production never sets it.
	for _, r := range testExtraLosers[req.Id] {
		out.Roots = append(out.Roots, r)
		out.Losers = append(out.Losers, computedIds(r, xkeys, withTombs))
	}
	return out, nil
}

// testExtraLosers: bundle id -> roots a test treats as losers.
var testExtraLosers = map[string][]string{}

func (a *account) ragBundles(spaceId string, ensure bool) (map[string]any, error) {
	sp, err := a.space(spaceId)
	if err != nil {
		return nil, err
	}
	loc, err := ragBundle(a.ctx, sp, ragLocationBundle(), ensure, true)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", ragLocationBundleId, err)
	}
	doc, err := ragBundle(a.ctx, sp, ragDocumentBundle(), ensure, false)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", ragDocumentBundleId, err)
	}
	return map[string]any{"location": loc, "document": doc}, nil
}

// ourRoots is every root ever claimed for either bundle, for the XKey
// guard of object_patch.
func ourRoots(ctx context.Context, sp space.Space) (map[string]space.EnsureBundleRequest, error) {
	out := map[string]space.EnsureBundleRequest{}
	for _, req := range []space.EnsureBundleRequest{ragLocationBundle(), ragDocumentBundle()} {
		b, err := sp.Bundles().Get(ctx, req.Id)
		if errors.Is(err, space.ErrBundleUnknown) || errors.Is(err, space.ErrBundleRootNotSynced) {
			continue
		}
		if err != nil {
			return nil, err
		}
		for _, r := range append([]string{b.RootId}, b.Roots...) {
			out[r] = req
		}
	}
	return out, nil
}

//export any_shim_rag_bundles
func any_shim_rag_bundles(h C.uint64_t, spaceID *C.char, ensure C.int32_t, outJSON, outErr **C.char) C.any_shim_status {
	return guard(outErr, func() error {
		return withAccount(h, func(a *account) error {
			r, err := a.ragBundles(goStr(spaceID), ensure != 0)
			if err != nil {
				return err
			}
			return putJSON(outJSON, r)
		})
	})
}
