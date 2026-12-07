# flutter_edge_ai_any

**Status: experimental.** A
[flutter_edge_ai_rag](https://pub.dev/packages/flutter_edge_ai_rag) vector-store provider over
[any-sync](https://github.com/anyproto/any-sync): a RAG location's documents
live in an end-to-end encrypted space that syncs between a user's devices,
and each device keeps its own local vector + BM25 index of them. Search never
touches the network.

Every public type is `@experimental`. Native platforms only (Android arm64,
iOS arm64 device and Apple-silicon simulator, macOS arm64 13.0+, Linux x64
and arm64, Windows x64); on the web `AnyVectorStoreProvider.canHandle` is false
and `AnySyncAccount.open` throws `UnsupportedError`.

## Install

```yaml
dependencies:
  flutter_edge_ai_rag: ^1.3.0
  flutter_edge_ai_any: ^0.2.0
```

There is no default network yet: see [Network](#network) before you plan on
sync beyond a LAN.

## Use

```dart
final account = await AnySyncAccount.open(
  dataDirectory: '$support/any/sdk',
  indexDirectory: '$support/any/index',   // one per account; derived data
  mnemonic: mnemonic,                     // AnySyncAccount.newMnemonic(), kept by the app
  deviceKey: deviceKey,                   // newDeviceKey(); store it "this device only"
  nodeConfYaml: nodeConf,
  localEncryptionKey: key32,              // optional: encrypts the index files
);
final space = await account.createSpace('notes');
final location = AnySyncLocation(spaceId: space.id, indexName: 'notes');
final rag = FlutterEdgeAiRag(providers: [AnyVectorStoreProvider(account)]);
final index = await rag.open(
  spec: VectorStoreSpec(
    providerId: AnyVectorStoreProvider.providerId,
    location: location.value,             // any:<spaceId>/<indexName>
    enableTextSearch: true,
  ),
  embedder: embedder,
);
```

Another device of the same account finds the space with
`account.spaces(sync: true)` and opens the same location.

`account.deleteLocation(location)` deletes a location's documents, then its
manifest and this device's index files, and returns an
`AnySyncLocationDeletion`. It first syncs with the peers it can reach, and
deletes only the documents this device has, so call it on a device where
the location is in sync: `reachedPeer` says whether it had converged with a
peer first. `complete` is false when something was not deleted, and
what stays depends on where: a document that failed (`failed`,
`firstFailure`) or had not arrived (`notHere`, which also counts a
document of the space whose data has not arrived, whatever its location,
since its location cannot be told yet) keeps the manifests and the local
files; a manifest that failed or was not here (`notHere` counts
manifests too) may leave some manifests gone, and the local files stay;
local files that could not be deleted (counted in `failed`) come after the
manifests are gone. A later call finishes each case. It
throws only when the call itself fails (a closed or suspended account, a
read-only member). Objects a 0.1 location of the same name wrote stay.
Close its stores in this process first. A store still
open on another device drops the rows, refuses writes until it is
reopened, and its next open publishes the location again.

**Upgrading from 0.1.** 0.2 opens a 0.1 data directory, but after that 0.1
cannot open it again (the SDK's database moves to a newer format; 0.1 then
reports it as corrupt). Locations written by 0.1 are refused with an
`AnySyncException` naming 0.1, and are not migrated: use a new location
(another index name or space) and add the documents again.

## What to know

- **Writes are last-writer-wins by a hybrid clock.** A remove or clear hides
  every version with a lower rev, also ones it never saw; a later write
  survives a remove it never saw. A device whose clock runs ahead wins until
  the others pass its revs; `locationStatus().revsAheadOfClock` counts revs
  read more than 5 minutes ahead of this device's clock.
- **An unchanged add is a no-op.** Adding a document whose content and
  metadata equal the visible version writes nothing, so re-importing a corpus
  at every start is free. It also does not undo a remove or clear this device
  has not received yet: to bring a removed document back, receive the remove
  first, or change the content.
- **The first open of a location** publishes its manifest (modality, filter
  fields, profiles) only after a round with a peer found none, or, on the
  device that created the space while it has never synced with a peer.
  Otherwise the open fails with `AnySyncNotReadyException(manifestNotSynced)`
  (retryable). Several devices may bind several profiles; the same profile id
  with another dimension, another modality, or a filter field with another
  type is an `AnySyncConflictException`: use a different location. A member
  without write permission (in a space shared with another account, which
  needs a network) opens read-only when nothing needs publishing, and every
  write fails with `AnySyncReadOnlyException`.
- **A new local index file takes writes after its first full pull**
  (`AnySyncNotReadyException(firstPullPending)` until then); opening a
  location does that pull, offline too.
- **Text-only rows.** A document synced from a device with another embedding
  profile has no vector for yours: it is found by text search, not by vector
  search, and listed by `account.missingVectors(location)`. Fill them with
  `backfillVectors` (an embedder and `inputFor`, which says what to embed for
  each item: rag lets content and the embedded input differ) or
  `writeMissingVectors` (vectors you computed yourself, any modality). Both
  write only a vector, never re-create a document.
- **Account calls** (`pull`, `syncNow`, `missingVectors`, `writeMissingVectors`,
  `backfillVectors`, `locationStatus`, `compact`) need a location this device
  opened once through `FlutterEdgeAiRag`; `locationStatus` and
  `missingVectors` also work while the account is suspended.
- **Hybrid search** has no snapshot between its two legs: a document arriving
  from a peer in between can be in one leg only. Its topK is at most 2,500
  (each leg asks for 4 × topK; exact search takes at most 10,000).
- **Backups.** Keep the data and index directories out of OS backups
  (on Android `dataExtractionRules` / `fullBackupContent`): restored on
  another device they come without the device key and the local key,
  which stay on the old one, and the SDK's database can exceed Android's
  25 MB cloud backup limit.
- **Encryption.** `localEncryptionKey` encrypts the local index files. The
  SDK's own database (`sdk.db`) keeps document text in plaintext; space
  contents are end-to-end encrypted on the wire and on peers.
- **The editor body** (`AnySyncAccount.open(writeDisplayBody: true)`, off
  by default) writes each document's text as a body the `any` app can show.
  It is display only: the index never reads it, and edits made there change
  only the display. Its format is `any`'s editor module, which changes
  without notice: a newer `any` may not show it, or may refuse it. Leave it
  off unless you need `any` to show your documents.
- **Mobile lifecycle.** `package:flutter_edge_ai_any/lifecycle.dart` has
  `AnySyncLifecycle`, which suspends the account when the app goes to the
  background (iOS at once, Android after 5 s) and resumes it after. A
  failed suspend or resume goes to its `onFailure` callback (operation,
  error, stack), every retry included; without one, to
  `FlutterError.reportError`, not every retry: a run reports its first
  failure, a failure with another cause, and one that is not retried; a
  run abandoned when the app leaves the foreground reports a late failure
  only if it reported nothing. A resume that failed
  with a retryable error is tried again while the app stays in the
  foreground, 1 s doubling to 60 s. On iOS,
  keep the data and index directories out of an App Group container: a
  process suspended holding a lock there is killed (`0xdead10cc`). Searches
  keep working while suspended; anything that needs the SDK fails with
  `AnySyncSuspendedException` until `resume()`, which waits for the open
  locations' spaces to load, together at most about `spaceOpenWait` (a
  suspend or close does not queue behind that wait). A load still running
  then goes on: that location's calls are
  `AnySyncNotReadyException(loading)` until it ends, and its follower and
  change watch start when it does. A load that outlasts `spaceOpenWait`
  ("still loading") or fails is reported on `followerEvents()` and tried
  again with backoff (1 s doubling to 60 s) while the location is open; the
  location's calls answer `loading` or the load's error. An error no retry
  fixes ends the load until the location is opened again. On Android a
  suspend cancels what is in flight at once, space loads included (a load
  that ignores the cancel gets at most 10 s): nothing keeps a backgrounded
  app running there, and a frozen app would keep its discovery and Wi-Fi
  multicast lock. Elsewhere it waits for a space load in flight for at
  most 25 s, and a `resume()` meanwhile waits for that close (on iOS less when iOS reports less
  background time, read after the close's own background task began; not
  yet measured on a device: the iOS simulator reports unlimited background
  time, so there only the 25 s cap applies).
- **Background sync errors** are reported, never thrown at you: see
  `locationStatus().lastFollowerError` (and `lastFollowerErrorAt`) and the
  `account.followerEvents()` stream (a failure, or `recovered` once a pull
  succeeds again); the follower retries with backoff. A vector the index
  refuses (`rejectedByIndex`) leaves only that document text-only.
- **The account's events can go down** (the native poller, or the sync
  status watch). They restart on their own with backoff (1 s to 60 s, never
  giving up); meanwhile no location hears of a change until a pull, and
  `locationStatus().eventsDownSince` / `eventsDownError` and an account
  event on `followerEvents()` (a null `location`) say so. Only working
  events clear it, not a pull.
- **A bind or a rebuild's swap holds a location's index** exclusively for
  a moment (a growing bind backfills every row). Writes and follower pages
  wait for it; a search waits at most 10 s, then fails with
  `AnySyncNotReadyException(indexBusy)` (retryable).
- **Close errors are not hidden.** `account.close()`, `suspend()` and a
  store's close throw an `AnySyncException` with the native message when
  the native close failed, after their own cleanup (a closed or suspended
  account stays so). A native close that returns an error still releases
  the directory; only a close that panicked leaves it refused for the life
  of the process (`AnySyncBusyException(previousInstanceFailed)`, carrying
  the cause): restart the app.
- **Old index generations** a rebuild leaves behind are dropped in the
  background in bounded steps; `locationStatus().orphanGenerations` and
  `lastGcError` say how that goes.
- **Tombstones are never deleted.** Each remove of a key adds one rev to its
  record (`$addToSet`); the bundle cannot compact them, so a key removed
  very often grows its record by a number each time.

## Disk

Measured with any-sync-sdk 0.8.3 on macOS arm64 (2026-12-02) and an
Android arm64 emulator (2026-12-05, the same numbers), sizes of the data
directory after the account closed; the program is
`native/any_shim/measure_test.go` (`go test -tags experiment`):

- **Every saved version is an object.** A document with 320 bytes of text
  and one 384-dimension vector costs about 20 KB (29 KB on 0.1's SDK); an
  update writes a new object, so it costs the same again, on every device
  that was online while that version lived. Add when the content has
  settled. Superseded versions are deleted once a peer has the new one;
  `account.compact(location)` deletes what is left.
- **Deleting objects does not shrink the directory, but later writes reuse
  the space.** Deleting 10,000 objects left the writer's directory the same
  size, also after a reopen; 10,000 new objects then grew it by about 42 MB,
  against 156 MB in a store that had deleted nothing. After 1,000 small
  documents were written and deleted, a device that joined held 2.3 MB
  against the writer's 4.1 MB.
- `account.deleteLocation(location)` deletes a location's objects.
  Tombstone records are never deleted.

## Network

An account needs a nodeconf; there is no default network. The shim refuses
the production any-sync network (the one Anytype and `any` use) until its
terms for third-party apps are known, and never enables global p2p (relays).
What works today is LAN p2p between devices of one account (mDNS + QUIC),
with a nodeconf whose nodes are unreachable, as the tests do: two accounts
in one process on macOS (local runs) and Linux x64 (CI, where it must
find the peer).
Between two phones it has not been run. On every platform a custom
`AnySyncP2p.lan(serviceName:)` must be a DNS-SD service type,
`_<1-15 characters of a-z, 0-9, -, not starting or ending with ->._tcp`,
or `AnySyncAccount.open` throws
`ArgumentError`: Apple's discovery accepts nothing else, so a device using
another name could not find the account's iPhones and Macs. What an app
needs for it:

- **Android:** the `INTERNET` permission in the main manifest (Flutter's
  template has it only in debug and profile). Discovery is the shim's own
  mDNS (`android-mdns`): it reads the network interfaces with `getifaddrs`
  (Android 11+ refuses an app the netlink route that Go's own enumeration
  uses), and holds a Wi-Fi multicast lock while it browses, because
  without one Android filters the mDNS it needs.
  The lock's permission, `CHANGE_WIFI_MULTICAST_STATE`, comes from this
  package's Android library through the manifest merger: the app adds
  nothing. The lock needs Android 12 (API 31) or later; below that
  `p2p.multicastLock` reads `unavailable: …` and whether LAN discovery
  works depends on the device's Wi-Fi firmware. `held`, `released` and
  `failed: <reason>` (an acquire that failed, retried every 5 s while
  discovery runs) are the other values; a release that fails is retried
  too, and the lock reads `held` until it goes through.
  - **Use `AnySyncLifecycle` on Android too.** The lock is held for as
    long as the account's discovery runs, in the background as well, and
    holding it costs battery; in the source of the Android 13 to 15
    release branches, the lock of an app the system has cached keeps
    counting (the Wi-Fi module is updated through Google Play system
    updates, so a device's may differ). Suspending the account in the
    background ends discovery and gives the lock back.
  - **targetSdk 37 (Android 17):** local network access needs the runtime
    permission `ACCESS_LOCAL_NETWORK`. Declare it and request it before
    opening the account; without it `p2p.possibility` reads `restricted`
    and nothing syncs. Reopen the account after the user grants it. **Do not
    declare it while targeting 36 or lower:** there the access is granted
    implicitly, and declaring the permission makes it a requested one,
    which takes the implicit grant away.
  - **`p2p.rxFromOthers`** counts mDNS packets from other devices (summed
    over the process's browse sessions: a packet two open accounts both
    receive counts twice). If nothing arrives in 30 s of a browse session
    on a usable network, `p2p.multicastWarning` says that multicast
    does not reach this device: the network isolates its clients (guest
    Wi-Fi, some hotspots), filters multicast, or the local-network
    permission was revoked. The warning goes when a packet arrives, when
    a session starts, and when the last one ends. It is not given while
    discovery only browses (next item), which hears no multicast; the 30 s
    start again once discovery is back on port 5353.
  - **Port 5353 held by another responder.** If another mDNS responder
    holds port 5353 without sharing it (expected from the `mdnsd` of
    Android 12 and 13 while an app uses `NsdManager`; not yet seen on a
    device), discovery only browses, from
    another port: this device finds its peers and dials them, they do not
    find it, and `p2p.responder` says the responder is off. The port is
    tried again every 5 s, and the responder and the browser move back to
    it once it is free. The conflict may work the other way too: if that
    `mdnsd` cannot bind the port while this package holds it, the
    system's `NsdManager` may find nothing, for every app on such a phone,
    while an account of this package browses. This follows from the
    source and has not been verified on a device.
  - `p2p.discovery`, `p2p.multicastLock`, `p2p.rxFromOthers`,
    `p2p.multicastWarning`, `p2p.responder` and `p2p.driverError` (the
    most recent failure that stops discovery, of the possibility probe or
    of a session, since the last probe that said possible, which clears it
    before every session, but not a failure written while it ran; a probe
    that finds no usable interface is such a failure; multicast lock
    failures are in `p2p.multicastLock` only, and a failure on one
    interface while another works, such as Wi-Fi Direct's `p2p0`, is only
    logged) are fields of the native library's account info, which the
    Dart API does not expose yet. All of them are
    process-wide: every open account reads the same values. The
    discovery's failures and warnings also go to logcat under the tag
    `flutter_edge_ai_any`.
  - Between two Android phones it has not been run yet.
- **iOS and macOS:** discovery goes through the system's DNS-SD
  (mDNSResponder, the `dns_sd` API), so no multicast entitlement is needed
  (Apple TN3179). The app's
  `Info.plist` declares `NSLocalNetworkUsageDescription` (the text of the
  Local Network alert) and `NSBonjourServices` with `_any._tcp`, plus the
  custom `serviceName` if `AnySyncP2p.lan(serviceName:)` sets one:

  ```xml
  <key>NSLocalNetworkUsageDescription</key>
  <string>Syncs your documents with your other devices on this network.</string>
  <key>NSBonjourServices</key>
  <array>
    <string>_any._tcp</string>
  </array>
  ```

  Before each
  discovery session a probe registers and browses for itself; discovery
  runs only once it sees itself, which it does not while the user has not
  allowed Local Network access (or with the type missing from
  `NSBonjourServices`, an error the native account info,
  `any_shim_account_info`, names in `p2p.driverError`, which holds the
  most recent DNS-SD error since the last probe that saw itself, except one
  written while that probe ran). Until then the
  probe runs again 5 s after each attempt, and one probe takes up to 3 s,
  so allowing access later in Settings starts discovery within about 8 s,
  without a restart. With several accounts open, the probe checks the
  type of each one that has p2p on, so every one of them must be in
  `NSBonjourServices`. `p2p.dropped` and `p2p.droppedEvents` in the same
  account info count what a browse refused or evicted for its bounds (64
  instances, 8 per host, 8 addresses each) and the events it lost. After
  a passing overload, a refused or evicted instance can take up to 5
  minutes to reappear: the browse restarts that often while it has
  dropped anything. While more instances than a bound stay on the LAN,
  some of them keep being refused, and which ones can change at each
  restart.
  LAN sync needs `AnySyncLifecycle`: a suspend closes the SDK, and the
  resume restarts discovery. Unverified between two iPhones.
- **macOS:** in the app sandbox, `com.apple.security.network.client` and
  `com.apple.security.network.server` (the listener) in the Release
  entitlements too; macOS 15 and later show the Local Network alert as iOS
  does. The library needs macOS 13.0.

Without them an account opens and searches, and nothing syncs. Sharing a
space with another account (invites, members) needs a reachable network:
without one only this account's devices sync. any-sync's one-to-one spaces
need no network node, but this package neither offers nor has tested them.
The first open of a space on a second device can wait ~60 s for the SDK's
periodic re-handshake.

## Native library

`native/any_shim/` is **libany_shim**, a Go library that runs
[any-sync-sdk](https://github.com/anyproto/any-sync-sdk) v0.8.3 and an
[any-store](https://github.com/anyproto/any-store) v2.6.1 local index in
process. Its C API is `include/any_shim.h` (ABI 5); see
[native/any_shim/README.md](native/any_shim/README.md). `hook/build.dart`
registers a local build (`native/any_shim/prebuilt/<target>/`) or downloads
the pinned release, `native-any-v0.8.3` (ABI 5), checking each archive's
SHA256. The `/v2` bundles install on created roots, so every manifest and
document this package writes can be deleted. Two devices that install them
while apart fork: the next open or pull merges the losing install's
documents and manifests into the winner, in bounded steps. Once the space
has converged with a peer (the same check a first open makes), the folded
manifests are deleted and the emptied losing install is resolved
(`ResolveLoser` behind the consumer's own gate, as the SDK's bundles doc
prescribes); a failure there is reported in `lastFollowerError`, never a
reason to refuse an open. A merge that fails, for errors about that
location, refuses its first open (later opens and pulls go on, following
the winner) and is reported in `locationStatus().lastFollowerError` until
it succeeds; a conflict in its manifests is not retryable and names
`deleteLocation`.

## Testing

```bash
native/any_shim/build.sh macos_arm64          # the ABI-5 library for this Mac
cd native/any_shim && go test ./... && cd -   # Go
flutter test                                  # unit suites on an in-memory fake + native suites
flutter test -t lan --run-skipped test/lan    # two devices of one account over LAN (needs multicast)
```

The native suites skip, with the reason, when no ABI-5 library is loadable.

## Known limits

- `RagIndex.removeWhere` is not implemented: on this store it throws
  `UnsupportedError`; remove documents by id.
- No default network, and the production any-sync network is refused (see
  [Network](#network)): sync works between one account's devices on a LAN.
- The first open of a space on a second device can wait ~60 s.
- The SDK's database (`sdk.db`) is not encrypted on the device.
- Locations written by 0.1 are refused, not migrated, and are seen only once
  their data has synced to the device.
- When two devices that were apart both install the bundles, the losing
  install is resolved once nothing of it is left on the device that
  merges and that device has converged with a peer. A device that did not
  take part (offline then) and writes under the losing install after that
  loses those writes; so does one that writes to a folded manifest after
  it was deleted.
- A document of a losing install that cannot move yet (its data, or the
  body of the winner's copy, has not arrived) keeps the losing install and
  every pull running a merge pass until it does;
  `locationStatus().pendingMoves` counts them. One that never arrives keeps
  it so.
- `deleteLocation` deletes only the documents the device it runs on has.
- ~33-37 MB per ABI (12-13 MB compressed).
- The body format is `any`'s editor module, copied from `any` v0.4.1
  (`native/any_shim/third_party/any_editor`, MIT).
