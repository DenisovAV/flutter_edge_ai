part of 'any_sync.dart';

// The DNS-SD service type rule (RFC 6335 §5.1 length, the subset Apple's
// dns_sd accepts: it refuses a hyphen first or last, measured on macOS;
// the shim's own check on Apple is looser and runs after this one).
final _serviceType = RegExp(r'^_[a-z0-9](?:[a-z0-9-]{0,13}[a-z0-9])?\._tcp$');

/// One any-sync account on this device: its SDK instance, its local index
/// files, and every location this process opened in it (design §1, §4).
///
/// Runs on three isolates of its own (SDK, index, events); nothing here
/// blocks the caller's isolate. Open it once per data directory per process.
@experimental
final class AnySyncAccount {
  AnySyncAccount._(
    this._native,
    this._rt,
    this._options,
    this._dataDirectory,
    this._indexDirectory,
    this._keyHex,
    this._spaceOpenWait,
    this._previousInstanceWait,
    this._writeDisplayBody,
  );

  final AnyNative _native;
  final AnyRuntime _rt;
  final Map<String, Object?> _options;
  final String _dataDirectory;
  final String _indexDirectory;
  final String? _keyHex;
  final Duration _spaceOpenWait;
  final Duration _previousInstanceWait;
  final bool _writeDisplayBody;

  int? _handle;
  AnySyncAccountState _state = AnySyncAccountState.open;
  final _lifecycle = _Mutex();

  /// Bumped by suspend and close: an SDK call that fails with "closed"
  /// across a bump was cancelled by it.
  int _epoch = 0;

  final _cores = <String, _LocationCore>{};
  final _coreOpens = <String, Future<_LocationCore>>{};
  final _closingCores = <String, Future<void>>{};
  final _watched = <String>{};
  final _status = StreamController<AnySyncStatus>.broadcast();
  final _follower = StreamController<AnySyncFollowerEvent>.broadcast();
  StreamSubscription<Map<String, Object?>>? _events;

  /// Data and index directories open in this isolate.
  static final _openDataDirs = <String>{};
  static final _openIndexDirs = <String>{};

  /// A new 12-word BIP-39 mnemonic. Persisting it is the app's job
  /// (Keychain / Keystore).
  static Future<String> newMnemonic() => _nativeLayer().newMnemonic();

  /// A new device key, hex. One per install; store it "this device only":
  /// a restored key is a second writer.
  static Future<String> newDeviceKey() => _nativeLayer().newDeviceKey();

  /// Opens the account.
  ///
  /// [indexDirectory] holds the local index files of every location (derived
  /// data: deleting it costs a re-download, never data); one per account.
  /// [localEncryptionKey] (exactly 32 bytes) encrypts those files.
  /// [spaceOpenWait] bounds how long opening a location waits for its space
  /// to load. [previousInstanceWait] bounds the wait for a previous instance
  /// (a hot restart) to let go of the directories. [writeDisplayBody]
  /// also writes each document's text as an editor body, which the `any`
  /// app shows; the body format is `any`'s own and changes without notice,
  /// so it is off by default. The index never reads it.
  ///
  /// Throws [UnsupportedError] on the web, [ArgumentError] for a key of
  /// another length, [AnySyncBusyException] when the directories are held.
  static Future<AnySyncAccount> open({
    required String dataDirectory,
    required String indexDirectory,
    required String mnemonic,
    required String deviceKey,
    required String nodeConfYaml,
    Uint8List? localEncryptionKey,
    AnySyncP2p p2p = const AnySyncP2p.lan(),
    Duration spaceOpenWait = const Duration(seconds: 10),
    Duration previousInstanceWait = const Duration(seconds: 15),
    bool writeDisplayBody = false,
  }) async {
    final native = _nativeLayer();
    if (!native.supported) {
      throw UnsupportedError(
        'flutter_edge_ai_any has no web implementation: any-sync needs '
        'native transports and storage.',
      );
    }
    final service = p2p.serviceName;
    if (service != null && !_serviceType.hasMatch(service)) {
      throw ArgumentError.value(
        service,
        'serviceName',
        'must be a DNS-SD service type: "_" + 1-15 of a-z, 0-9, "-", '
            'not starting or ending with "-", + "._tcp" (Apple refuses any '
            'other, so such a device could not '
            "see the account's iPhones and Macs)",
      );
    }
    if (localEncryptionKey != null && localEncryptionKey.length != 32) {
      throw ArgumentError.value(
        localEncryptionKey.length,
        'localEncryptionKey',
        'must be exactly 32 bytes',
      );
    }
    final data = absolutePath(dataDirectory);
    final index = absolutePath(indexDirectory);
    if (data == index) {
      throw ArgumentError.value(
        indexDirectory,
        'indexDirectory',
        'must differ from dataDirectory',
      );
    }
    if (_openDataDirs.contains(data) || _openIndexDirs.contains(index)) {
      throw AnySyncBusyException._(
        AnySyncBusyReason.alreadyOpenInProcess,
        'an account on $data or $index is already open in this process',
      );
    }
    ensureDirectory(data);
    ensureDirectory(index);
    final options = <String, Object?>{
      'dataDir': data,
      'indexDir': index,
      'ownerToken': ownerToken(),
      'mnemonic': mnemonic,
      'deviceKeyHex': deviceKey,
      'nodeConfYaml': nodeConfYaml,
      'p2p': p2p._toJson(),
      if (debugNativeLogLevel != null) 'logLevel': debugNativeLogLevel,
    };
    _openDataDirs.add(data);
    _openIndexDirs.add(index);
    final AnyRuntime rt;
    try {
      rt = await native.start();
    } catch (_) {
      _openDataDirs.remove(data);
      _openIndexDirs.remove(index);
      rethrow;
    }
    final account = AnySyncAccount._(
      native,
      rt,
      options,
      data,
      index,
      localEncryptionKey == null ? null : _hex(localEncryptionKey),
      spaceOpenWait,
      previousInstanceWait,
      writeDisplayBody,
    );
    try {
      await account._openNative();
    } catch (_) {
      _openDataDirs.remove(data);
      _openIndexDirs.remove(index);
      account._state = AnySyncAccountState.closed;
      await rt.dispose();
      rethrow;
    }
    return account;
  }

  static String _hex(Uint8List b) =>
      [for (final x in b) x.toRadixString(16).padLeft(2, '0')].join();

  Future<void> _openNative() async {
    final handle = await _retryBusy(
      'the account directory',
      () => _rt.sdk(openAccountJob(_options)),
      refusedMeansHeld: false,
    );
    _handle = handle;
    _rt.attachAccount(this, handle);
    _startEvents(handle);
  }

  /// Runs [open], retrying while native says busy, up to
  /// previousInstanceWait (design §4.3, owner token).
  ///
  /// Native answers REFUSED for a directory or file this isolate group
  /// already holds (the same owner token): that is
  /// [AnySyncBusyReason.alreadyOpenInProcess], not worth a retry. The
  /// account open also refuses the production network with REFUSED, so
  /// there only a message naming an open counts.
  Future<T> _retryBusy<T>(
    String what,
    Future<T> Function() open, {
    required bool refusedMeansHeld,
  }) async {
    final deadline = DateTime.now().add(_previousInstanceWait);
    while (true) {
      try {
        return await open();
      } on AnyShimException catch (e) {
        if (e.status == AnyShimStatus.refused &&
            e.message.contains('failed to close')) {
          // The previous instance's close failed natively: the directory
          // is poisoned until the app restarts (never a second writer).
          throw AnySyncBusyException._(
            AnySyncBusyReason.previousInstanceFailed,
            '$what: ${e.message}',
            cause: e,
          );
        }
        if (e.status == AnyShimStatus.refused &&
            (refusedMeansHeld || e.message.contains('already open'))) {
          throw AnySyncBusyException._(
            AnySyncBusyReason.alreadyOpenInProcess,
            '$what: ${e.message}',
            cause: e,
          );
        }
        if (e.status != AnyShimStatus.busy) {
          throw _mapShim(e, index: refusedMeansHeld);
        }
        if (DateTime.now().isAfter(deadline)) {
          throw AnySyncBusyException._(
            _busyReason(e),
            '$what is still held after ${_previousInstanceWait.inSeconds} s: '
            '${e.message}',
            cause: e,
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
  }

  /// The time this account allocates revs with (a test may skew it).
  int _nowMs() =>
      DateTime.now().millisecondsSinceEpoch +
      (debugAccountClockSkewMs[_dataDirectory] ?? 0);

  /// Starts the events poller and registers the watches of a fresh native
  /// account (open or resume). A restart pending for the previous native
  /// account is dropped (D3-1).
  void _startEvents(int handle) {
    _pollerTimer?.cancel();
    _pollerTimer = null;
    _pollerFailures = 0;
    _startPoller(handle);
    _watchSyncStatus(handle);
    // The locations' watches: none on an open (no location yet); after a
    // resume once their spaces have loaded (_loadSpace).
    _watched.clear();
  }

  /// Only the poller: native watches belong to the account handle and
  /// outlive a poller (D-R6).
  void _startPoller(int handle) {
    _pollerStartedAt = DateTime.now();
    _events = _rt
        .events(handle)
        .listen(
          (e) {
            // A poller that polled successfully (its one-time ready
            // message) or delivers is up again (D3-1). Only a delivered
            // event resets the restart backoff: a poller that is ready and
            // then fails at once keeps backing off.
            if (e['kind'] != pollerReadyEvent['kind']) _pollerFailures = 0;
            if (_pollerDown) {
              _pollerDown = false;
              _maybeEventsUp();
            }
            _onEvent(e);
          },
          onError: (Object e) => _pollerEnded(handle, '$e'),
          onDone: () => _pollerEnded(handle, 'the events poller ended'),
        );
  }

  int _pollerFailures = 0;
  DateTime? _pollerStartedAt;
  Timer? _pollerTimer;
  bool _pollerDown = false;
  bool _statusWatchDown = false;
  int _statusWatchFailures = 0;
  Timer? _statusWatchTimer;

  /// Since when, and why, this account's events are down (the poller, or
  /// the sync status watch): sticky until they work again, never cleared
  /// by a pull (D3-1, D3-6).
  DateTime? _eventsDownSince;
  String? _eventsDownError;

  static Duration _backoff(int failures) {
    final base = debugEventsBackoffBase;
    final n = failures < 1 ? 1 : failures;
    final ms = base.inMilliseconds * (1 << (n - 1 > 16 ? 16 : n - 1));
    return Duration(milliseconds: ms > 60000 ? 60000 : ms);
  }

  void _setEventsDown(String why) {
    _eventsDownSince ??= DateTime.now();
    _eventsDownError = why;
    _emitAccount();
  }

  void _maybeEventsUp() {
    if (_pollerDown || _statusWatchDown || _eventsDownSince == null) return;
    _eventsDownSince = null;
    _eventsDownError = null;
    _emitAccount();
  }

  void _emitAccount() {
    if (_follower.isClosed) return;
    final error = _eventsDownError;
    _follower.add(
      AnySyncFollowerEvent._(
        null,
        error == null ? null : 'events down: $error',
        _eventsDownSince ?? DateTime.now(),
        error == null,
      ),
    );
  }

  /// The one restart path of the poller (D-R6, D3-1): at most one pending
  /// timer; never gives up; the delay doubles from 1 s to 60 s and starts
  /// over once a poller delivered or ran 60 s.
  void _pollerEnded(int handle, String why) {
    if (_handle != handle || _state == AnySyncAccountState.closed) return;
    if (_pollerTimer != null) return;
    final started = _pollerStartedAt;
    if (started != null &&
        DateTime.now().difference(started) >= const Duration(seconds: 60)) {
      _pollerFailures = 0;
    }
    _pollerFailures++;
    _pollerDown = true;
    _setEventsDown(why);
    _pollerTimer = Timer(_backoff(_pollerFailures), () {
      _pollerTimer = null;
      if (_handle != handle || _state != AnySyncAccountState.open) return;
      _events?.cancel();
      _startPoller(handle);
      for (final core in _cores.values) {
        core.onChange();
      }
    });
  }

  /// The sync status watch: a failure is the account's events being down,
  /// retried with backoff like a change watch (D3-6).
  void _watchSyncStatus(int handle) {
    _statusWatchTimer?.cancel();
    _statusWatchTimer = null;
    _rt
        .sdk(watchSyncStatusJob())
        .then((_) {
          _statusWatchFailures = 0;
          if (_statusWatchDown) {
            _statusWatchDown = false;
            _maybeEventsUp();
          }
          return 0;
        })
        .catchError((Object e) {
          if (_handle != handle || _state != AnySyncAccountState.open) {
            return 0;
          }
          _statusWatchDown = true;
          _setEventsDown('watching sync status failed: $e');
          _statusWatchTimer = Timer(_backoff(++_statusWatchFailures), () {
            _statusWatchTimer = null;
            if (_handle == handle && _state == AnySyncAccountState.open) {
              _watchSyncStatus(handle);
            }
          });
          return 0;
        });
  }

  final _watchRetries = <String, int>{};
  final _watchTimers = <String, Timer>{};

  /// A change watch for [spaceId] while a location of it is open, once
  /// its space has loaded ([_loadSpace]). A failure is the affected
  /// followers' error, retried with backoff (D-R7), not recorded while
  /// suspended or closed (D3-9) or when it came from an earlier native
  /// account; a watch that comes back after a failure lets the followers
  /// catch up (D3-8).
  void _watch(String spaceId) {
    final handle = _handle;
    if (handle == null || _state == AnySyncAccountState.closed) return;
    if (!_cores.values.any((c) => c.location.spaceId == spaceId)) return;
    // A load of this space still runs: a watch would be refused (the
    // space is loading); the load registers it when it ends.
    if (_spaceLoading(spaceId)) return;
    if (!_watched.add(spaceId)) return;
    _rt
        .sdk(watchChangesJob(spaceId))
        .then((_) {
          final failed = _watchRetries.remove(spaceId) != null;
          if (failed) {
            for (final core in _cores.values) {
              if (core.location.spaceId == spaceId) core.onChange();
            }
          }
          return 0;
        })
        .catchError((Object e) {
          // A watch of an earlier native account: the current one keeps
          // its own registration.
          if (_handle != handle) return 0;
          _watched.remove(spaceId);
          if (_state != AnySyncAccountState.open) return 0;
          final n = (_watchRetries[spaceId] ?? 0) + 1;
          _watchRetries[spaceId] = n;
          for (final core in _cores.values) {
            if (core.location.spaceId == spaceId) {
              core._recordError('watching the space failed: $e');
            }
          }
          _watchTimers[spaceId]?.cancel();
          _watchTimers[spaceId] = Timer(
            Duration(seconds: n >= 7 ? 60 : 1 << (n - 1)),
            () {
              _watchTimers.remove(spaceId);
              _watch(spaceId);
            },
          );
          return 0;
        });
  }

  /// Reports a follower's error (or its recovery) on followerEvents.
  void _emitFollower(_LocationCore core) {
    if (_follower.isClosed) return;
    final error = core.lastFollowerError;
    _follower.add(
      AnySyncFollowerEvent._(
        core.location,
        error,
        core.lastFollowerErrorAt ?? DateTime.now(),
        error == null,
      ),
    );
  }

  /// Background follower failures and recoveries of this account's
  /// locations (D-R10).
  Stream<AnySyncFollowerEvent> followerEvents() => _follower.stream;

  void _onEvent(Map<String, Object?> e) {
    switch (e['kind']) {
      case 'syncStatus':
        if (!_status.isClosed) _status.add(AnySyncStatus._fromJson(e));
        for (final core in _cores.values) {
          _watch(core.location.spaceId);
        }
        // A completed sync can carry changes the feed already announced
        // while the space was loading; let the followers look. A new
        // lastSyncedAt is a sync round with a peer: it re-arms a parked merge.
        for (final core in _cores.values) {
          if (core.location.spaceId == e['spaceId']) {
            core.onPeerSynced(e['lastSyncedAt'] as String?);
            core.onChange();
          }
        }
      case 'change':
        for (final core in _cores.values) {
          if (core.location.spaceId == e['spaceId']) core.onChange();
        }
      case 'overflow':
        for (final core in _cores.values) {
          core.onChange();
        }
    }
  }

  // ---------------------------------------------------------- the calls

  void _checkOpen() {
    switch (_state) {
      case AnySyncAccountState.open:
        return;
      case AnySyncAccountState.suspended:
        throw const AnySyncSuspendedException._();
      case AnySyncAccountState.closed:
        throw const AnySyncClosedException._();
    }
  }

  /// Runs an SDK job, mapping native errors to this package's exceptions.
  Future<T> _sdk<T>(SdkJob<T> job, {String? spaceId}) async {
    _checkOpen();
    final epoch = _epoch;
    try {
      return await _rt.sdk(job);
    } on AnyShimException catch (e, st) {
      if (e.status == AnyShimStatus.closed && epoch != _epoch) {
        _checkOpen();
        Error.throwWithStackTrace(const AnySyncSuspendedException._(), st);
      }
      Error.throwWithStackTrace(_mapShim(e, spaceId: spaceId), st);
    }
  }

  /// Runs an index job; the index isolate outlives suspend.
  /// [read]: a read waits at most [readPendingMax] for a bind or swap that
  /// holds the index; anything else up to [writePendingMax] (D3-3).
  Future<T> _index<T>(
    IndexJob<T> job, {
    String? spaceId,
    bool read = false,
  }) async {
    try {
      return await _rt.index(
        pendingRetrying(job, read ? readPendingMax : writePendingMax),
      );
    } on AnyShimException catch (e, st) {
      Error.throwWithStackTrace(_mapShim(e, spaceId: spaceId, index: true), st);
    } on ClockExhausted catch (_, st) {
      Error.throwWithStackTrace(const AnySyncClockExhaustedException._(), st);
    }
  }

  /// Native status → this package's exception. [index]: the call was on
  /// a local index, the only place `AnySyncLocalIndexException` fits (D15);
  /// the account's own state failing is a plain [AnySyncException].
  Object _mapShim(AnyShimException e, {String? spaceId, bool index = false}) {
    // Classified by the native call that failed, not by the call site: an
    // index error can surface through an SDK job (a follower page, D-R4).
    index = index || e.operation.startsWith('any_shim_index_');
    if (!index &&
        (e.status == AnyShimStatus.io ||
            e.status == AnyShimStatus.corrupt ||
            e.status == AnyShimStatus.keyMismatch ||
            e.status == AnyShimStatus.keyMissing)) {
      return AnySyncException(
        '${e.operation}: ${e.message}',
        retryable: e.status == AnyShimStatus.io,
        cause: e,
      );
    }
    switch (e.status) {
      case AnyShimStatus.closed:
        return _state == AnySyncAccountState.suspended
            ? const AnySyncSuspendedException._()
            : (_state == AnySyncAccountState.closed
                  ? const AnySyncClosedException._()
                  : AnySyncException(e.message, retryable: false, cause: e));
      case AnyShimStatus.pending when index:
        // A bind or swap held the index longer than this call waits.
        return AnySyncNotReadyException._(
          spaceId ?? '',
          AnySyncNotReadyReason.indexBusy,
          e.message,
          e,
        );
      case AnyShimStatus.pending when e.message.contains('loading'):
        return AnySyncNotReadyException._(
          spaceId ?? '',
          AnySyncNotReadyReason.loading,
          e.message,
          e,
        );
      case AnyShimStatus.pending:
        return AnySyncException(e.message, retryable: true, cause: e);
      case AnyShimStatus.busy:
        return AnySyncBusyException._(_busyReason(e), e.message, cause: e);
      case AnyShimStatus.keyMismatch:
        return AnySyncLocalIndexException._(
          AnySyncLocalIndexErrorKind.keyMismatch,
          e.message,
        );
      case AnyShimStatus.corrupt:
        return AnySyncLocalIndexException._(
          AnySyncLocalIndexErrorKind.corrupt,
          e.message,
        );
      case AnyShimStatus.keyMissing:
        return AnySyncLocalIndexException._(
          AnySyncLocalIndexErrorKind.keyMissing,
          e.message,
        );
      case AnyShimStatus.io:
        return AnySyncLocalIndexException._(
          AnySyncLocalIndexErrorKind.io,
          e.message,
        );
      case AnyShimStatus.refused when e.message.contains('read-only'):
        return AnySyncReadOnlyException._(e.message);
      case AnyShimStatus.timeout:
        return AnySyncException(e.message, retryable: true, cause: e);
      case AnyShimStatus.notSynced:
        // Not on this device yet; the call sites that know what was
        // missing map it to AnySyncNotReadyException.
        return AnySyncException(
          '${e.operation}: ${e.message}',
          retryable: true,
          cause: e,
        );
      default:
        return AnySyncException(
          '${e.operation}: ${e.message}',
          retryable: false,
          cause: e,
        );
    }
  }

  /// NOT_SYNCED ("not on this device yet", ABI 5) as retryable readiness
  /// (D3-7), by its code alone: a space the account does not know (asked of
  /// space_status, which answers locally), else definitions, a dataset or an
  /// install root not synced here; with the native message and cause.
  /// Anything else, NOT_FOUND included, is not readiness: null.
  Future<AnySyncNotReadyException?> _notReadyFromNotSynced(
    String spaceId,
    AnySyncException e,
  ) async {
    final c = e.cause;
    if (c is! AnyShimException || c.status != AnyShimStatus.notSynced) {
      return null;
    }
    // The reason comes from a second, local call: an answer names the
    // definitions, NOT_SYNCED the space. Any other outcome (closed,
    // suspended, a stopped runtime) says nothing about the reason, so the
    // original retryable error stands rather than a guess or a stranger.
    bool unknown;
    try {
      await _rt.sdk(spaceStatusJob(spaceId));
      unknown = false;
    } on AnyShimException catch (s) {
      if (s.status != AnyShimStatus.notSynced) return null;
      unknown = true;
    } on StateError {
      // The runtime stopped (account closed or suspended in between).
      return null;
    }
    return AnySyncNotReadyException._(
      spaceId,
      unknown
          ? AnySyncNotReadyReason.unknownSpace
          : AnySyncNotReadyReason.definitionsNotSynced,
      c.message,
      c,
    );
  }

  /// BUSY says which in its message only: a lock another process holds, or
  /// a previous owner (a hot restart) still holding or closing.
  static AnySyncBusyReason _busyReason(AnyShimException e) =>
      e.message.contains('another process')
      ? AnySyncBusyReason.lockedByAnotherProcess
      : AnySyncBusyReason.previousInstanceClosing;

  /// Creates a space; this device is recorded as its creator.
  Future<AnySyncSpace> createSpace(String name) async {
    final r = await _sdk(spaceCreateJob(name));
    return AnySyncSpace._(
      r['id']! as String,
      name,
      r['stateSaveError'] as String?,
    );
  }

  /// The spaces this account knows; with [sync], after asking reachable
  /// peers (bounded by [timeout]).
  ///
  /// With [sync] the call returns as soon as every peer it can ask has
  /// answered or refused, which is at once when no node and no LAN peer
  /// is reachable ([AnySyncSpaceList.syncError] says why). To wait for a
  /// space another device creates, call it again after a pause (seconds,
  /// growing), never in a tight loop.
  Future<AnySyncSpaceList> spaces({
    bool sync = false,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final r = sync
        ? await _sdk(spaceListSyncJob(_ms(timeout)))
        : await _sdk(spaceListJob());
    return AnySyncSpaceList._(
      [
        for (final s in (r['spaces'] as List? ?? const []))
          AnySyncSpace._(
            (s as Map)['id']! as String,
            (s['name'] as String?) ?? '',
          ),
      ],
      r['syncError'] as String?,
      r['timedOut'] == true,
    );
  }

  static int _ms(Duration d) {
    if (d <= Duration.zero) {
      throw ArgumentError.value(d, 'timeout', 'must be positive');
    }
    final ms = d.inMilliseconds;
    return ms > 0x7fffffff ? 0x7fffffff : ms;
  }

  /// One space's sync status.
  Future<AnySyncStatus> spaceStatus(String spaceId) async {
    try {
      return AnySyncStatus._fromJson(
        await _sdk(spaceStatusJob(spaceId), spaceId: spaceId),
      );
    } on AnySyncException catch (e) {
      throw _notSyncedAsUnknown(e, spaceId);
    }
  }

  /// space_status and space_resolve answer NOT_SYNCED only for a space
  /// the account does not know.
  Object _notSyncedAsUnknown(AnySyncException e, String spaceId) {
    final c = e.cause;
    if (c is AnyShimException && c.status == AnyShimStatus.notSynced) {
      return AnySyncNotReadyException._(
        spaceId,
        AnySyncNotReadyReason.unknownSpace,
        'call spaces(sync: true) first',
      );
    }
    return e;
  }

  /// Every space status change while the account is open.
  Stream<AnySyncStatus> statusChanges() => _status.stream;

  /// Applies what the space has that the location's local index does not.
  Future<AnySyncPull> pull(AnySyncLocation location) =>
      _withCore(location, (core) => core.manualPull());

  /// Pushes heads to reachable peers (bounded by [timeout]), then pulls.
  Future<AnySyncSyncResult> syncNow(
    AnySyncLocation location, {
    Duration timeout = const Duration(seconds: 20),
  }) => _withCore(location, (core) async {
    final r = await _sdk(
      syncHeadsJob(location.spaceId, _ms(timeout)),
      spaceId: location.spaceId,
    );
    final pull = await core.manualPull();
    return AnySyncSyncResult._(
      r['reachedPeer'] == true,
      r['timedOut'] == true,
      r['error'] as String?,
      pull,
    );
  });

  /// Documents of the location whose row has no vector for this device's
  /// profile, by key from [after].
  Future<AnySyncMissingVectors> missingVectors(
    AnySyncLocation location, {
    int limit = 100,
    String? after,
  }) {
    if (limit <= 0) throw ArgumentError.value(limit, 'limit', 'must be > 0');
    return _withCore(
      location,
      (core) => core.missing(after, limit),
      needsSdk: false,
    );
  }

  /// Writes each item's vector as a leaf of the object it came from, when
  /// that object is still the visible winner with the same content (design
  /// §1 Vector writes). Every modality.
  Future<AnySyncVectorWrite> writeMissingVectors(
    AnySyncLocation location,
    List<AnySyncVectorItem> items,
  ) => _withCore(location, (core) async {
    final r = await core.writeVectors(items);
    return AnySyncVectorWrite._(
      written: r.written,
      skippedChanged: r.changed,
      skippedGone: r.gone,
      skippedNewerFormat: r.newer,
      failed: List.unmodifiable(r.failed),
    );
  });

  /// Pages [missingVectors] from [after], embeds `inputFor(item)` with
  /// [embedder] (outside every lock) and writes the vectors. [embedder]'s
  /// profile must be the location's ([ArgumentError] otherwise). An embedder
  /// failure ends the call with the partial result. An input that sets its own
  /// [EmbeddingInput.visionTokensPerImage] is an [ArgumentError], as in
  /// [RagIndex.add]; the vectors of earlier items stay written.
  Future<AnySyncBackfill> backfillVectors(
    AnySyncLocation location,
    RagEmbedder embedder, {
    required EmbeddingInput Function(AnySyncMissingVector item) inputFor,
    int limit = 100,
    String? after,
  }) {
    if (limit <= 0) throw ArgumentError.value(limit, 'limit', 'must be > 0');
    return _withCore(location, (core) async {
      final binding = core.requireBinding();
      final profile = await embedder.resolveProfile();
      if (profile != binding.profile) {
        throw ArgumentError.value(
          profile,
          'embedder',
          'embeds $profile, the location is bound to ${binding.profile}',
        );
      }
      final closes = core.ownerCloses;
      final page = await core.missing(after, limit);
      final tally = _Tally();
      // Where the next call resumes when this one stops early: just before
      // the item it did not finish, so that item is offered again.
      var resume = after;
      for (final item in page.items) {
        if (core.ownerCloses != closes) {
          return tally.backfill(resume); // the store closed: partial
        }
        // The app's own mistake in inputFor is its error, not the
        // embedder's (D18).
        final input = inputFor(item);
        // So is an image budget of its own: the location's vectors all use the
        // embedder's, and vectors of two budgets are not comparable.
        if (input.visionTokensPerImage case final budget?) {
          throw ArgumentError.value(
            budget,
            'visionTokensPerImage',
            'The input for "${item.key}" sets its own image budget; a location '
                'compares vectors of one budget, the embedder\'s. Set the '
                'budget on the embedder and name it in the profile id',
          );
        }
        final List<double> vector;
        try {
          vector = await embedder.embedDocument(input);
        } catch (e) {
          tally.failed.add(AnySyncVectorFailure._(item.key, 'embedder: $e'));
          return tally.backfill(resume);
        }
        try {
          tally.add(
            await core.writeVectors([
              AnySyncVectorItem(item, Float32List.fromList(vector)),
            ]),
          );
        } on AnySyncException catch (e) {
          tally.failed.add(AnySyncVectorFailure._(item.key, e.message));
          return tally.backfill(resume);
        }
        resume = item.key;
      }
      return tally.backfill(page.next);
    });
  }

  /// The location's totals on this device.
  Future<AnySyncLocationStatus> locationStatus(AnySyncLocation location) =>
      _withCore(location, (core) => core.status(), needsSdk: false);

  /// Deletes dominated objects, runs the supersede deletes whose new object
  /// has synced, and repairs blank bodies (design §2.4).
  Future<AnySyncCompaction> compact(AnySyncLocation location) =>
      _withCore(location, (core) => core.compact());

  /// Deletes [location] for every device: each document of the location (the
  /// objects of the RAG document type whose location is this one, under
  /// every install of the type) that this device has, then its manifests,
  /// then this device's local index files. It first syncs with the peers it
  /// can reach; a document this device has not received is not deleted, so
  /// call it where the location is in sync. Deleting objects is the only
  /// way the space gives disk back. No store of the location may be open in
  /// this process ([StateError] otherwise); a store open on another device
  /// drops the rows, refuses writes until it is reopened, and its next open
  /// publishes the location again.
  ///
  /// Idempotent: a call after a partial one finishes it. The result says
  /// what it did: [AnySyncLocationDeletion.complete] when the manifests and
  /// the local files were deleted too (every document this device knows
  /// was), and [AnySyncLocationDeletion.reachedPeer] whether this device
  /// had converged with a peer first, so documents only other devices had
  /// were deleted as well. Not complete: the manifests and the local files
  /// stay, and a later call finds the location again. It throws only when
  /// the call itself fails (a closed or suspended account, a read-only
  /// member, a read that failed). A 0.1 location of the same name keeps its
  /// 0.1 objects: only what 0.2 wrote is deleted. An object whose document
  /// field cannot be read names no location, so it is neither deleted nor
  /// counted.
  ///
  /// While it deletes, the space's merges in this process wait for it:
  /// a pull, a follower or an open of another location of the space that
  /// needs a merge waits too, and so does that store's close.
  Future<AnySyncLocationDeletion> deleteLocation(
    AnySyncLocation location,
  ) async {
    _checkOpen();
    final key = location.value;
    if (_cores.containsKey(key) ||
        _coreOpens.containsKey(key) ||
        _closingCores.containsKey(key) ||
        !_deleting.add(key)) {
      throw StateError(
        '${location.value} is open or being deleted in this process: close '
        'its stores first.',
      );
    }
    try {
      final sid = location.spaceId;
      await _resolveSpace(sid);
      Future<T> sdk<T>(SdkJob<T> job) async {
        try {
          return await _sdk(job, spaceId: sid);
        } on AnySyncException catch (e) {
          throw await _notReadyFromNotSynced(sid, e) ?? e;
        }
      }

      // Fetch what reachable peers have first; "reached" only when the
      // space then converged, as the bind's gate decides.
      final reached = await _converge(sid) == null;
      // Before anything is deleted: a space whose manifests have not synced
      // fails here (not ready), not halfway.
      await sdk(ragManifestsJob(sid, location.indexName));
      // By object id: a later pass meets the same object again, and an
      // object deleted then is no longer not here or failed.
      final notHereIds = <String>{};
      final failedIds = <String, String>{};
      // Failures that are no object's (the pass limit, the manifests, the
      // local files).
      final failures = <String>[];
      bool clean() =>
          failedIds.isEmpty && failures.isEmpty && notHereIds.isEmpty;
      var deleted = 0;
      Future<void> delete(String id) async {
        try {
          await _sdk(deleteObjectJob(sid, id), spaceId: sid);
          deleted++;
          notHereIds.remove(id);
          failedIds.remove(id);
        } on AnySyncReadOnlyException {
          rethrow;
        } on AnySyncSuspendedException {
          rethrow;
        } on AnySyncClosedException {
          rethrow;
        } on AnySyncException catch (e) {
          final c = e.cause;
          if (c is AnyShimException && c.status == AnyShimStatus.deleted) {
            // Gone already (another device, or a concurrent call).
            notHereIds.remove(id);
            failedIds.remove(id);
            return;
          }
          if (c is AnyShimException && c.status == AnyShimStatus.notFound) {
            notHereIds.add(id); // its tree is not on this device: not deleted
            return;
          }
          failedIds[id] = '$id: ${e.message}';
        }
      }

      Future<void> deleteUnder(String root) async {
        String? after;
        do {
          final page = await sdk(typePageJob(sid, root, after: after));
          for (final item in (page['items'] as List? ?? const [])) {
            final o = (item as Map).cast<String, Object?>();
            final props = (o['props'] as Map?) ?? const {};
            if (props['doc'] == null) {
              // Its doc has not arrived: maybe this location's.
              notHereIds.add(o['id']! as String);
              continue;
            }
            // Its doc is here now: not "not here" any more.
            notHereIds.remove(o['id']! as String);
            if (DocValue.parse(props['doc']).loc != location.indexName) {
              continue;
            }
            await delete(o['id']! as String);
          }
          after = page['next'] as String?;
        } while (after != null);
      }

      // One pass: every root ever claimed, the losers first; then the
      // winner, read again, since a merge may have moved documents into it
      // meanwhile.
      Future<({Set<String> roots, String? winner})> bundle() async {
        final doc = (await sdk(ragBundlesJob(sid, false)))['document']! as Map;
        return (
          roots: {...(doc['roots'] as List? ?? const []).cast<String>()},
          winner: (doc['winner'] as Map?)?['rootId'] as String?,
        );
      }

      // Returns whether the pass saw the space hold still: the roots it read
      // first were still all the roots after it, and the winner did not
      // move. Each pass counts what is not here or failed afresh: an object
      // gone since the last one (another device deleted it) is not counted.
      Future<bool> documentPass() async {
        notHereIds.clear();
        failedIds.clear();
        final doc = (await sdk(ragBundlesJob(sid, false)))['document']! as Map;
        final winner = (doc['winner'] as Map?)?['rootId'] as String?;
        final read = {...(doc['roots'] as List? ?? const []).cast<String>()};
        for (final root in read) {
          if (root != winner) await deleteUnder(root);
        }
        final now = (await sdk(ragBundlesJob(sid, false)))['document']! as Map;
        final w = (now['winner'] as Map?)?['rootId'] as String?;
        if (w != null) await deleteUnder(w);
        final after = await bundle();
        return w == winner &&
            after.winner == w &&
            after.roots.length == read.length &&
            after.roots.containsAll(read);
      }

      var complete = false;
      // Under the space's merge lock: no merge of this process moves a
      // document between two passes or after the last one.
      await _mergeLock(sid).run(() async {
        // Passes until one deletes nothing while the space held still (no
        // root arrived and the winner did not move during it): a pass reads
        // the roots again, so a fork that arrived during the previous one
        // is read too.
        for (var pass = 0; ; pass++) {
          final before = deleted;
          final sameRoots = await documentPass();
          if (deleted == before && sameRoots) break;
          if (pass == 4) {
            failures.add(
              'documents of ${location.indexName}: not settled after 5 '
              'passes (still deleting, or the roots or winner moving)',
            );
            break;
          }
        }
        if (clean()) {
          // Every document of the location this device knows is gone: the
          // manifests, then the local files. Otherwise both stay, so a later
          // call finds the location again. The manifests are listed now, not
          // before the document pass: a merge another location's follower ran
          // meanwhile may have written one. A 0.1 location of the same name is
          // not refused here: its 0.2 documents and manifests are deleted, its
          // 0.1 objects (which 0.2 does not read) stay.
          // Listed again until none is left: between two deletes, a merge
          // may make a new winner manifest out of one not deleted yet.
          for (var round = 0; ; round++) {
            final mans = await sdk(ragManifestsJob(sid, location.indexName));
            final ids = [
              for (final m in (mans['manifests'] as List? ?? const []))
                (m as Map)['id']! as String,
            ];
            if (ids.isEmpty || !clean()) {
              break;
            }
            if (round == 5) {
              failures.add(
                'manifests of ${location.indexName}: still ${ids.length} '
                'after 5 rounds of deletes',
              );
              break;
            }
            for (final id in ids) {
              await delete(id);
            }
          }
          // A manifest whose tree is not here (NOT_FOUND) was not deleted
          // either: the location is not gone, the local files stay.
          if (clean()) {
            try {
              deleteDirectory(_indexDir(location));
              complete = true;
            } catch (e) {
              // The space is done; the counts still go back, and a later call
              // tries the files again.
              failures.add('local index files: $e');
            }
          }
        }
      });
      return AnySyncLocationDeletion._(
        reachedPeer: reached,
        deleted: deleted,
        notHere: notHereIds.length,
        failed: failedIds.length + failures.length,
        firstFailure: [...failedIds.values, ...failures].firstOrNull,
        complete: complete,
      );
    } finally {
      _deleting.remove(key);
    }
  }

  final _deleting = <String>{};

  /// When a location last ran the merge's resolve gate in a space: once per
  /// space per minute (see _LocationCore._merge).
  final _resolveTriedAt = <String, DateTime>{};

  /// Closes the SDK (stores keep searching their local index) and completes
  /// after it closed, returning the state then. A first space load in
  /// flight gets up to 25 s to finish first (the iOS background budget,
  /// D9), except on Android, where the close ends it at once: no background
  /// task holds the app there, which may be frozen in the meantime with
  /// its discovery and Wi-Fi multicast lock still held. Calls cancelled by
  /// it fail with [AnySyncSuspendedException].
  Future<AnySyncAccountState> suspend() => _lifecycle.run(() async {
    if (_state != AnySyncAccountState.open) return _state;
    _state = AnySyncAccountState.suspended;
    _epoch++;
    _wakeLoads();
    final failure = await _closeNative(
      waitLoadsMs: (debugAnyHostIsAndroid ?? hostIsAndroid) ? 0 : 25000,
    );
    // Suspended either way; a failed native close is not hidden (D3-2).
    if (failure != null) _throwClose('suspend', failure);
    return _state;
  });

  /// Reopens the SDK after [suspend]; returns the state when it completes.
  ///
  /// The reopened SDK loads the spaces of the open locations again: like
  /// opening a location, resume waits for those loads, together at most
  /// about `spaceOpenWait`. A load still running then goes on in the
  /// background: that location's calls are [AnySyncNotReadyException] with
  /// [AnySyncNotReadyReason.loading] until it ends, and its follower and
  /// change watch start when it does. A load that outlasts the wait or
  /// fails does not fail the resume: it is reported on [followerEvents] and
  /// tried again with backoff while the location is open. A [suspend] or
  /// [close] does not queue behind these loads; resume then returns the
  /// state it left. A resume during a suspend's native close (off Android
  /// it gives a space load in flight up to 25 s) waits for that close.
  Future<AnySyncAccountState> resume() async {
    final reopened = await _lifecycle.run(() async {
      if (_state != AnySyncAccountState.suspended) return false;
      await _openNative();
      _state = AnySyncAccountState.open;
      _resumeLoads = _afterResume();
      return true;
    });
    // A resume that found the account open waits for the loads of the
    // resume that opened it, if they still run.
    if (!reopened && _state != AnySyncAccountState.open) return _state;
    await _resumeLoads;
    return _state;
  }

  /// The wait of the last resume (never fails).
  Future<void>? _resumeLoads;

  /// Outside the lifecycle lock, so a suspend or close never queues behind
  /// a load: they bump [_epoch] and close the native account, and the
  /// loads end with it. Each load watches its space and wakes its
  /// followers when it ends ([_loadSpace]).
  Future<void> _afterResume() async {
    final loads = [
      for (final id in {for (final c in _cores.values) c.location.spaceId})
        _loadSpace(id),
    ];
    if (loads.isEmpty) return;
    final waited = Completer<void>();
    final timer = Timer(_spaceOpenWait, () {
      if (!waited.isCompleted) waited.complete();
    });
    Future.wait(loads).whenComplete(() {
      if (!waited.isCompleted) waited.complete();
    });
    await waited.future;
    timer.cancel();
  }

  /// Closes the account. Stores opened from it keep their local index
  /// until they close; anything that needs the SDK fails with
  /// [AnySyncClosedException].
  Future<void> close() => _lifecycle.run(() async {
    if (_state == AnySyncAccountState.closed) return;
    _state = AnySyncAccountState.closed;
    _epoch++;
    _wakeLoads();
    final failure = await _closeNative();
    await _status.close();
    await _follower.close();
    _pollerTimer?.cancel();
    _statusWatchTimer?.cancel();
    for (final t in _watchTimers.values) {
      t.cancel();
    }
    _watchTimers.clear();
    _openDataDirs.remove(_dataDirectory);
    _openIndexDirs.remove(_indexDirectory);
    for (final core in [..._cores.values]) {
      core.stopFollower();
    }
    await _maybeDispose();
    if (failure != null) _throwClose('close', failure);
  });

  /// Closes the native account. With no load wait (a close, a suspend on
  /// Android) it cancels what is in flight first; a suspend elsewhere does
  /// not (account_cancel is terminal, and the close op lets space loads
  /// finish within [waitLoadsMs]).
  Future<Object?> _closeNative({int waitLoadsMs = 0}) async {
    final h = _handle;
    if (h == null) return null;
    _handle = null;
    if (waitLoadsMs == 0) _rt.cancelAccount(h);
    await _events?.cancel();
    _events = null;
    Object? failure;
    try {
      await _rt.sdk(closeAccountJob(waitLoadsMs: waitLoadsMs));
    } on Object catch (e) {
      // Said and returned (D3-2): the caller throws it after its own
      // cleanup. Natively a returned close error still unlocks; only a
      // panicked close poisons the directory.
      print('flutter_edge_ai_any: closing the account failed: $e');
      failure = e;
    }
    _rt.detachAccount(this);
    return failure;
  }

  static Never _throwClose(String what, Object failure) =>
      throw AnySyncException(
        '$what: the native close failed: '
        '${failure is AnyShimException ? failure.message : failure}',
        retryable: false,
        cause: failure,
      );

  Future<void> _maybeDispose() async {
    if (_state == AnySyncAccountState.closed &&
        _cores.isEmpty &&
        _coreOpens.isEmpty &&
        _closingCores.isEmpty) {
      await _rt.dispose();
    }
  }

  // --------------------------------------------------------- locations

  /// Runs [body] with the location's core, opening it from its local file
  /// when no store has it open.
  /// [needsSdk] false: a local-only call, which also works while the
  /// account is suspended (D14).
  Future<T> _withCore<T>(
    AnySyncLocation location,
    Future<T> Function(_LocationCore core) body, {
    bool needsSdk = true,
  }) async {
    if (needsSdk || _state == AnySyncAccountState.closed) _checkOpen();
    final core = await _acquire(location, owner: false);
    try {
      return await body(core);
    } finally {
      await _release(core, owner: false);
    }
  }

  Future<_LocationCore> _acquire(
    AnySyncLocation location, {
    required bool owner,
  }) async {
    if (_state == AnySyncAccountState.closed) {
      throw const AnySyncClosedException._();
    }
    final key = location.value;
    // The previous core of this location is still closing: its native
    // handle holds the file until then (D5).
    final closing = _closingCores[key];
    if (closing != null) {
      try {
        await closing;
      } on Object {
        // Reported to the store that closed it; this open goes on.
      }
    }
    if (_deleting.contains(key)) {
      throw StateError('${location.value} is being deleted in this process.');
    }
    var core = _cores[key];
    if (core == null) {
      // Each caller's own rule, also when it joins an open in flight (D16).
      if (!owner && !fileExists(_indexPath(location))) {
        throw StateError(
          'No local index for ${location.value} on this device: open it with '
          'FlutterEdgeAiRag first.',
        );
      }
      final opening = _coreOpens[key] ??= _openCore(location);
      try {
        core = await opening;
      } finally {
        _coreOpens.remove(key);
        // An open that ends after close() must still let the runtime go.
        await _maybeDispose();
      }
    }
    if (owner) {
      if (core.hasOwner) {
        throw AnySyncBusyException._(
          AnySyncBusyReason.alreadyOpenInProcess,
          '${location.value} already has an open store in this process',
        );
      }
      core.hasOwner = true;
    }
    core.refs++;
    return core;
  }

  String _indexDir(AnySyncLocation l) =>
      '$_indexDirectory/${sha256Hex(l.value)}';

  String _indexPath(AnySyncLocation l) => '${_indexDir(l)}/index.anystore';

  Future<_LocationCore> _openCore(AnySyncLocation location) async {
    final path = _indexPath(location);
    ensureDirectory(_indexDir(location));
    final core = _LocationCore(this, location);
    final handle = await _retryBusy(
      'the index of ${location.value}',
      () => _rt.index(
        indexOpenJob({
          'path': path,
          'keyHex': ?_keyHex,
          'ownerToken': ownerToken(),
        }),
      ),
      refusedMeansHeld: true,
    );
    try {
      await core.attach(handle);
    } catch (_) {
      // Do not leave the file held by a handle nobody owns (D16).
      try {
        await _rt.index(indexCloseJob(handle));
      } on Object catch (e) {
        // The finalizer releases it; the failure is said.
        print(
          'flutter_edge_ai_any: closing the index of ${location.value} '
          'after a failed attach failed: $e',
        );
      }
      rethrow;
    }
    _cores[location.value] = core;
    // Watched once its space has loaded (a background load beside prepare's
    // own resolve; the shim runs one native load per space).
    unawaited(_loadSpace(location.spaceId));
    return core;
  }

  Future<void> _release(_LocationCore core, {required bool owner}) async {
    core.refs--;
    if (owner) {
      core.hasOwner = false;
      core.ownerCloses++;
    }
    if (core.refs == 0) {
      final key = core.location.value;
      _cores.remove(key);
      final closing = core.close();
      _closingCores[key] = closing;
      Object? failure;
      StackTrace? stack;
      try {
        await closing;
      } catch (e, st) {
        failure = e;
        stack = st;
      } finally {
        if (identical(_closingCores[key], closing)) _closingCores.remove(key);
      }
      await _maybeDispose();
      // The store's close reports it, after the cleanup (D3-2).
      if (failure != null) Error.throwWithStackTrace(failure, stack!);
    }
  }

  /// Whether this device holds what its peers hold of [spaceId]: a round
  /// with a peer, then the space reaching synced within spaceOpenWait; or
  /// a space this device created that never met a peer (nobody else holds
  /// anything) and whose account state saved. Null when so, else why not.
  Future<String?> _converge(String spaceId) async {
    var wait = _spaceOpenWait.inMilliseconds;
    if (wait <= 0) wait = 1;
    final heads = await _sdk(syncHeadsJob(spaceId, wait), spaceId: spaceId);
    if (heads['reachedPeer'] == true) {
      final deadline = DateTime.now().add(Duration(milliseconds: wait));
      while (true) {
        final s = AnySyncStatus._fromJson(
          await _sdk(spaceStatusJob(spaceId), spaceId: spaceId),
        );
        if (s.state == AnySyncSpaceState.synced) return null;
        if (DateTime.now().isAfter(deadline)) {
          return 'a peer answered, the space did not reach synced';
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    final status = AnySyncStatus._fromJson(
      await _sdk(spaceStatusJob(spaceId), spaceId: spaceId),
    );
    if (status.createdHere &&
        !status.everPeerSynced &&
        status.stateSaveError == null) {
      return null;
    }
    return status.stateSaveError != null
        ? 'the account state did not save: ${status.stateSaveError}'
        : 'no peer answered';
  }

  final _mergeLocks = <String, _Mutex>{};

  /// Serialises this process's merge calls on a space with a deletion of a
  /// location of it ([deleteLocation]).
  _Mutex _mergeLock(String spaceId) =>
      _mergeLocks.putIfAbsent(spaceId, _Mutex.new);

  /// The background loads of spaces ([_loadSpace]) by space id.
  final _spaceLoads = <String, _SpaceLoad>{};

  /// A load of [spaceId] runs in this native account: its change watch and
  /// its followers' wakes wait for it (on a loading space a watch is refused
  /// and a pull is not ready); the load reports what it meets, and starts
  /// both when it ends.
  bool _spaceLoading(String spaceId) => _spaceLoads[spaceId]?.epoch == _epoch;

  /// Something loaded [spaceId] (an app's pull): a load waiting to try
  /// again tries now.
  void _spaceLoaded(String spaceId) {
    final l = _spaceLoads[spaceId];
    if (l != null && l.epoch == _epoch) l.wake();
  }

  /// Loads [spaceId] in the background until it is loaded, in this native
  /// account (a suspend or close ends it) while a location of it is open;
  /// then watches it and wakes its followers. A round still loading after
  /// `spaceOpenWait`, or failing with any error, is reported on the
  /// space's running followers and tried again with backoff (1 s doubling
  /// to 60 s), sooner when another open or an app's pull needs the space.
  /// Completes when the first round has settled; never fails.
  Future<void> _loadSpace(String spaceId) {
    final running = _spaceLoads[spaceId];
    if (running != null && running.epoch == _epoch) {
      running.wake();
      return running.firstRound.future;
    }
    if (!_spaceOpenHere(spaceId)) return Future<void>.value();
    final load = _SpaceLoad(_epoch);
    _spaceLoads[spaceId] = load;
    unawaited(_runLoad(spaceId, load));
    return load.firstRound.future;
  }

  bool _spaceOpenHere(String spaceId) =>
      _state == AnySyncAccountState.open &&
      _cores.values.any((c) => c.location.spaceId == spaceId);

  Future<void> _runLoad(String spaceId, _SpaceLoad load) async {
    bool here() => load.epoch == _epoch && _spaceOpenHere(spaceId);
    // On the followers that run: a location still opening, or opened for
    // one account call, has a caller that gets the error itself.
    void report(String error) {
      for (final c in _cores.values) {
        if (c.location.spaceId == spaceId && c._following) {
          c._recordError(error);
        }
      }
    }

    // At least 250 ms a round: a spaceOpenWait of zero would start resolve
    // after resolve.
    final wait = _spaceOpenWait.inMilliseconds < 250
        ? 250
        : _spaceOpenWait.inMilliseconds;
    var failures = 0;
    var loaded = false;
    try {
      while (here()) {
        String? r;
        Object? failure;
        try {
          r = await _sdk(spaceResolveJob(spaceId, wait), spaceId: spaceId);
        } on AnySyncException catch (e) {
          failure = _notSyncedAsUnknown(e, spaceId);
        } on Object catch (e) {
          failure = e;
        }
        load.settled();
        if (!here()) return;
        if (failure == null && r != 'loading') {
          loaded = true;
          return;
        }
        report(
          failure == null
              ? 'the space is still loading after '
                    '${(load.elapsed.elapsedMilliseconds / 1000).toStringAsFixed(1)} s'
              : 'loading the space failed: $failure',
        );
        // Still loading or failed: the next round after a backoff, so a
        // space that does not load keeps neither the SDK worker busy nor
        // the followers' events coming.
        await load.sleep(_backoff(++failures));
      }
    } finally {
      load.settled();
      if (identical(_spaceLoads[spaceId], load)) _spaceLoads.remove(spaceId);
      // After the entry is gone: the watch and the followers run again.
      if (loaded && here()) {
        _watch(spaceId);
        for (final c in _cores.values) {
          if (c.location.spaceId == spaceId) c._wakeAfterLoad();
        }
      }
    }
  }

  /// Ends the sleeps of the loads, which then see the account suspended
  /// or closed and stop.
  void _wakeLoads() {
    for (final l in _spaceLoads.values) {
      l.wake();
    }
  }

  /// Makes the space available, waiting at most spaceOpenWait.
  Future<void> _resolveSpace(String spaceId) async {
    final String r;
    try {
      r = await _sdk(
        spaceResolveJob(spaceId, _spaceOpenWait.inMilliseconds),
        spaceId: spaceId,
      );
    } on AnySyncException catch (e) {
      throw _notSyncedAsUnknown(e, spaceId);
    }
    if (r == 'loading') {
      throw AnySyncNotReadyException._(
        spaceId,
        AnySyncNotReadyReason.loading,
        'still loading after ${_spaceOpenWait.inSeconds} s',
      );
    }
  }
}

/// Totals of vector writes.
final class _Tally {
  int written = 0;
  int changed = 0;
  int gone = 0;
  int newer = 0;
  final failed = <AnySyncVectorFailure>[];

  void add(_Tally o) {
    written += o.written;
    changed += o.changed;
    gone += o.gone;
    newer += o.newer;
    failed.addAll(o.failed);
  }

  AnySyncBackfill backfill(String? next) => AnySyncBackfill._(
    written: written,
    skippedChanged: changed,
    skippedGone: gone,
    skippedNewerFormat: newer,
    failed: List.unmodifiable(failed),
    next: next,
  );
}
