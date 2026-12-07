# libany_shim

A Go library over [any-sync-sdk](https://github.com/anyproto/any-sync-sdk)
and [any-store](https://github.com/anyproto/any-store) v2, with a C ABI for
`dart:ffi`. One process runs the SDK (an account, its spaces, p2p) and any
number of local indexes.

| file | what |
|---|---|
| `include/any_shim.h` | the C ABI (version 5): the contract, documented per function |
| `shim.go`, `errors.go`, `registry.go`, `ops.go` | exports, status codes, the handle registry, started ops |
| `account.go`, `state.go`, `lock_unix.go`, `lock_windows.go`, `bgtask_ios.go` | account open/close, directory claims and locks, the account state file, the iOS background task |
| `spaces.go`, `bundles.go`, `manifests.go`, `objects.go`, `files.go`, `events.go` | SDK side: spaces and their loads, the RAG bundles, location manifests and the fork merge, objects and records, files, the change feed |
| `index.go`, `keycheck.go`, `values.go` | the any-store local index and its keycheck sidecar |
| `third_party/any_editor/` | `any`'s editor module, copied verbatim (MIT) |
| `build.sh` | one target per call; see its header |
| `check_exports.py` | the gate every build passes: exports equal the header, container fits the target |
| `release.py` | release archives, checksums, manifest, verification |
| `tools/device_smoke.c` | dlopen + the offline path on a device without Dart (an Android emulator over adb) |
| `THIRD_PARTY_NOTICES.md` | licenses of every Go module linked into the library |
| `testdata/nodeconf-dead.yml` | the SDK's local test network with every node on a closed port |

Pinned: Go 1.27.3 (`toolchain` in `go.mod`; `build.sh` refuses another),
any-sync-sdk v0.8.3, any-sync v0.13.8, any-store v2.6.1 (`go.sum`).

## ABI rules

- Every function returns a status (`ANY_SHIM_OK` or an `ANY_SHIM_ERR_*`
  code) and writes results only through out-parameters, only on success.
  An error writes a message to `*out_error`. Strings out are freed with
  `any_shim_free`.
- No panic crosses the boundary: each export recovers and returns
  `ANY_SHIM_ERR_PANIC`. A panic on a goroutine the SDK started itself is
  outside that.
- Handles come from a registry: a stale or forged one is
  `ANY_SHIM_ERR_CLOSED`, never a dereference.
- Changing a signature, a code or a JSON shape incompatibly bumps
  `ANY_SHIM_ABI_VERSION`; the Dart side refuses a library with another.
- Held together by tests: cgo compiles the exports against the header
  (`const` cannot be expressed, so the header has none), `abi_test.go`
  compares the header with the Go exports, the status codes and
  `check_exports.py`, and the Dart package's
  `test/bindings_match_header_test.dart` compares it with the bindings.

## Native API (ABI 5)

`include/any_shim.h` is the reference; this is the shape of it.

**Nothing blocks.** A call that may wait for the network or for a close
is split in two: `*_start` returns an op handle at once, and
`any_shim_op_wait(op, wait_ms)` waits at most 250 ms per call
(`ANY_SHIM_ERR_PENDING` while the op runs; its own status and result once,
then the handle is gone). `any_shim_op_cancel` never blocks; a cancelled
op whose result holds something (an opened account) frees it. The started
calls: `account_open_start`, `account_close_start`,
`space_list_sync_start`, `space_resolve_start`, `space_sync_heads_start`,
`file_read_start`, `index_bind_start`, `index_close_start`. Ops of an
account are dropped with it; a finished op nobody waited for is dropped
after 10 minutes. `events_poll`, `index_flush` and `index_gc` bound their
work to about 250 ms. Everything else returns within local database work,
except `file_attach` (proportional to the file). A worker isolate
therefore never holds a Dart hot restart for longer than one slice.

**Accounts.** `account_open_start` takes `dataDir`, `indexDir` and an
`ownerToken` (random per isolate group). Each directory is claimed in
this process, synchronously in the start call: a claim of another token
(the previous generation of a hot restart) or one still closing is
`ERR_BUSY` (retry); the same token is `ERR_REFUSED`. Across processes,
`<dataDir>/.shimlock` is held with `flock` / `LockFileEx` (`ERR_BUSY`;
not `.lock`, any-store's sentinel name). The SDK opens in the op.
`account_cancel` cancels every call and space load, never blocks, and is
terminal. `account_close_start(h, wait_loads_ms)`: a suspend off Android
passes 25000 so a first space load in flight can finish (inside the iOS
background task; clamped to 25 s, and on iOS to the background time left
minus 5 s; `op_cancel` of the close op cuts it short) before the cancel;
a close, and a suspend on Android, call `account_cancel` and pass 0. The close takes the handle
out of the table when it starts: an `account_cancel` after that finds no
account. The close order is held by defers: whatever panics, the SDK
closes before the lock and the claims are released. The SDK's close (and
any-store's) closes everything even when it returns an error: such an
error is reported and the directory released. Only a close that
panicked (stopped half way), or a panic inside the SDK's open, poisons
the claims and keeps the lock: later opens of that directory get
`ERR_REFUSED` "the previous instance failed to close; restart the app
(cause: …)" for the life of the process, never a second writer next to
a half-open SDK (the local index does the same for a database close that
panicked). An account a dead hot-restart generation opened but never
took (an open op that finished more than 5 s ago and nobody has
`op_wait`ed on since) is closed when the next generation opens the same
directories. `account_release(uintptr_t)` and
`index_release(uintptr_t)` have the `void(void*)` shape of a
`NativeFinalizer`: they take the handle out of the registry (a stale one
is a no-op), mark the directories closing at once and close on a
goroutine; a failed SDK close still releases the claim and the lock. On
iOS the close runs inside a `beginBackgroundTaskWithName:` task
(`UIApplication` found at run time, so the library links no UIKit).

**Account state** (`<dataDir>/any_shim_state.json`, written atomically):
per space `createdHere` and `everPeerSynced`. `everPeerSynced` is set the
first time a space's `LastSyncedAt` is non-zero (the shim subscribes to
the account's sync status itself) or a `sync_heads` round reaches a peer;
it is never cleared. `space_status` reports both, plus `loading`,
`lastSyncedAt` and `stateSaveError` (the last save failed). A
`sync_heads` whose flag could not be saved is not OK; a `space_create`
whose save failed is OK with `stateSaveError` (the space exists).

**Spaces load once.** The first call that needs a space starts one
detached `Spaces().Get` on the account's context (single-flight per space;
a failed load frees the slot; an unknown id fails at once as
`ERR_NOT_SYNCED`). A call that needs the space waits for it at most
150 ms, then answers `ERR_PENDING`; `space_resolve_start` is the wait.

**RAG bundles.** `rag_bundles(ensure)` declares
`flutter_edge_ai.rag.location/v2` (object-kind properties `core` (a leaf
per modality), `fields`, `profiles`, `textSearch` (leaf `on`), string `loc`
(the index name); part `tomb` with the records dataset `tombstones`: user
ids `[0-9a-f]{64}|[a-z][a-z0-9_]{0,31}`, no deletes, `key` (string) and
`revs` (array of numbers) mutable by anyone) and
`flutter_edge_ai.rag.document/v2` (properties `doc`, `vecs`; part `body`
with the editor dataset). Both hidden, both on CREATED roots: a derived root
can never be deleted, and the SDK keeps it for content whose fork cannot be
merged. A bundle found on a derived root is `ERR_REFUSED`. The declarations
are frozen (`TestRagBundleDeclarationsFrozen` pins them): a change needs a
new bundle id. The answer lists, per bundle, the registry's winner, its
losers and every root ever claimed; property ids are the SDK's derived ones
(`bundlePropId`, held to the SDK by a test), so a loser's are known after
its root is gone. `ensure` installs only a missing bundle; the caller runs
its convergence gate first.

**Manifests and forks.** A location's manifest is a created object of the
location type whose `loc` is the index name. `rag_manifests` lists them
under every claimed root; the canonical one is the smallest winner-typed id.
`rag_merge` folds what concurrent installs and publishes split, for the
whole space: every other manifest of an index name into the canonical one
(leaves it lacks, tombstone revs added; created under the winner when only
loser-typed ones exist), every loser-typed document re-created under the
winner type (same `doc`, same vector leaves, one change) and the old
object deleted. With `resolve` the folded manifests are deleted and, at
the end of a pass, a loser root with nothing left under it on this device
is resolved (`Bundles().ResolveLoser`), as the SDK's `docs/bundles.md`
prescribes: merge through the winner's declaration, then resolve behind
the consumer's own gate. The Dart side runs a pass on open and on every
pull while the registry shows a loser or a location has more than one
manifest, and a resolve pass only after its convergence gate (the bind's)
passed; their deletes' failures come back in `resolveErrors`, about no
location. `rag_manifests` also reports `v1Present`: the 0.1
bundle is installed and the manifest 0.1 derived for the index name is here.

**Objects and records.** `object_patch` sets declared properties, or
leaves (`[0-9a-z-]+`) of object-kind ones, on an object by id or on a new
one (one change). Any SDK error and any op rejection is non-OK
(`ERR_DELETED` for a deleted object or record, else `ERR_REFUSED`); a create
whose values did not all land is deleted again. `object_read` reads by ids
or a type page (by object id) with an anchor `{generation, maxApplySeq}`
read before the page. `records_modify` / `records_read` work on a records
dataset (the tombstones). Tombstone records are never deleted
(`DeleteBy: none`) and `revs` grows by one entry per remove of the same
key: bundle v2 cannot compact them either.

**Frozen at `native-any-v0.2.0`:** ABI 2 and the `/v1` bundles. ABI 3
(`native-any-v0.3.0`, a merge that kept loser roots and a merge mark) was
never used by a published package; ABI 4 (the first `native-any-v0.8.3`
assets) resolves losers; ABI 5 (`native-any-v0.8.3` since its assets were
replaced, before a published package pinned them) adds `ERR_NOT_SYNCED` and
the discovery fields of `account_info`. All three read the `/v2` bundles and
refuse `/v1` locations: 0.1 locations are refused, not migrated.

**Local index.** One any-store file per location: `meta` (format,
fileId, active generation, bind config), `docs_<n>` (rows: `id`, `text`,
`meta`, `f.<key>`, `embedding`; exact vector index, a range index per
bound field, full text on `text` when bound) and `state_<n>`. A rebuild
fills a new generation and swaps it in by flipping `meta.active` in one
transaction (`shadowBegin`, `shadowSwap`), under an exclusive lock so no
reader meets a closed collection. Old and unswapped generations become
orphans; `index_gc` drops them in bounded steps (also those found at
open): a step deletes rows one by one in one transaction until half the
budget has passed, then commits; a failing orphan goes to the back of the
list and its error is IO or INTERNAL, never CORRUPT. Measured on an M-series
Mac mini (`TestIndexGcStepMeasured`): 1000 rows of ~400-word texts at dim
768 with text search, `index_gc(250)` takes ~256 ms and drops ~390 rows
(two steps; a step never runs past the budget, and none starts with less
than 5 ms left); the whole generation goes in 4 calls. `index_bind_start`
builds new indexes over every row in an op. While a bind or a swap holds
the index exclusively, every other index call answers `ERR_PENDING`
("index busy") at once; the caller retries in slices. An apply that
begins or swaps a shadow waits up to 250 ms for the exclusive lock; if it
times out, readers keep answering `ERR_PENDING` for another 500 ms so its
retry is not starved again.
`index_apply` validates every op and every vector slot (slots tile the
float buffer in order, dimension equals the bound one, finite values)
before one write transaction, and checks its compare-and-set state keys
first. The key is 32 bytes (any-store's raw-key path). The keycheck
sidecar `<path>.keycheck` (`{"fmt":1,"fileId","mode","mac"}`,
`mac = HMAC-SHA256(key, "flutter_edge_ai_any/keycheck/v1" ‖ fileId
bytes)`) is written before the database, so every crash state is
classified (`TestIndexKeycheckCrashMatrix`): a wrong key and a damaged
file are told apart by the sidecar, never by any-store's message; a
file-system refusal (`EACCES`, `EPERM`, `ENOSPC`, `EROFS`, `EDQUOT`,
`EIO`, Windows disk-full) is `ERR_IO` by its errno, and so is any-store's
"database is full" (its sentinel is internal: the text is pinned to the
any-store source by `TestAnystoreFullTextIsCurrent`). The index lock is
`<path>.shimlock`.

**Status codes.** 0 OK, 1 INVALID_ARGUMENT, 2 NOT_FOUND, 3 DELETED,
4 CLOSED, 5 TIMEOUT, 6 REFUSED, 7 INTERNAL, 8 PANIC, 9 CONFLICT,
10 CORRUPT, 11 KEY_MISMATCH, 12 BUSY (retry), 13 PENDING (op not
finished, or space loading), 14 KEY_MISSING (retry), 15 IO (retry),
16 NOT_SYNCED (retry: not on this device yet; since ABI 5). A caller maps
a code it does not know to INTERNAL.

## Testing

```bash
go vet ./... && go test ./...      # -short skips the network tests
```

The network tests use a blackhole address (`10.255.255.1:443`) and LAN
p2p between two accounts in one process, on a random mDNS service name,
with `testdata/nodeconf-dead.yml`; never the production network. In a
sandbox that blocks mDNS, run them outside it.

## Building

```bash
build.sh macos_arm64|ios_arm64|ios_sim_arm64|android_arm64 [<out_dir>]   # on a Mac
build.sh linux_x86_64|linux_arm64 [<out_dir>]                            # on Linux of that arch
build.sh windows_x86_64 [<out_dir>]                                      # on Windows (MinGW-w64)
```

The default `<out_dir>` is `prebuilt/`, where the hook picks a build up
(gitignored). CI builds all seven: `.github/workflows/any-native.yml`.

Sizes (stripped library / release archive), from the first builds:

| target | library | archive |
|---|---|---|
| macos_arm64 | 33.1 MB | 12.6 MB |
| ios_arm64 | 33.0 MB | 12.4 MB |
| ios_sim_arm64 | 33.2 MB | 12.6 MB |
| android_arm64 | 36.5 MB | 12.9 MB |

The weight is the SDK's: any-sync's tree storage (any-store v1 + SQLite),
QUIC, libp2p pieces, iroh and protobuf. `-tags nographviz` already drops
graphviz + wazero on macOS and Linux (4.2 MB on macOS; Android and iOS never
link it).

## Releasing (maintainer, after approval)

A release is the tag `native-any-v<version>` with seven archives,
`checksums_any_shim.txt` and `manifest.json`. `<version>` is `shimVersion`
in `shim.go` and `_bundleVersion` in `../../hook/build.dart`.

**Versions follow the any-sync-sdk the library is built on**, as
`litertlm_dart`'s native builds follow LiteRT-LM: the first build on an SDK
version carries it bare (`native-any-v0.8.3` on any-sync-sdk v0.8.3), and
every later build on the same SDK adds a letter (`0.8.3-a`, `0.8.3-b`), also
for an ABI change. A tag a published package pins never changes: different
bytes go out under the next letter. `native-any-v0.2.0` (ABI 2, flutter_edge_ai_any
0.1.0) and `native-any-v0.3.0` (ABI 3, never used by a published package)
predate the scheme and stay as uploaded.

Regenerate `THIRD_PARTY_NOTICES.md` first when `go.sum` changed (the modules
`go list -deps -tags nographviz` reports for the seven targets, with their
license texts). The release commit then drops `-dev` from `shimVersion`,
sets the hook's `_bundleVersion` to the same version and empties its
`_checksums` (`{}`). A replacement of a tag's assets (step 2) keeps the
hook's current pins instead: they name the bytes builds get until the
upload.

1. For a new tag, run `any-native.yml` on the release commit with
   `gh workflow run any-native.yml --ref <branch>` (a dispatched run builds
   the branch head itself; a pull_request run builds the merge with main).
   `release-layout` passes (with no pins it only notes them) and uploads
   `any-shim-release-layout`: all archives, the checksums and the manifest,
   verified, the `linux_x86_64` library's own ABI, version and modules
   checked and every library's Go build info read. Pin the hook's
   `_checksums` from that artifact's checksums file, in a commit kept local
   until step 3. The Apple and Windows bytes depend on the runner image
   (Xcode SDK, MinGW), and the Linux ones on its gcc, so upload that run's
   artifact, not a later rebuild.
   To replace a tag's assets (step 2), ask the maintainer's approval first:
   it covers the pin push below as well as the three parts of step 2 (if it
   is withdrawn before step 2, revert the pin commit: the branch fails the
   checksum until then). The hook still pins
   the old bytes under the same version, so a first dispatched run's
   `release-layout` fails and uploads nothing: take its seven
   `any-shim-<target>` artifacts, copy their archives into one directory,
   run `release.py manifest <dir> <version>`, and pin from the checksums it
   writes. Push the pin commit and dispatch a run on it: it rebuilds every
   target, compares the pins and, when they match (so its bytes are the
   pinned ones), uploads `any-shim-release-layout`. That run is the release
   run: its artifact is uploaded and its head is the release commit, so the
   proof comes before the upload. If it differs only on targets whose runner
   image changed since the first run, pin from its own per-target artifacts
   (as above: its seven `any-shim-<target>` archives in one directory,
   `release.py manifest`, the checksums it writes) in a new pin commit, push it and dispatch a run on it: that run is the
   release run. If a target differs on the same image, stop: the build is
   not reproducible, and nothing is uploaded until that is understood. Push
   nothing else to the branch until the replacement is done (a dispatch
   builds whatever head the branch has then, so another commit would become
   part of the release), and never dispatch again while a dispatched run is
   in progress (the same concurrency group: it is cancelled). From the pin
   push until the upload, builds of the branch fail the checksum (CHECKSUM
   MISMATCH: the pins are ahead of the assets, nothing was tampered with).
2. Before the upload, on macOS arm64 with a native arm64 Python and Go on
   PATH (a release verify without go fails), run
   `release.py verify <dir> <version> --hook <pins> --require-pins` from the
   pin commit's tree (its `release.py` carries the checks; `shim.go` and
   `go.mod` there are the release's), where `<pins>` is that commit's hook
   (`git show <pin commit>:packages/flutter_edge_ai_any/hook/build.dart
   > $TMPDIR/hook.dart`): it checks that the pins name exactly these files
   (a hook that pins nothing fails), loads the macOS library and checks the
   ABI, version and modules it reports (a release verify that loads no
   library fails), reads every library's Go build info (`go version -m`:
   every reported module at go.mod's version, no replaced module), and
   checks every target's
   layout and exports. The release commit is the head of the
   `any-native.yml` run whose artifacts are uploaded
   (`gh run view <run> --json headSha`). The release notes name that run,
   the release commit, the ABI, the SHA256 of each archive and the runner
   image version of each build job (its "Set up job" step). For a new tag,
   `git ls-remote --exit-code --tags origin refs/tags/native-any-v<version>`
   must exit 2 (no such tag; another code is an error); push the tag to the
   release commit, then `gh release create native-any-v<version>
   --verify-tag --notes-file <notes> <dir>/*`; never `--clobber`.
   The one exception is a tag no published package's hook pins yet (check
   every published version's `_bundleVersion`), with the maintainer's
   approval (asked in step 1), its three parts done back to back (first check that
   `gh release view native-any-v<version> --json assets` lists exactly the
   nine names, since `--clobber` deletes nothing else): the nine assets are replaced
   together with `gh release upload native-any-v<version> <dir>/* --clobber`
   (until the last one is up, the hook refuses a mixed set by checksum), the
   release notes are rewritten as above (`gh release edit
   native-any-v<version> --notes-file <notes>`), and the tag is moved to the
   release commit (`git tag -f native-any-v<version> <release commit>`, then
   `git push --force origin refs/tags/native-any-v<version>`; other clones
   need `git fetch --force --tags`), so it names the source of the bytes it
   carries. The exception is spent once all three are done: a later change
   takes the next letter. native-any-v0.8.3's ABI 4 assets are replaced so,
   by ABI 5.
3. Download the assets back into an empty directory and run the same
   `release.py verify <dir> <version> --hook <pins> --require-pins`, from
   the same tree (a release is verified from a tree whose `shim.go` says
   `shimVersion = <version>`, not from a later `-dev` tree). For a new tag,
   push the pin commit right after (builds of the branch carry no library
   from the release commit until then) and dispatch a run on it
   (`gh workflow run any-native.yml --ref <branch>`; the pull_request run a
   push starts builds the merge with main). That run's `release-layout`,
   which rebuilds every target and compares the pins (a replacement ran it
   in step 1), is the evidence the bytes come from the source; judged by
   step 4's runner image rule.
4. While the release's change is in review, keep `shimVersion` as released:
   once the pins are pushed, `release-layout` catches a Go change, and a Go
   change after the pins needs the next letter, never the same tag. The
   last commit before the merge sets `shimVersion` to the next letter with
   `-dev` (`0.8.3-a-dev`) and leaves the hook as pinned; CI then checks the
   `-dev` tree's layout instead of comparing every rebuild with the
   published bytes. A `release-layout` whose only differing targets ran on
   another runner image than the release run (the versions the release
   notes record) is not a release defect: it is the time for that `-dev`
   commit. A target that differs on the same image is.
