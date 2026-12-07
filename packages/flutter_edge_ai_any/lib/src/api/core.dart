part of 'any_sync.dart';

/// One location's core (design §4.2): its native index handle, its write
/// lock and its follower, shared by at most one store and any number of
/// account calls, ref-counted by the account.
final class _LocationCore {
  _LocationCore(this.account, this.location);

  final AnySyncAccount account;
  final AnySyncLocation location;
  late final int handle;

  /// Serialises every write and every follower page of this location.
  final _lock = _Mutex();

  LocConfig? cfg;
  VectorStoreBinding? binding;

  /// This location's local index was bound by flutter_edge_ai_any 0.1.
  bool legacyV1 = false;

  /// This location's local index has a format newer than this build's: its
  /// number.
  int? newerFormat;
  bool textSearch = false;
  int refs = 0;
  bool hasOwner = false;

  /// Bumped when the owning store closes (not when one opens): an account
  /// call that started before stops early (backfill).
  int ownerCloses = 0;
  bool _closed = false;
  bool _following = false;
  Timer? _debounce;
  Timer? _retry;
  int _failures = 0;

  /// The last background follower failure, until a pull succeeds (D2).
  String? lastFollowerError;
  DateTime? lastFollowerErrorAt;

  String get spaceId => location.spaceId;

  Future<T> _idx<T>(IndexJob<T> job) => account._index(job, spaceId: spaceId);

  /// A read: waits at most 10 s for a bind or swap (indexBusy after).
  Future<T> _read<T>(IndexJob<T> job) =>
      account._index(job, spaceId: spaceId, read: true);

  Future<T> _sdk<T>(SdkJob<T> job) => account._sdk(job, spaceId: spaceId);

  /// An SDK write (object_patch, records_modify), with NOT_SYNCED mapped
  /// by [_notSyncedAsNotReady].
  Future<T> _sdkWrite<T>(SdkJob<T> job) async {
    try {
      return await _sdk(job);
    } on AnySyncException catch (e) {
      throw await _notSyncedAsNotReady(e) ?? e;
    }
  }

  /// The one NOT_SYNCED mapping of bind, the bundle reads and the writes
  /// (D3-7), see [AnySyncAccount._notReadyFromNotSynced].
  Future<AnySyncNotReadyException?> _notSyncedAsNotReady(AnySyncException e) =>
      account._notReadyFromNotSynced(spaceId, e);

  /// Records a background failure and reports it on followerEvents.
  void _recordError(String error) {
    lastFollowerError = error;
    lastFollowerErrorAt = DateTime.now();
    account._emitFollower(this);
  }

  /// A pull that applied but had vectors refused keeps its error.
  bool _rejectedInLastPull = false;

  /// The last merge of a fork or duplicate manifests listed errors: its
  /// error stays until a merge succeeds.
  bool _mergeFailed = false;

  /// The last merge failed with an error no retry fixes (CONFLICT,
  /// CORRUPT): the follower's pulls do not merge again until the space's
  /// next sync round with a peer (its lastSyncedAt moves: a peer's change,
  /// or the periodic head sync, about every 30 s while one is connected)
  /// of the space ([onPeerSynced]) or an app's pull re-arms it.
  bool _mergeParked = false;

  /// The space's lastSyncedAt when the merge was parked: a sync status
  /// event or follower pull that reads another one is a sync round since.
  String? _parkedSyncedAt;

  /// The last resolve pass listed errors: kept until one succeeds.
  bool _resolveFailed = false;

  /// The bind found no manifest and this account could not publish one (a
  /// read-only member): writes are read-only errors, not "reopen".
  bool _cannotPublish = false;

  /// The errors of a merge that concern this location: the ones about its
  /// index name, and the ones about no name in particular.
  List<_MergeError> _mine(List<_MergeError> errors) => [
    for (final e in errors)
      if (e.loc == null || e.loc!.isEmpty || e.loc == location.indexName) e,
  ];

  /// Two values of one manifest leaf (CONFLICT) or a manifest property
  /// that is not an object (CORRUPT): no retry fixes them.
  static bool _permanent(_MergeError e) =>
      e.code == AnyShimStatus.conflict.code ||
      e.code == AnyShimStatus.corrupt.code;

  String _mergeErrorText(List<_MergeError> errors) =>
      'merging the space\'s forks or duplicate manifests: ${errors.length} '
      'error(s), first: ${errors.first.message}'
      '${errors.any(_permanent) ? '. This does not go away by retrying: '
                'delete the location with deleteLocation and open it '
                'again' : ''}';

  /// A sync status event of this core's space: a peer sync completed since
  /// the merge was parked re-arms it.
  void onPeerSynced(String? lastSyncedAt) {
    if (_mergeParked && lastSyncedAt != _parkedSyncedAt) _mergeParked = false;
  }

  /// The space's lastSyncedAt now (space_status, local); null when it
  /// cannot be read, so the next event with one re-arms the merge.
  Future<String?> _syncedAt() async {
    try {
      return (await _sdk(spaceStatusJob(spaceId)))['lastSyncedAt'] as String?;
    } on AnySyncException {
      // A baseline only: unknown is null, which the next pull re-reads.
      return null;
    } on StateError {
      return null; // the runtime stopped under the pull
    }
  }

  void _clearError() {
    if (lastFollowerError == null ||
        _rejectedInLastPull ||
        _mergeFailed ||
        _resolveFailed) {
      return;
    }
    lastFollowerError = null;
    lastFollowerErrorAt = null;
    account._emitFollower(this);
  }

  /// This device's superseded objects whose delete currently fails with
  /// something other than gone (D3-9), and the last such error.
  final _supersedeFailing = <String>{};
  String? lastSupersedeError;

  /// Generations a swap left that gc has not dropped yet (an estimate:
  /// after an open, 1 until a gc round reports done).
  int orphanGenerations = 1;
  String? lastGcError;
  bool _gcRunning = false;

  /// Reads the local binding. A binding without its config is a bind that
  /// did not finish: unbound (D6).
  Future<void> attach(int h) async {
    handle = h;
    account._rt.attachIndex(this, h);
    final st = await _idx(getStatesJob(h, ['binding', 'cfg', 'rebuilding']));
    if (st['rebuilding'] != null) {
      // A rebuild interrupted by a restart: index_open dropped its shadow;
      // the condition that started it starts the next one from shadowBegin.
      await _idx(setStatesJob(h, {'rebuilding': null}));
    }
    final b = st['binding'];
    final c = st['cfg'];
    if (b != null && c != null) {
      final cj = (jsonDecode(c) as Map).cast<String, Object?>();
      final fmt = cj['fmt'];
      if (fmt is int && fmt > LocConfig.format) {
        // A later flutter_edge_ai_any bound it: refused at open.
        newerFormat = fmt;
      } else if (fmt != LocConfig.format) {
        // No format (0.1 wrote none) or an older one: refused at open.
        legacyV1 = true;
      } else {
        binding = _bindingFrom((jsonDecode(b) as Map).cast());
        cfg = LocConfig.fromJson(cj);
      }
    }
    final info = await _idx(indexInfoJob(h));
    textSearch = info['textSearch'] == true;
    _gc();
  }

  /// Drops orphan generations in bounded rounds, in the background (H4):
  /// after open, after every swap, after a rebuild that gave up (D-R5). A
  /// failure is reported in locationStatus; none runs on a closed index.
  void _gc() {
    if (_closed || _gcRunning) return;
    _gcRunning = true;
    final h = handle;
    // A failing step (an orphan that cannot be dropped rotates to the back
    // natively) is reported and the next step tried after a backoff; a
    // PENDING (a bind or swap) waits the same way. Runs out after a bounded
    // number of steps: "gc did not finish" (D3-9).
    Future<void> rounds() async {
      var failures = 0;
      for (var i = 0; i < 10000; i++) {
        if (_closed) return;
        try {
          final done = await account._rt.index(indexGcJob(h));
          if (done) {
            orphanGenerations = 0;
            lastGcError = null;
            return;
          }
          failures = 0;
          await Future<void>.delayed(Duration.zero);
        } on AnyShimException catch (e) {
          if (_closed) return; // a close racing the gc is not a failure
          if (e.status != AnyShimStatus.pending) {
            lastGcError = '${e.operation}: ${e.message}';
            print(
              'flutter_edge_ai_any: index gc of ${location.value} failed: '
              '${e.message}',
            );
          }
          if (++failures > 20) break;
          await Future<void>.delayed(AnySyncAccount._backoff(failures));
        }
      }
      if (!_closed) lastGcError ??= 'gc did not finish';
    }

    rounds()
        .catchError((Object e) {
          if (_closed) return;
          lastGcError = '$e';
          print(
            'flutter_edge_ai_any: index gc of ${location.value} failed: $e',
          );
        })
        .whenComplete(() => _gcRunning = false);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    stopFollower();
    // Waits for the write or page in flight, then closes the file. A
    // failed close is said and thrown (D3-2); the finalizer-shaped release
    // stays attached as the backstop.
    await _lock.run(() async {
      try {
        await account._rt.index(indexCloseJob(handle));
      } on Object catch (e) {
        print(
          'flutter_edge_ai_any: closing the index of ${location.value} '
          'failed: $e',
        );
        throw AnySyncException(
          'closing the index of ${location.value} failed: $e',
          retryable: false,
          cause: e,
        );
      }
      account._rt.detachIndex(this);
    });
  }

  VectorStoreBinding requireBinding() {
    final b = binding;
    if (b == null || cfg == null) {
      throw StateError(
        '${location.value} is not bound on this device: open it with '
        'FlutterEdgeAiRag first.',
      );
    }
    return b;
  }

  LocConfig requireCfg() {
    requireBinding();
    return cfg!;
  }

  // ------------------------------------------------------- open and bind

  /// `initialize`: resolves the space, starts a new file's first pull, and
  /// when this device bound the location before, brings the local index to
  /// [schema] (D7) and starts the follower.
  Future<void> prepare(FilterSchema schema, {required bool enableText}) async {
    _refuseLocalFormat();
    await account._resolveSpace(spaceId);
    final head = await _idx(getStateJob(handle, 'cursor'));
    if (head == null) {
      final (gen, target) = await _sdk(feedHeadJob(spaceId));
      await _idx(
        setStatesJob(handle, {
          'cursor': cursorValue(gen, 0),
          'firstPull': jsonEncode({'t': target, 'd': target == 0}),
        }),
      );
    }
    final b = binding;
    final c = cfg;
    if (b == null || c == null) return;
    final grown = _schemaGrows(c.schema, schema);
    final pending = await _idx(getStateJob(handle, 'needsRebuild')) != null;
    await _lock.run(() async {
      // The winners and the manifest this device should use now: a fork or
      // a duplicate manifest folded since the last open moves them.
      final rc = await _reconcile(c);
      final moved = !_sameRoots(rc, c);
      var next = grown
          ? LocConfig.fromJson(rc.toJson(), schema: _union(rc.schema, schema))
          : rc;
      // Every open of a bound location compares the manifest with this
      // binding and publishes what is missing, FIRST (idempotent), then
      // index_bind, then one state commit: bind's order (D-R8).
      final manifest = await _sdk(readManifestJob(spaceId, next.manifestId));
      final refusal = manifestConflict(manifest, next, _bindingJson(b));
      if (refusal != null) {
        throw AnySyncConflictException._(
          AnySyncManifest._fromJson(manifest.toJson()),
          await _conflictingDocuments(),
          [for (final r in refusal['reasons']! as List) r as String],
        );
      }
      final (published, manifestId) = await _publishMissing(
        next,
        b,
        manifest: manifest,
        enableText: enableText || textSearch,
        readOnlyOk: true,
      );
      // A first publish (the location was deleted on another device)
      // created the manifest: write to it from now on.
      if (manifestId != next.manifestId) next = next.withManifest(manifestId);
      await _bindIndex(next, enableText: enableText);
      await _idx(
        setStatesJob(handle, {
          'cfg': jsonEncode(next.toJson()),
          'manifest': jsonEncode(published.toJson()),
          if (grown || moved) 'needsRebuild': '1',
        }),
      );
      cfg = next;
      // A grown schema's rows lack the new f.* values, and rows read under
      // other roots may be another type's: rebuild, also when a previous
      // open was interrupted before its swap.
      if (grown || moved || pending) await _rebuildLocked();
    });
    _startFollower();
    await _catchUp();
  }

  /// Never lets a failed count replace the conflict it describes (D-R12).
  Future<int> _conflictingDocuments() async {
    try {
      return await account._rt.index(conflictingDocumentsJob(handle));
    } on Object catch (e) {
      // Any failure, an Error included (a stopped runtime fails its calls
      // with a StateError): never the conflict's replacement.
      print('flutter_edge_ai_any: counting conflicting documents failed: $e');
      return 0;
    }
  }

  static bool _schemaGrows(FilterSchema have, FilterSchema want) =>
      want.fields.any((f) => have.fieldFor(f.name)?.type != f.type);

  /// [have] plus the fields of [want] it lacks. A name [want] declares with
  /// another type keeps [want]'s, so the conflict check sees it.
  static FilterSchema _union(FilterSchema have, FilterSchema want) {
    final fields = [
      for (final f in have.fields)
        if (want.fieldFor(f.name) == null) f,
      ...want.fields,
    ];
    return FilterSchema(fields: fields);
  }

  /// index_bind (an op: a growing bind backfills). Writes no state.
  Future<void> _bindIndex(LocConfig c, {required bool enableText}) async {
    final manifestText = await _idx(getStateJob(handle, 'manifest'));
    final published =
        manifestText != null &&
        (jsonDecode(manifestText) as Map)['textSearch'] == true;
    final text = enableText || published || textSearch;
    final info = await _idx(
      indexBindJob(handle, {
        'dim': c.dimension,
        'metric': 'cosine',
        'fields': [
          for (final f in c.schema.fields)
            {'key': fieldKeyOf(f), 'type': f.type.name},
        ],
        'textSearch': text,
      }),
    );
    textSearch = info['textSearch'] == true;
  }

  /// `bind` (design §2.1): the bundles, the publish gate or the conflict
  /// check, index_bind, then binding, manifest and config in ONE state
  /// commit (D6), then the follower.
  Future<void> bindLocation(
    VectorStoreBinding b,
    FilterSchema schema, {
    required bool enableText,
  }) async {
    await _lock.run(() async {
      final have = binding;
      if (have != null) {
        if (have == b) return;
        throw VectorStoreException(
          '${location.value} is bound to $have on this device, not $b.',
        );
      }
      _refuseLocalFormat();
      // A 0.1 location first, before any gate or install: nothing of 0.2
      // is written into it, and the refusal needs no peer.
      await _manifests();
      // The bundles: read first; installed only behind the gate, so a
      // device that can still learn of another device's install adopts it
      // instead of forking (0.2: created roots, never derived).
      _gated = false;
      var bundles = await _readBundles();
      if (!_installed(bundles)) {
        await _gate();
        bundles = await _readBundles();
        if (!_installed(bundles)) {
          try {
            bundles = await _sdk(ragBundlesJob(spaceId, true));
          } on AnySyncReadOnlyException {
            throw AnySyncNotReadyException._(
              spaceId,
              AnySyncNotReadyReason.definitionsNotSynced,
              'the RAG bundles are not installed in this space and this '
              'account may not install them',
            );
          } on AnySyncException catch (e) {
            throw await _notSyncedAsNotReady(e) ?? e;
          }
        }
      }
      var mans = await _manifests();
      if (_needsMerge(bundles, mans)) {
        await _mergeOrRefuse();
        bundles = await _readBundles();
        mans = await _manifests();
      }
      var c = _configFor(
        bundles,
        mans['canonical'] as String? ?? '',
        b,
        schema,
      );
      var manifest = await _sdk(readManifestJob(spaceId, c.manifestId));
      if (!manifest.present) {
        await _gate();
        // Converged (or this device's own space): what is here now is what
        // the peers have.
        mans = await _manifests();
        if (_needsMerge(bundles, mans)) {
          await _mergeOrRefuse();
          bundles = await _readBundles();
          mans = await _manifests();
        }
        c = _configFor(bundles, mans['canonical'] as String? ?? '', b, schema);
        manifest = await _sdk(readManifestJob(spaceId, c.manifestId));
      }
      if (manifest.present) {
        final refusal = manifestConflict(manifest, c, _bindingJson(b));
        if (refusal != null) {
          throw AnySyncConflictException._(
            AnySyncManifest._fromJson(manifest.toJson()),
            await _conflictingDocuments(),
            [for (final r in refusal['reasons']! as List) r as String],
          );
        }
      }
      final (published, manifestId) = await _publishMissing(
        c,
        b,
        manifest: manifest,
        enableText: enableText || textSearch,
      );
      if (manifestId != c.manifestId) c = c.withManifest(manifestId);
      await _bindIndex(c, enableText: enableText);
      await _idx(
        setStatesJob(handle, {
          'binding': jsonEncode(_bindingJson(b)),
          'manifest': jsonEncode(published.toJson()),
          'cfg': jsonEncode(c.toJson()),
        }),
      );
      cfg = c;
      binding = b;
    });
    _startFollower();
    await _catchUp();
  }

  Future<Map<String, Object?>> _readBundles() async {
    try {
      return await _sdk(ragBundlesJob(spaceId, false));
    } on AnySyncException catch (e) {
      throw await _notSyncedAsNotReady(e) ?? e;
    }
  }

  static bool _isStatus(AnySyncException e, AnyShimStatus s) {
    final c = e.cause;
    return c is AnyShimException && c.status == s;
  }

  /// The gate (design §2.1, D8) before this device installs the bundles or
  /// publishes a location's first manifest: a converged round with a peer
  /// first; the creator exception only when no peer could be reached, for a
  /// space created here that never synced with a peer, and whose account
  /// state saved. Otherwise [AnySyncNotReadyReason.manifestNotSynced].
  /// Runs at most once per bind (bindLocation resets it).
  Future<void> _gate() async {
    if (_gated) return;
    final why = await account._converge(spaceId);
    if (why == null) {
      _gated = true;
      return;
    }
    throw AnySyncNotReadyException._(
      spaceId,
      AnySyncNotReadyReason.manifestNotSynced,
      why,
    );
  }

  bool _gated = false;

  static bool _installed(Map<String, Object?> bundles) =>
      (bundles['location']! as Map)['installed'] == true &&
      (bundles['document']! as Map)['installed'] == true;

  /// The location's manifests (`{canonical, manifests, v1Present}`); a 0.1
  /// location is refused here.
  Future<Map<String, Object?>> _manifests() async {
    final Map<String, Object?> m;
    try {
      m = await _sdk(ragManifestsJob(spaceId, location.indexName));
    } on AnySyncException catch (e) {
      throw await _notSyncedAsNotReady(e) ?? e;
    }
    if (m['v1Present'] == true) throw _v1Refusal('its manifest');
    return m;
  }

  /// A fork the registry shows, or several manifests of this location:
  /// a merge folds them (0.2 design, merge).
  static bool _needsMerge(
    Map<String, Object?> bundles,
    Map<String, Object?> manifests,
  ) {
    bool losers(String k) =>
        ((bundles[k]! as Map)['losers'] as List? ?? const []).isNotEmpty;
    final ms = manifests['manifests'] as List? ?? const [];
    final canonical = manifests['canonical'] as String?;
    return losers('location') ||
        losers('document') ||
        ms.length > (canonical == null ? 0 : 1);
  }

  LocConfig _configFor(
    Map<String, Object?> bundles,
    String manifestId,
    VectorStoreBinding b,
    FilterSchema schema,
  ) {
    final loc = ((bundles['location']! as Map)['winner']! as Map)
        .cast<String, Object?>();
    final doc = ((bundles['document']! as Map)['winner']! as Map)
        .cast<String, Object?>();
    return LocConfig(
      spaceId: spaceId,
      indexName: location.indexName,
      docRoot: doc['rootId']! as String,
      manifestId: manifestId,
      tombColl: loc['tombstones']! as String,
      locRoot: loc['rootId']! as String,
      profileId: b.profile.id,
      dimension: b.profile.dimension,
      documents: b.documents.name,
      schema: schema,
    );
  }

  AnySyncException _v1Refusal(String what) => _v1RefusalOf(location, what);

  void _refuseLocalFormat() {
    if (legacyV1) throw _v1Refusal('its local index');
    final f = newerFormat;
    if (f != null) {
      throw AnySyncException(
        '${location.value}: its local index was written by a newer '
        'flutter_edge_ai_any (format $f; this version reads format '
        '${LocConfig.format}). Update the app, or delete the location\'s '
        'local index files.',
        retryable: false,
      );
    }
  }

  /// The config with the registry's winners and the canonical manifest:
  /// a fork or duplicate manifests are merged first (any device may; a
  /// reader's merge writes nothing and changes nothing). A manifest that is
  /// gone (deleteLocation elsewhere) leaves the id empty. [follower]: a
  /// pull the follower started, which skips a parked merge.
  Future<LocConfig> _reconcile(LocConfig c, {bool follower = false}) async {
    var bundles = await _readBundles();
    if (!_installed(bundles)) return c;
    // A 0.1 manifest that appeared since (a 0.1 device of the account
    // opened the same name): refused here too.
    var mans = await _manifests();
    // A parked merge re-arms after a sync round with a peer since: its
    // lastSyncedAt is read here on each follower pull, because the SDK
    // sends no status event when only lastSyncedAt moves (any-sync-sdk
    // 0.8.3 internal/syncstatus rollupsEqual), and a peer's change to an
    // existing object is exactly that case.
    if (_needsMerge(bundles, mans) && follower && _mergeParked) {
      final now = await _syncedAt();
      if (now != null && now != _parkedSyncedAt) _mergeParked = false;
    }
    if (_needsMerge(bundles, mans) && follower && _mergeParked) {
      // Parked: the same merge would fail the same way. Its error stays
      // reported; the location follows the registry's winner as below.
    } else if (_needsMerge(bundles, mans)) {
      // The baseline is read before the merge: a sync round that lands
      // while it runs counts as one after it.
      final before = await _syncedAt();
      final errors = _mine((await _merge()).errors);
      _mergeFailed = errors.isNotEmpty;
      // One permanent error parks the whole merge, transient ones with it;
      // the next sync round or app pull runs all of them again.
      _mergeParked = errors.any(_permanent);
      if (_mergeParked) _parkedSyncedAt = before;
      if (errors.isNotEmpty) {
        // Reported (locationStatus, followerEvents) and kept until a merge
        // succeeds. The location still follows the registry's winner:
        // other devices move documents there, and staying on the old roots
        // would drop them from this device's index. What failed to move
        // here is found once a merge succeeds.
        _recordError(
          '${_mergeErrorText(errors)}'
          '${_mergeParked ? '; the follower merges again after the next sync '
                    'round with a peer '
                    'or an app pull' : ''}',
        );
      }
      bundles = await _readBundles();
      mans = await _manifests();
    } else {
      _mergeFailed = false;
      _mergeParked = false;
      // Nothing to fold (a peer may have resolved what waited here).
      pendingMoves = 0;
      _resolveFailed = false;
    }
    final loc = ((bundles['location']! as Map)['winner']! as Map);
    final doc = ((bundles['document']! as Map)['winner']! as Map);
    final next = c.withRoots(
      docRoot: doc['rootId']! as String,
      locRoot: loc['rootId']! as String,
      tombColl: loc['tombstones']! as String,
      // No live manifest at all (deleteLocation on some device): the next
      // open publishes a new one. Manifests only under a losing root (the
      // merge's winner manifest not here yet): keep the one in use.
      manifestId:
          mans['canonical'] as String? ??
          (((mans['manifests'] as List?) ?? const []).isEmpty
              ? ''
              : c.manifestId),
    );
    return _sameRoots(next, c) ? c : next;
  }

  /// Folds the space's forks and duplicate manifests: a pass of rag_merge
  /// (copies and moves only), then, when that left folded manifests or
  /// emptied losers and nothing failed, the convergence gate (as a bind's)
  /// and a resolve pass that deletes them (ResolveLoser behind the
  /// consumer's own gate, as the SDK's bundles doc prescribes). A gate that
  /// did not pass or left work is tried again at most once a minute per
  /// space.
  Future<({List<_MergeError> errors, int pending})> _merge() async {
    var pass = await _mergePass(resolve: false);
    final last = account._resolveTriedAt[spaceId];
    if (pass.errors.isEmpty &&
        pass.awaiting > 0 &&
        (last == null ||
            DateTime.now().difference(last) >= debugAnyResolveRetry)) {
      // Once per space per minute (debugAnyResolveRetry), whichever location
      // runs it: the
      // gate is a sync round and runs while this core holds its lock.
      account._resolveTriedAt[spaceId] = DateTime.now();
      String? why;
      try {
        why = await account._converge(spaceId);
      } on AnySyncSuspendedException {
        rethrow;
      } on AnySyncClosedException {
        rethrow;
      } on AnySyncException catch (e) {
        why = '$e';
      }
      if (why == null) {
        pass = await _mergePass(resolve: true);
        _resolveFailed = pass.resolveErrors.isNotEmpty;
        if (pass.resolveErrors.isNotEmpty) {
          // About no location: recorded, never a reason to refuse an open.
          _recordError(
            'resolving the space\'s merged forks: '
            '${pass.resolveErrors.length} error(s), first: '
            '${pass.resolveErrors.first}',
          );
        } else if (pass.awaiting == 0) {
          // Done: a fork that comes later is resolved without waiting.
          account._resolveTriedAt.remove(spaceId);
        }
      }
    }
    pendingMoves = pass.pending;
    return (errors: pass.errors, pending: pass.pending);
  }

  /// One pass of rag_merge to its end, in bounded calls (each at most
  /// [_mergeMoves] moves).
  Future<
    ({
      List<_MergeError> errors,
      int pending,
      int awaiting,
      List<String> resolveErrors,
    })
  >
  _mergePass({required bool resolve}) async {
    final errors = <_MergeError>[];
    final resolveErrors = <String>[];
    var pending = 0, awaiting = 0;
    String? after;
    while (true) {
      debugAnyBeforeMergeLock?.call();
      final r = await account
          ._mergeLock(spaceId)
          .run(
            () => _sdk(
              ragMergeJob(
                spaceId,
                maxMoves: _mergeMoves,
                after: after,
                resolve: resolve,
              ),
            ),
          );
      mergeCalls++;
      errors.addAll([
        for (final e in r['errors'] as List? ?? const [])
          (
            code: ((e as Map)['code'] as int?) ?? AnyShimStatus.internal.code,
            loc: e['loc'] as String?,
            message: '${e['message']}',
          ),
      ]);
      resolveErrors.addAll([
        for (final e in r['resolveErrors'] as List? ?? const [])
          '${(e as Map)['message']}',
      ]);
      // Each call reports its own page: the pass's counts are the sums.
      pending += (r['pending'] as int?) ?? 0;
      awaiting += (r['awaitingResolve'] as int?) ?? 0;
      if (r['more'] == true) {
        final next = r['next'] as String?;
        if (next == null || next == after) {
          // A call that asks for more without moving its cursor would loop
          // forever.
          errors.add((
            code: AnyShimStatus.internal.code,
            loc: null,
            message: 'the merge asked for another call without progress',
          ));
          break;
        }
        after = next;
        continue;
      }
      break;
    }
    return (
      errors: errors,
      pending: pending,
      awaiting: awaiting,
      resolveErrors: resolveErrors,
    );
  }

  /// A bind merges first and refuses when the merge failed: it would pick
  /// winner roots that do not hold everything yet.
  Future<void> _mergeOrRefuse() async {
    // Errors about another location are that location's to report.
    final errors = _mine((await _merge()).errors);
    if (errors.isNotEmpty) {
      final permanent = errors.any(_permanent);
      throw AnySyncException(
        '${location.value} cannot be opened'
        '${permanent ? '' : ' yet'}: ${_mergeErrorText(errors)}',
        retryable: !permanent,
      );
    }
  }

  /// Loser documents the last merge could not move yet (locationStatus).
  int pendingMoves = 0;

  static const _mergeMoves = 50;

  /// rag_merge calls, for tests.
  int mergeCalls = 0;

  static bool _sameRoots(LocConfig a, LocConfig b) =>
      a.docRoot == b.docRoot &&
      a.locRoot == b.locRoot &&
      a.tombColl == b.tombColl &&
      a.manifestId == b.manifestId;

  /// Writes the manifest leaves this binding needs and [manifest] lacks
  /// (all of them, with `core`, when it is absent; the first publish creates
  /// the manifest object with `loc`); returns the manifest as published and
  /// its object id. A reader never writes.
  Future<(ManifestRead, String)> _publishMissing(
    LocConfig c,
    VectorStoreBinding b, {
    required ManifestRead manifest,
    bool enableText = false,
    bool readOnlyOk = false,
  }) async {
    final m = manifest;
    final ops = <Map<String, Object?>>[];
    final create = c.manifestId.isEmpty;
    final core = [...m.coreLeaves];
    if (!m.present) {
      ops.add(coreOp(c.documents));
      core.add(c.documents);
    }
    final fields = <FieldLeaf>[...m.fields];
    for (final f in c.schema.fields) {
      final leaf = FieldLeaf(f.name, f.type.name);
      if (!m.fields.any((x) => x.key == leaf.key)) {
        ops.add({'xkey': 'fields', 'leaf': leaf.key, 'value': leaf.toJson()});
        fields.add(leaf);
      }
    }
    final profiles = <ProfileLeaf>[...m.profiles];
    final mine = ProfileLeaf(b.profile.id, b.profile.dimension, c.documents);
    if (!m.profiles.any((p) => p.key == mine.key)) {
      ops.add({'xkey': 'profiles', 'leaf': mine.key, 'value': mine.toJson()});
      profiles.add(mine);
    }
    if (enableText && !m.textSearch) ops.add(textSearchOp);
    if (ops.isEmpty) return (m, c.manifestId);
    String id;
    try {
      // The first publish creates the manifest: a created object found by
      // its loc (0.1 derived it; a derived object can never be deleted).
      // Two devices that create it at once make two; the canonical one is
      // the smaller id and a merge copies the other into it.
      final r = await _sdkWrite(
        patchJob(
          spaceId,
          create
              ? {
                  'create': {'type': c.locRoot},
                }
              : {'id': c.manifestId},
          [
            if (create) {'xkey': 'loc', 'value': c.indexName},
            ...ops,
          ],
        ),
      );
      id = r['id']! as String;
      _cannotPublish = false;
    } on AnySyncReadOnlyException catch (e) {
      if (readOnlyOk) {
        _cannotPublish = c.manifestId.isEmpty;
        return (m, c.manifestId);
      }
      throw AnySyncReadOnlyException._(
        '${location.value} needs manifest entries this account cannot write'
        ' (${e.message})',
      );
    }
    return (
      ManifestRead(
        coreLeaves: core..sort(),
        coreNewerFormat: m.coreNewerFormat,
        fields: fields,
        profiles: profiles,
        textSearch: m.textSearch || enableText,
        ignoredLeaves: m.ignoredLeaves,
      ),
      id,
    );
  }

  // ------------------------------------------------------------ follower

  void _startFollower() {
    if (_closed) return;
    _following = true;
  }

  void stopFollower() {
    _following = false;
    _debounce?.cancel();
    _debounce = null;
    _retry?.cancel();
    _retry = null;
  }

  /// Its space has loaded: a retry pending from the load's time is dropped
  /// (it would only answer later), and the follower pulls.
  void _wakeAfterLoad() {
    if (!_following || _closed) return;
    _retry?.cancel();
    _retry = null;
    _failures = 0;
    onChange();
  }

  /// A change event: pull after 200 ms of quiet (design §4.1).
  void onChange() {
    // A failing follower waits for its backoff timer (D-R11).
    if (!_following || _closed || _retry != null) return;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 200), () {
      _debounce = null;
      if (account._state != AnySyncAccountState.open) return;
      _background();
    });
  }

  /// A background pull: a failure is recorded, reported on followerEvents
  /// and retried with backoff (1 s doubling to 60 s), never thrown (D2).
  Future<void> _background() async {
    if (_closed || !_following) return;
    // The space is loading (a debounce or a retry timer set before the
    // load began): its load wakes the follower when it ends.
    if (account._spaceLoading(spaceId)) return;
    final epoch = account._epoch;
    try {
      await pull(follower: true);
      _failures = 0;
      _retry?.cancel();
      _retry = null;
      _clearError();
    } catch (e) {
      if (account._state != AnySyncAccountState.open ||
          account._epoch != epoch ||
          e is AnySyncSuspendedException ||
          e is AnySyncClosedException) {
        // The account went to the background or closed under this pull
        // (also when it was resumed before the error got here): not a
        // failure, and no backoff, so resume's wake pulls at once.
        return;
      }
      if (e is _V1Refusal) {
        // A 0.1 location: no retry changes that, so no backoff loop. An
        // app's pull (which restarts the follower when it succeeds) or a
        // reopen asks again. Any other error keeps the follower going.
        _recordError('follower stopped: $e');
        stopFollower();
        return;
      }
      _recordError('$e');
      _failures++;
      _retry?.cancel();
      final n = _failures > 7 ? 7 : _failures;
      final ms = debugFollowerBackoffBase.inMilliseconds * (1 << (n - 1));
      _retry = Timer(Duration(milliseconds: ms > 60000 ? 60000 : ms), () {
        _retry = null;
        if (account._state == AnySyncAccountState.open) _background();
      });
    }
  }

  /// The catch-up after open: its failure is the follower's, not the
  /// open's (D2); it is recorded and retried.
  Future<void> _catchUp() => _background();

  /// An app's pull (pull, syncNow): its error is the app's; its success
  /// clears the follower's error and backoff (D-R11).
  Future<AnySyncPull> manualPull() async {
    final r = await pull();
    // The pull loaded the space: a background load waiting to retry goes.
    account._spaceLoaded(spaceId);
    // A follower a 0.1 refusal stopped goes again once a pull succeeds.
    _startFollower();
    _failures = 0;
    _retry?.cancel();
    _retry = null;
    _clearError();
    return r;
  }

  /// One pull (design §3): follower pages until the feed is exhausted,
  /// rebuilding when the generation moved, then the supersede deletes that
  /// became safe. [follower]: the follower started it (a parked merge is
  /// skipped); an app's pull merges again.
  Future<AnySyncPull> pull({bool follower = false}) => _lock.run(() async {
    final c0 = cfg;
    if (c0 == null || binding == null || _closed) return AnySyncPull._();
    var result = AnySyncPull._();
    // Fold a fork or a duplicate manifest first, and follow the winners.
    final c = await _reconcile(c0, follower: follower);
    if (!_sameRoots(c, c0)) {
      await _idx(
        setStatesJob(handle, {
          'cfg': jsonEncode(c.toJson()),
          'needsRebuild': '1',
        }),
      );
      cfg = c;
      result = (await _rebuildLocked())._plus(PageOutcome());
    }
    _rejectedInLastPull = false;
    var readTombstones = true;
    var extra = <String>[];
    var rounds = 0;
    while (true) {
      if (++rounds > 10000) {
        throw StateError('${location.value}: the follower does not settle');
      }
      final fs = await _idx(followStateJob(handle));
      final cursor = parseCursor(fs.cursorRaw);
      final (o, more) = await _sdk(
        pullStepJob(
          c,
          handle,
          fromSeq: cursor?.seq ?? 0,
          cursorRaw: fs.cursorRaw,
          clearRaw: fs.clearRaw,
          tombSeq: fs.tombSeq,
          readTombstones: readTombstones,
          extraIds: extra,
          nowMs: account._nowMs(),
        ),
      );
      if (o.needRebuild) {
        result = (await _rebuildLocked())._plus(PageOutcome());
        readTombstones = true;
        extra = [];
        continue;
      }
      if (o.casMiss) continue;
      if (o.needObjects.isNotEmpty) {
        if (o.needObjects.every(extra.contains)) {
          throw StateError(
            '${location.value}: objects ${o.needObjects} cannot be read',
          );
        }
        extra = {...extra, ...o.needObjects}.toList();
        continue;
      }
      result = result._plus(o);
      _reportRejected(o);
      readTombstones = false;
      extra = [];
      if (!more) break;
    }
    await _sweepSupersede(c);
    return result;
  });

  /// Runs the supersede deletes whose new object a peer acknowledged
  /// (design §2.2 step 6). Best effort: what fails waits for the next pull.
  Future<int> _sweepSupersede(LocConfig c) async {
    final plan = await _idx(supersedeListJob(handle));
    // Objects no longer waiting (deleted elsewhere, their entry dropped by a
    // pull) are no longer failing either.
    _supersedeFailing.retainAll({for (final (old, _) in plan) old});
    if (_supersedeFailing.isEmpty) lastSupersedeError = null;
    if (plan.isEmpty) return 0;
    final done = <String>[];
    for (final (old, fresh) in plan) {
      try {
        final state = await _sdk(objectSyncStateJob(spaceId, fresh));
        if (state != 'synced' &&
            !debugEngineMutations.contains('supersedeBeforeSync')) {
          continue;
        }
        await _sdk(deleteObjectJob(spaceId, old));
        done.add('s/$old');
        _supersedeFailing.remove(old);
      } on AnySyncException catch (e) {
        if (_isStatus(e, AnyShimStatus.deleted) ||
            _isStatus(e, AnyShimStatus.notFound)) {
          done.add('s/$old');
          _supersedeFailing.remove(old);
        } else {
          _supersedeFailing.add(old);
          lastSupersedeError = e.message;
        }
      }
    }
    if (done.isNotEmpty) await _idx(dropStateJob(handle, done));
    return done.length;
  }

  /// Rebuild (design §3): anchor, page the document type into a shadow,
  /// replay the feed from the anchor, swap. Runs under the lock.
  Future<AnySyncPull> _rebuildLocked() async {
    final c = cfg!;
    final since = account._nowMs();
    await _idx(markRebuildingJob(handle, since));
    // The winners the last attempt could not read; null when it restarted
    // because the generation moved (D3-5).
    List<String>? unreadable;
    for (var attempt = 0; attempt < 5; attempt++) {
      unreadable = null;
      await _idx(beginShadowJob(handle));
      await _sdk(rebuildManifestJob(c, handle, nowMs: account._nowMs()));
      String? after;
      String? gen;
      int? anchor;
      var moved = false;
      do {
        final p = await _sdk(
          rebuildPageJob(c, handle, after: after, nowMs: account._nowMs()),
        );
        // A page that could not read the winners it needs: never swap with
        // keys missing; this attempt starts again (D-R2).
        _reportRejected(p.outcome);
        if (p.outcome.needObjects.isNotEmpty) {
          unreadable = p.outcome.needObjects;
          moved = true;
          break;
        }
        if (anchor == null) {
          gen = p.generation;
          anchor = p.anchor;
        } else if (p.generation != gen) {
          moved = true;
          break;
        }
        after = p.next;
      } while (after != null);
      if (moved || anchor == null) continue;
      final (hwGen, hw) = await _sdk(feedHeadJob(spaceId));
      if (hwGen != gen) continue;
      int seq = anchor;
      var extra = <String>[];
      while (seq < hw) {
        final s = await _sdk(
          replayStepJob(
            c,
            handle,
            fromSeq: seq,
            extraIds: extra,
            nowMs: account._nowMs(),
          ),
        );
        if (s.generation != gen) {
          moved = true;
          break;
        }
        _reportRejected(s.outcome);
        if (s.outcome.needObjects.isNotEmpty) {
          if (s.outcome.needObjects.every(extra.contains)) {
            unreadable = s.outcome.needObjects;
            moved = true; // restart the attempt (D-R2)
            break;
          }
          extra = {...extra, ...s.outcome.needObjects}.toList();
          continue;
        }
        extra = [];
        if (s.toSeq <= seq) break;
        seq = s.toSeq;
      }
      if (moved) continue;
      await _idx(carryOwnJob(handle));
      await _idx(swapShadowJob(handle, gen, seq > hw ? seq : hw));
      orphanGenerations++;
      _gc();
      return AnySyncPull._()._rebuilt();
    }
    // Each attempt began a shadow; they are orphans now.
    orphanGenerations++;
    _gc();
    if (unreadable != null) {
      throw AnySyncException(
        '${location.value}: a rebuild could not complete: objects '
        '$unreadable cannot be read',
        retryable: true,
      );
    }
    throw AnySyncException(
      '${location.value}: the space generation kept moving during a rebuild',
      retryable: true,
    );
  }

  /// Vectors the index refused in a page are the follower's error (D-R1),
  /// also during a rebuild or replay (D3-9).
  void _reportRejected(PageOutcome o) {
    if (o.rejected.isEmpty) return;
    _rejectedInLastPull = true;
    // A merge error stays the one reported until a merge succeeds.
    if (_mergeFailed || _resolveFailed) return;
    _recordError(
      'the index refused vectors of ${o.rejected.length} object(s): '
      '${o.rejected.values.first}',
    );
  }

  // --------------------------------------------------------------- writes

  Future<Never> _refused(WriteRefused w, StackTrace st) async {
    if (w.reason == 'firstPullPending') {
      Error.throwWithStackTrace(
        AnySyncNotReadyException._(
          spaceId,
          AnySyncNotReadyReason.firstPullPending,
          'this local index has not caught up with the space yet',
        ),
        st,
      );
    }
    final j = (jsonDecode(w.detail ?? '{}') as Map).cast<String, Object?>();
    // As everywhere: a failed count never replaces the conflict.
    final conflicting = await _conflictingDocuments();
    Error.throwWithStackTrace(
      AnySyncConflictException._(
        AnySyncManifest._fromJson({...j, 'present': true}),
        conflicting,
        [for (final r in (j['reasons'] as List? ?? const [])) r as String],
      ),
      st,
    );
  }

  Future<T> _write<T>(Future<T> Function(LocConfig c) body) {
    requireCfg();
    account._checkOpen();
    return _lock.run(() async {
      // Read under the lock: a pull queued before this write may have
      // moved the location to other roots or another manifest.
      final c = requireCfg();
      try {
        return await body(c);
      } on WriteRefused catch (w, st) {
        return _refused(w, st);
      }
    });
  }

  /// Add or update (design §2.2): S1, else copy-on-write.
  Future<void> add({
    required String key,
    required String content,
    required Float32List vector,
    required String? meta,
  }) => _write((c) async {
    // A document added with no manifest would bring a deleted location's
    // documents back with nothing to describe them.
    _requireManifest(c);
    final ch = sha256Hex(content);
    final mh = metaHash(meta);
    final plan = await _idx(planAddJob(handle, key, ch, mh));
    final leaf = LeafValue.encode(vector, ch);
    if (plan.plan == AddPlan.noop) return;
    if (plan.plan == AddPlan.leafOnly) {
      final id = plan.objectId!;
      var patched = false;
      try {
        await _sdkWrite(
          patchJob(
            spaceId,
            {'id': id},
            [
              {'xkey': 'vecs', 'leaf': c.profileKey, 'value': leaf},
            ],
          ),
        );
        patched = true;
      } on AnySyncException catch (e) {
        // The winner was deleted meanwhile: the caller asked to add.
        if (!_isStatus(e, AnyShimStatus.deleted)) rethrow;
      }
      if (patched) {
        // The leaf is in the space now: a local failure is committed (D12).
        bool applied;
        try {
          applied = await _idx(applyLeafJob(handle, c, key, id, ch, vector));
        } catch (e) {
          throw AnySyncCommittedException._(key, null, id, e);
        }
        if (!applied) {
          throw AnySyncCommittedException._(
            key,
            null,
            id,
            StateError('the object stopped being the visible winner'),
          );
        }
        return;
      }
    }
    final rev = await _idx(allocateWriteRevJob(handle, account._nowMs()));
    final doc = DocValue.encode(
      loc: c.indexName,
      key: key,
      rev: rev,
      mod: c.documents,
      content: content,
      meta: meta,
    );
    final created = await _sdkWrite(
      patchJob(
        spaceId,
        {
          'create': {'type': c.docRoot},
        },
        [
          {'xkey': 'doc', 'value': doc},
          {'xkey': 'vecs', 'leaf': c.profileKey, 'value': leaf},
        ],
      ),
    );
    final id = created['id']! as String;
    try {
      await _idx(
        applyOwnAddJob(
          handle,
          c,
          key: key,
          objectId: id,
          rev: rev,
          content: content,
          meta: meta,
          vector: vector,
          nowMs: account._nowMs(),
        ),
      );
    } catch (e) {
      throw AnySyncCommittedException._(key, rev, id, e);
    }
    if (!account._writeDisplayBody) return;
    try {
      await _sdk(setBodyJob(spaceId, id, content));
    } on Object catch (e) {
      // Best effort, but recorded: compact() repairs what is marked, so a
      // mark that fails is reported, not dropped (D18).
      print(
        'flutter_edge_ai_any: the editor body of $id ($key) was not '
        'written: $e',
      );
      try {
        await _idx(markBlankBodyJob(handle, id, key));
      } catch (e) {
        throw AnySyncCommittedException._(key, rev, id, e);
      }
    }
  });

  /// With no manifest (the location was deleted on another device while
  /// this store was open) a write has nowhere to go: tombstones live on the
  /// manifest, and a new document would bring the deleted location back
  /// undescribed. Opening the location again publishes it.
  void _requireManifest(LocConfig c) {
    if (c.manifestId.isEmpty && _cannotPublish) {
      // Reopening cannot publish it either: this member cannot write.
      throw AnySyncReadOnlyException._(
        '${location.value} has no manifest and this account cannot publish one',
      );
    }
    if (c.manifestId.isEmpty) {
      throw AnySyncException(
        '${location.value} was deleted on another device: close and reopen '
        'it to publish it again before writing to it.',
        retryable: true,
      );
    }
  }

  /// Remove (design §2.3): a tombstone rev, then the local delete, then
  /// this device's older objects of the key.
  Future<void> remove(String key) => _write((c) async {
    _requireManifest(c);
    final rev = await _idx(allocateWriteRevJob(handle, account._nowMs()));
    await _sdkWrite(
      recordsModifyJob(spaceId, c.manifestId, c.tombColl, [
        {
          'id': sha256Hex(key),
          'set': {'key': key},
          'addToSet': {'revs': rev},
        },
      ]),
    );
    final List<String> doomed;
    try {
      doomed = await _idx(applyRemoveJob(handle, key, rev));
    } catch (e) {
      throw AnySyncCommittedException._(key, rev, c.manifestId, e);
    }
    await _deleteQuietly(doomed);
  });

  /// Clear (design §2.3): a clear rev, one local transaction, then the
  /// mapped objects below it.
  Future<void> clear() => _write((c) async {
    _requireManifest(c);
    final rev = await _idx(allocateWriteRevJob(handle, account._nowMs()));
    await _sdkWrite(
      recordsModifyJob(spaceId, c.manifestId, c.tombColl, [
        {
          'id': clearRecordId,
          'addToSet': {'revs': rev},
        },
      ]),
    );
    final List<String> doomed;
    try {
      doomed = await _idx(applyClearJob(handle, rev, account._nowMs()));
    } catch (e) {
      throw AnySyncCommittedException._('', rev, c.manifestId, e);
    }
    await _deleteQuietly(doomed);
  });

  Future<void> _deleteQuietly(List<String> ids) async {
    for (final id in ids) {
      try {
        await _sdk(deleteObjectJob(spaceId, id));
      } on AnySyncException {
        // compact() deletes what is left.
      }
    }
  }

  /// writeMissingVectors (design §1 Vector writes).
  Future<_Tally> writeVectors(List<AnySyncVectorItem> items) => _write((
    c,
  ) async {
    final t = _Tally();
    for (final it in items) {
      final item = it.item;
      final v = it.vector;
      if (v.length != c.dimension) {
        t.failed.add(
          AnySyncVectorFailure._(
            item.key,
            'dimension ${v.length}, the location is ${c.dimension}',
          ),
        );
        continue;
      }
      final problem = vectorProblem(v);
      if (problem != null) {
        t.failed.add(AnySyncVectorFailure._(item.key, problem));
        continue;
      }
      final check = await _idx(
        checkLeafJob(handle, item.key, item._objectId, item.contentHash),
      );
      switch (check) {
        case LeafCheck.changed:
          t.changed++;
          continue;
        case LeafCheck.gone:
          t.gone++;
          continue;
        case LeafCheck.newerFormat:
          t.newer++;
          continue;
        case LeafCheck.write:
          break;
      }
      try {
        await _sdkWrite(
          patchJob(
            spaceId,
            {'id': item._objectId},
            [
              {
                'xkey': 'vecs',
                'leaf': c.profileKey,
                'value': LeafValue.encode(v, item.contentHash),
              },
            ],
          ),
        );
      } on AnySyncSuspendedException {
        rethrow;
      } on AnySyncClosedException {
        rethrow;
      } on AnySyncException catch (e) {
        if (_isStatus(e, AnyShimStatus.deleted)) {
          t.gone++;
        } else {
          t.failed.add(AnySyncVectorFailure._(item.key, e.message));
        }
        continue;
      }
      // The leaf is in the space now: a local failure is committed (D12).
      bool ok;
      try {
        ok = await _idx(
          applyLeafJob(
            handle,
            c,
            item.key,
            item._objectId,
            item.contentHash,
            v,
          ),
        );
      } catch (e) {
        throw AnySyncCommittedException._(item.key, null, item._objectId, e);
      }
      if (ok) {
        t.written++;
      } else {
        t.failed.add(
          AnySyncVectorFailure._(
            item.key,
            'committed to the space; the local index takes it at the next '
            'pull',
          ),
        );
      }
    }
    return t;
  });

  // ------------------------------------------------------------ reading

  Future<AnySyncMissingVectors> missing(String? after, int limit) async {
    final c = requireCfg();
    final page = await _read(readMissingJob(handle, after, limit));
    final modality = _modality(c.documents) ?? EmbeddingModality.text;
    return AnySyncMissingVectors._(
      List.unmodifiable([
        for (final m in page.items)
          AnySyncMissingVector._(
            key: m['key']! as String,
            content: m['content']! as String,
            meta: m['meta'] as String?,
            contentHash: m['ch']! as String,
            modality: modality,
            objectId: m['objectId']! as String,
          ),
      ]),
      page.next,
    );
  }

  Future<AnySyncLocationStatus> status() async {
    final now = account._nowMs();
    final j = await _read(readStatusJob(handle, now));
    return AnySyncLocationStatus._fromJson(
      j,
      now,
      followerError: lastFollowerError,
      followerErrorAt: lastFollowerErrorAt,
      orphanGenerations: orphanGenerations,
      lastGcError: lastGcError,
      supersedeErrors: _supersedeFailing.length,
      lastSupersedeError: lastSupersedeError,
      eventsDownSince: account._eventsDownSince,
      eventsDownError: account._eventsDownError,
      pendingMoves: pendingMoves,
    );
  }

  /// compact (design §2.4), then a pull, so the totals reflect its deletes.
  Future<AnySyncCompaction> compact() async {
    final r = await _compact();
    await _catchUp();
    return r;
  }

  Future<AnySyncCompaction> _compact() => _write((c) async {
    final plan = await _idx(planCompactionJob(handle));
    var deleted = 0;
    var failed = 0;
    for (final id in plan.dominated) {
      try {
        await _sdk(deleteObjectJob(spaceId, id));
        deleted++;
      } on AnySyncReadOnlyException {
        rethrow;
      } on AnySyncException catch (e) {
        if (_isStatus(e, AnyShimStatus.refused) &&
            e.message.contains('read-only')) {
          rethrow;
        }
        failed++;
      }
    }
    final superseded = await _sweepSupersede(c);
    var repaired = 0;
    final fixed = <String>[];
    // An object no row shows keeps its mark: it may be the winner again
    // (D-R12); its mark goes with the object.
    // With display bodies off no body is written, repairs included; the
    // marks stay for an open that turns them on.
    for (final (id, key)
        in account._writeDisplayBody
            ? plan.blank
            : const <(String, String)>[]) {
      final row = await _idx(getRowJob(handle, key));
      final content = row?['text'] as String?;
      if (content == null) continue;
      try {
        await _sdk(setBodyJob(spaceId, id, content));
        repaired++;
        fixed.add('b/$id');
      } on AnySyncException {
        failed++;
      }
    }
    if (fixed.isNotEmpty) await _idx(dropStateJob(handle, fixed));
    return AnySyncCompaction._(
      deleted: deleted,
      failed: failed,
      supersedeDeletesRun: superseded,
      bodiesRepaired: repaired,
    );
  });
}

/// A location flutter_edge_ai_any 0.1 wrote: 0.2 neither opens nor
/// migrates it.
AnySyncException _v1RefusalOf(AnySyncLocation location, String what) =>
    _V1Refusal(
      '${location.value} was written by flutter_edge_ai_any 0.1 '
      '(flutter_edge_ai.rag.location/v1), detected by $what; 0.2 cannot open '
      'it and does not migrate it. Use a new location (another index name or '
      'space).',
    );

/// One object a merge could not fold (any_shim.h rag_merge errors).
typedef _MergeError = ({int code, String? loc, String message});

/// The 0.1 refusal, told apart from other non-retryable errors: only it
/// stops the follower.
final class _V1Refusal extends AnySyncException {
  const _V1Refusal(super.message) : super(retryable: false);

  /// An app sees the public type, not this private marker.
  @override
  String toString() => 'AnySyncException: $message';
}
