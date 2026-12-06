package main

import (
	"context"
	"errors"
	"fmt"
	"testing"

	"github.com/anyproto/any-sync-sdk/space"
)

// "Not here yet" is ANY_SHIM_ERR_NOT_SYNCED, one test per path; the Dart
// side branches on the code, never on the message. (The unknown-space
// paths, the patch of a type without definitions and the index gate are
// asserted where they were tested before: TestSpaceLoadSingleFlight,
// TestSpaceStatusAndList, TestObjectPatchCreateAndErrors, TestRagBundlesWaitIndexGate.)

// A root this device holds no definitions of.
func TestNotSyncedBundleDefinitions(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "defs")
	sp, err := a.space(sid)
	if err != nil {
		t.Fatal(err)
	}
	_, err = readBundleIds(a.ctx, sp, ragLocationBundle(), "bafyreinosuchrootxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", true)
	if codeOf(err) != codeNotSynced {
		t.Fatalf("no definitions: code %d (%v), want NOT_SYNCED", codeOf(err), err)
	}
}

// Definitions here, the tombstones dataset not.
func TestNotSyncedTombstonesDataset(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "tombs")
	r, err := a.ragBundles(sid, true)
	if err != nil {
		t.Fatal(err)
	}
	doc := r["document"].(installedBundle).Winner.RootId
	sp, err := a.space(sid)
	if err != nil {
		t.Fatal(err)
	}
	// The document bundle declares no tombstones dataset: asking for one
	// on its root is a dataset that has not arrived.
	_, err = readBundleIds(a.ctx, sp, ragDocumentBundle(), doc, true)
	if codeOf(err) != codeNotSynced {
		t.Fatalf("no tombstones dataset: code %d (%v), want NOT_SYNCED", codeOf(err), err)
	}
}

type rootNotSyncedBundles struct{ space.BundlesAPI }

func (rootNotSyncedBundles) Get(context.Context, string) (space.Bundle, error) {
	return space.Bundle{}, space.ErrBundleRootNotSynced
}

type rootNotSyncedSpace struct{ space.Space }

func (s rootNotSyncedSpace) Bundles() space.BundlesAPI {
	return rootNotSyncedBundles{s.Space.Bundles()}
}

// The registry names an install whose root tree has not arrived.
func TestNotSyncedInstallRoot(t *testing.T) {
	a := openOffline(t)
	sid := mustCreateSpace(t, a, "root")
	sp, err := a.space(sid)
	if err != nil {
		t.Fatal(err)
	}
	_, err = ragBundle(a.ctx, rootNotSyncedSpace{sp}, ragLocationBundle(), false, true)
	if codeOf(err) != codeNotSynced {
		t.Fatalf("install root not synced: code %d (%v), want NOT_SYNCED", codeOf(err), err)
	}
}

// The SDK's own "space unknown" sentinel is NOT_SYNCED wherever it
// surfaces, and a synced write keeps the code (it is not a refusal).
func TestNotSyncedSentinelAndWriteErr(t *testing.T) {
	err := fmt.Errorf("x: %w", space.ErrSpaceUnknown)
	if codeOf(err) != codeNotSynced {
		t.Fatalf("ErrSpaceUnknown: code %d, want NOT_SYNCED", codeOf(err))
	}
	if codeOf(writeErr(withCode(codeNotSynced, "not here yet"))) != codeNotSynced {
		t.Fatal("writeErr turned NOT_SYNCED into another code")
	}
	if !errors.Is(writeErr(err), space.ErrSpaceUnknown) {
		t.Fatal("writeErr lost the cause")
	}
}
