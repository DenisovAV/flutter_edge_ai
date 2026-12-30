import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/services/completed_downloads.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:flutter_edge_ai/src/utils/network_url.dart';

/// A download of core's that finished while the app was not running (#873).
///
/// Compared by identity: [BackgroundCompletions.consume] drops only the very
/// object [BackgroundCompletions.lookUp] handed out, never an equal one kept
/// since. So the constructor is not `const`, which would merge equal ones.
@immutable
final class BackgroundCompletion implements CompletedDownload {
  // Not const: a const call site would be canonicalised into an equal
  // completion handed out earlier, and consume would drop the wrong one.
  // ignore: prefer_const_constructors_in_immutables
  BackgroundCompletion({
    required this.url,
    required this.totalBytes,
    required this.statedBy,
  });

  /// The URL the finished task downloaded — for one restored from the store,
  /// its [downloadSourceKey], which [sameDownloadSource] compares the same
  /// way. The task id is derived from the target path alone
  /// (`computeTaskId`), so a completion for a path may come from an earlier
  /// install of another source under the same name; this tells the two
  /// apart.
  final String url;

  /// The size of the whole file, as the final response stated it.
  @override
  final int totalBytes;

  /// The header that stated [totalBytes]: `Content-Range`, `X-Linked-Size` or
  /// `Content-Length`.
  @override
  final String statedBy;
}

/// The size of the whole file as a finished download's final response stated
/// it, and the header that stated it: on a 206 the total of `Content-Range`,
/// on a 200 `X-Linked-Size` or else `Content-Length`. Null when the response
/// stated no size above zero, and for any other status. Header names are
/// matched without regard to case.
///
/// The headers are those of the last response, after any redirect. On Android
/// `HttpURLConnection` follows Hugging Face's redirect to its CDN, so the size
/// there comes from the CDN's `Content-Length`: Hugging Face sends
/// `X-Linked-Size` on the redirect, which the stored update never holds. It is
/// read when a server sends it on the final response.
({int bytes, String header})? statedTotalOf(
  int? statusCode,
  Map<String, String>? headers,
) {
  if (headers == null || headers.isEmpty) return null;
  String? header(String name) {
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == name) return entry.value.trim();
    }
    return null;
  }

  ({int bytes, String header})? stated(String? value, String name) {
    final parsed = value == null ? null : int.tryParse(value);
    return parsed != null && parsed > 0 ? (bytes: parsed, header: name) : null;
  }

  switch (statusCode) {
    case 206:
      // `bytes 0-1023/2048`: the total follows the slash; `*` means unknown.
      final range = header('content-range');
      if (range == null) return null;
      final slash = range.lastIndexOf('/');
      return slash < 0
          ? null
          : stated(range.substring(slash + 1), 'Content-Range');
    case 200:
      return stated(header('x-linked-size'), 'X-Linked-Size') ??
          stated(header('content-length'), 'Content-Length');
    default:
      return null;
  }
}

/// The completions of core's download group that background_downloader
/// delivers to no download listener in this isolate (#873): the ones
/// `resumeFromBackground()` replays, and those of a download WorkManager
/// restored that finish before an install attaches to it.
///
/// When a task finishes while the app is dead, background_downloader stores
/// its final status update, and `resumeFromBackground()` replays it once per
/// isolate — popping it as it does, so an update nobody listens to then is
/// gone for good. [reconcile] listens to the stream core's downloads use,
/// makes that one call and keeps the downloads of its group that really
/// finished, for the network install to [lookUp] before it downloads a file
/// again, and to [consume] once it has recorded the file. It then stays
/// subscribed for the life of the isolate, moving to the new stream whenever
/// core's changes, and keeps only completions of tasks core did not enqueue
/// or attach to in this isolate ([claim]): those reach their own download
/// listener.
///
/// With a store, each completion kept is also written to it, and the next
/// isolate's [reconcile] restores it while its part is on disk at the size
/// and modification time it had when kept: a model the app was killed
/// before installing is not downloaded again on the start after. The entry
/// goes when the completion is claimed or consumed, or when the restore
/// finds its part gone or changed; there is no age limit. Without a store
/// (tests, any platform but Android) they live in memory only.
///
/// Not covered: a host that calls `resumeFromBackground()` itself (the replay
/// then goes to the host, and nothing is kept here); an update that a
/// background engine of the host handles; and iOS, where core does not make
/// the call.
///
/// Internal to core.
final class BackgroundCompletions {
  BackgroundCompletions({
    required this._updates,
    required this._resume,
    required this._group,
    this._replayWaitLimit = const Duration(seconds: 30),
    this._lookupWaitLimit = const Duration(seconds: 10),
    this._store,
    this._partPathOf = _filePathOf,
  });

  final Stream<TaskUpdate> Function() _updates;
  final Future<void> Function() _resume;
  final String _group;

  /// Where kept completions are written for the next isolate: given to the
  /// constructor, or attached by core's wiring ([attachStore]).
  InstallStateStore? _store;

  /// The path of the file a finished task wrote: its part.
  final Future<String> Function(Task task) _partPathOf;

  static Future<String> _filePathOf(Task task) => task.filePath();

  /// The prefix of the store keys, each followed by its task id.
  static const String storeKeyPrefix = 'bgc_';

  static String _storeKey(String taskId) => '$storeKeyPrefix$taskId';

  /// The store's writes and its one restore, in the order they were asked:
  /// a claim or consume after a keep removes what the keep wrote.
  Future<void> _storeTail = Future<void>.value();

  /// How long [lookUp] waits for the replay before it gives up on the
  /// evidence and lets the file be downloaded. Long, because giving up costs
  /// a download of the whole model.
  final Duration _replayWaitLimit;

  /// How long [lookUp] waits for the task lookup.
  final Duration _lookupWaitLimit;

  final Map<String, BackgroundCompletion> _byTaskId = {};

  /// Task ids core enqueued or attached to in this isolate.
  final Set<String> _claimed = {};

  Future<bool>? _reconciled;

  /// True once the replay has answered, either way.
  bool _replayAnswered = false;

  /// True once an install gave up waiting for the replay: later installs do
  /// not wait for it again until it answers.
  bool _replayTimedOut = false;

  /// True from the first [reconcile] on: the subscription is kept for the
  /// life of the isolate.
  bool _listening = false;
  bool _subscribing = false;
  StreamSubscription<TaskUpdate>? _subscription;

  /// Listens, then calls `resumeFromBackground()` — once, however often this
  /// is called and by whom. True when the replay ran; false when it threw,
  /// or when the store of kept completions could not be read. Never throws.
  ///
  /// False matters beyond this class: a replay that failed has not written the
  /// resume records back to storage, and a store that could not be read
  /// leaves parts unchecked, so the startup temp sweep must not run (it would
  /// delete a resumable partial download, or a kept one).
  Future<bool> reconcile() =>
      _reconciled ??= _capture().whenComplete(() => _replayAnswered = true);

  Future<bool> _capture() async {
    try {
      _listening = true;
      _subscribe();
      await _resume();
      // The replay reaches the group callback synchronously inside the call,
      // and listeners of the broadcast fan-out — or of a host hub fed from
      // `FileDownloader().updates` — through microtasks; this zero-length
      // timer runs after all of them. A hub that forwards only after a timer
      // or other I/O delivers the replay too late for the install that is
      // waiting for it (see `SmartDownloader.configureDownloadUpdatesStream`).
      await Future<void>.delayed(Duration.zero);
      // Before it answers: the start's recovery then asks [holds] about a
      // restored part, and keeps it. A store that could not be read is
      // answered like a failed replay: the sweep must not delete parts it
      // could not check.
      var restored = false;
      await _queueStore(() async => restored = await _restore());
      return restored;
    } catch (error, stackTrace) {
      warnInRelease(
        'replaying the downloads that finished while the app was closed '
        'failed (${describeError(error)}). Models they downloaded will be '
        'downloaded again, and the startup cleanup of partial downloads is '
        'skipped this run.',
        stackTrace,
      );
      return false;
    }
  }

  /// The stream core's downloads use has changed (a hub was configured or
  /// removed): listen to the new one. Nothing before the first [reconcile].
  void streamChanged() {
    if (!_listening) return;
    _unsubscribe();
    _subscribe();
  }

  /// Core released its stream (`SmartDownloader.clearConfiguration`): stop
  /// listening until core makes its next stream ([ensureListening]), so that
  /// this does not register core's group callback again by itself.
  void streamReleased() => _unsubscribe();

  /// Core made a new group fan-out: listen to it if [reconcile] has run and
  /// nothing is listened to.
  void ensureListening() {
    if (_listening && _subscription == null && !_subscribing) _subscribe();
  }

  /// Core enqueues a download for [taskId], or attaches to one: its updates
  /// go to that download's listener, so a completion kept for the id is
  /// dropped — a [lookUp] that handed it out no longer finds it, and its
  /// install's [consume] does nothing — and later ones are not kept.
  void claim(String taskId) {
    _claimed.add(taskId);
    if (_byTaskId.remove(taskId) != null) _forget(taskId);
  }

  /// The last download listener for [taskId] stopped before it saw its task
  /// complete — `FlutterEdgeAi.reset()`/`dispose()` closed the stream it
  /// listened to, a user cancelled, the watchdog fired, the enqueue failed, or
  /// the download failed for good — while the native task may still finish:
  /// its completion is kept again, for the next install.
  void release(String taskId) => _claimed.remove(taskId);

  /// An update core's silent group callback received after
  /// `FlutterEdgeAi.reset()`/`dispose()`, when nothing listens and
  /// background_downloader will not store it: a completion in it is kept as if
  /// the capture had heard it.
  void keepAbsorbed(TaskUpdate update) => _keep(update);

  /// Drops [completion], which [lookUp] handed out for [taskId], once its
  /// install has recorded the file or found it is not the stated size. Only
  /// when it is still the very completion kept for [taskId]: a claim since
  /// dropped it already, and a newer one kept since stays.
  void consume(String taskId, CompletedDownload completion) {
    if (!identical(_byTaskId[taskId], completion)) return;
    _byTaskId.remove(taskId);
    _forget(taskId);
  }

  /// Core's wiring on Android (`mobile_service_factory`): [store] is the one
  /// install storage v2 keeps its manifests in. A second call, or one on an
  /// instance given a store, changes nothing. Completions kept before it are
  /// not written; when [reconcile] has already run, the restore runs now.
  void attachStore(InstallStateStore store) {
    if (_store != null) return;
    _store = store;
    if (_reconciled != null) unawaited(_queueStore(_restore));
  }

  /// Whether a completion is kept for [taskId], from any URL: the install
  /// storage v2 sweep at start keeps the part it is for.
  bool holds(String taskId) => _byTaskId.containsKey(taskId);

  /// Whether a stream is listened to now.
  @visibleForTesting
  bool get debugIsListening => _subscription != null;

  /// Completes once every store write asked for so far has ended.
  @visibleForTesting
  Future<void> get debugStoreSettled => _storeTail;

  void _subscribe() {
    if (_subscribing) return;
    _subscribing = true;
    try {
      late final StreamSubscription<TaskUpdate> subscription;
      subscription = _updates().listen(
        _keep,
        onError: (Object error, StackTrace stackTrace) => warnInRelease(
          'the download update stream reported an error '
          '(${describeError(error)}).',
          stackTrace,
        ),
        onDone: () {
          if (identical(_subscription, subscription)) _subscription = null;
        },
      );
      _subscription = subscription;
    } finally {
      _subscribing = false;
    }
  }

  void _unsubscribe() {
    final subscription = _subscription;
    _subscription = null;
    if (subscription == null) return;
    void failed(Object error, StackTrace stackTrace) => warnInRelease(
      'stopping to listen to the download update stream failed '
      '(${describeError(error)}).',
      stackTrace,
    );
    try {
      unawaited(subscription.cancel().catchError(failed));
    } catch (error, stackTrace) {
      failed(error, stackTrace);
    }
  }

  void _keep(TaskUpdate update) {
    if (update is! TaskStatusUpdate) return;
    if (update.status != TaskStatus.complete) return;
    final task = update.task;
    if (task.group != _group) return;
    if (_claimed.contains(task.taskId)) return;
    // Only a transfer that ended in a 200 or 206 stating the file's size. A
    // `complete` without one is not evidence: `trackTasks(markDownloadedComplete:
    // true)` reports a tracked file that merely exists, and
    // `Config.skipExistingFiles` a 304.
    final total = statedTotalOf(
      update.responseStatusCode,
      update.responseHeaders,
    );
    if (total == null) return;
    final completion = BackgroundCompletion(
      url: task.url,
      totalBytes: total.bytes,
      statedBy: total.header,
    );
    _byTaskId[task.taskId] = completion;
    final store = _store;
    if (store != null) {
      unawaited(_queueStore(() => _write(store, task, completion)));
    }
  }

  /// Runs [operation] after every store operation asked for before it.
  /// Never throws: each operation warns of its own failures, and one that
  /// throws anyway does not stop the ones after it.
  Future<void> _queueStore(Future<void> Function() operation) =>
      _storeTail = _storeTail
          .then((_) => operation())
          .catchError(
            (Object error, StackTrace stackTrace) => warnInRelease(
              'the install store of finished downloads failed '
              '(${describeError(error)}).',
              stackTrace,
            ),
          );

  /// Writes [completion], kept for [task], to the store, with its part's
  /// size and modification time — unless a claim or consume dropped it, or a
  /// newer completion replaced it, meanwhile.
  Future<void> _write(
    InstallStateStore store,
    Task task,
    BackgroundCompletion completion,
  ) async {
    final taskId = task.taskId;
    try {
      final part = await _partPathOf(task);
      final stat = await File(part).stat();
      if (!identical(_byTaskId[taskId], completion)) return;
      if (stat.type != FileSystemEntityType.file) return;
      await store.put(
        _storeKey(taskId),
        jsonEncode({
          'v': 1,
          'source': downloadSourceKey(completion.url),
          'total': completion.totalBytes,
          'statedBy': completion.statedBy,
          'part': part,
          'size': stat.size,
          'modified': stat.modified.microsecondsSinceEpoch,
        }),
      );
    } catch (error, stackTrace) {
      warnInRelease(
        'keeping download $taskId, which finished while the app was closed, '
        'for the next start failed (${describeError(error)}); it is kept for '
        'this run only.',
        stackTrace,
      );
    }
  }

  /// Removes what the store holds for [taskId].
  void _forget(String taskId) {
    final store = _store;
    if (store == null) return;
    unawaited(
      _queueStore(() async {
        try {
          await store.remove(_storeKey(taskId));
        } catch (error, stackTrace) {
          warnInRelease(
            'forgetting download $taskId in the install store failed '
            '(${describeError(error)}).',
            stackTrace,
          );
        }
      }),
    );
  }

  /// Brings back the completions an earlier isolate kept, while each one's
  /// part is on disk at the size and modification time it had when kept.
  /// One the replay has delivered for the same task id, before or while its
  /// part is checked, stays (its own write replaces the entry); the entry of
  /// an id claimed before or meanwhile, of a part gone or changed, or that
  /// cannot be read is removed.
  ///
  /// False when the store could not be read: the parts it names were not
  /// checked, so the startup sweep must not run.
  Future<bool> _restore() async {
    final store = _store;
    if (store == null) return true;
    final Map<String, String> entries;
    try {
      entries = await store.readPrefix(storeKeyPrefix);
    } catch (error, stackTrace) {
      warnInRelease(
        'reading the downloads kept from an earlier start failed '
        '(${describeError(error)}). Models that finished while the app was '
        'closed will be downloaded again, and the startup cleanup of partial '
        'downloads is skipped this run.',
        stackTrace,
      );
      return false;
    }
    for (final MapEntry(:key, :value) in entries.entries) {
      final taskId = key.substring(storeKeyPrefix.length);
      if (_byTaskId.containsKey(taskId)) continue;
      final restored = _claimed.contains(taskId)
          ? null
          : await _restorable(value);
      // Checked again after the await: a completion kept for the id while
      // its part was checked wins (its own write replaces the entry), and an
      // id claimed meanwhile is not restored, and its entry goes.
      if (_byTaskId.containsKey(taskId)) continue;
      if (restored != null && !_claimed.contains(taskId)) {
        _byTaskId[taskId] = restored;
        continue;
      }
      try {
        await store.remove(key);
      } catch (error, stackTrace) {
        warnInRelease(
          'forgetting download $taskId in the install store failed '
          '(${describeError(error)}).',
          stackTrace,
        );
      }
    }
    return true;
  }

  /// The completion a store entry holds, when it is one this release wrote
  /// and its part is unchanged; null otherwise.
  static Future<BackgroundCompletion?> _restorable(String value) async {
    try {
      if (jsonDecode(value) case {
        'v': 1,
        'source': final String source,
        'total': final int total,
        'statedBy': final String statedBy,
        'part': final String part,
        'size': final int size,
        'modified': final int modified,
      }) {
        final stat = await File(part).stat();
        if (stat.type != FileSystemEntityType.file ||
            stat.size != size ||
            stat.modified.microsecondsSinceEpoch != modified) {
          return null;
        }
        return BackgroundCompletion(
          url: source,
          totalBytes: total,
          statedBy: statedBy,
        );
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// The completion kept for [taskId] when a download of [url] may reuse its
  /// file, or null when it may not and the file is downloaded as before.
  ///
  /// Waits for [reconcile] first — triggering it when an install runs before
  /// core's own call at startup — but no longer than the replay wait limit:
  /// past it, or when the replay failed, there is no evidence. Then asks
  /// [isActive] whether a task for [taskId] is live or paused, waiting no
  /// longer than the lookup wait limit. Null as well when nothing was kept for
  /// [taskId], when the task is live or paused (the existing attach or resume
  /// path handles it), or when what was kept downloaded another source under
  /// the same name ([sameDownloadSource]).
  ///
  /// The completion is not removed, whatever the answer: the install
  /// [consume]s it once it has recorded the file, and one that ends otherwise
  /// leaves it for the next. [isActive]'s error is thrown on. Null when
  /// [isCancelled] says the install was cancelled meanwhile, and when core
  /// claimed [taskId] while [isActive] ran.
  ///
  /// A completion found and not handed out — the task is live, another
  /// source, or the id claimed meanwhile — is printed in release builds too.
  /// After a cancel only the warnings print, and they say it was cancelled.
  ///
  /// Once an install has given up waiting for the replay, later ones do not
  /// wait for it again: until it answers, they download straight away.
  Future<BackgroundCompletion?> lookUp(
    String taskId,
    String url, {
    required Future<bool> Function(String taskId) isActive,
    bool Function()? isCancelled,
  }) async {
    bool cancelled() => isCancelled?.call() ?? false;
    // What happens next, for the warnings below.
    String next() =>
        cancelled() ? 'the install was cancelled' : 'downloading the model';
    final replay = reconcile();
    if (_replayTimedOut && !_replayAnswered) {
      warnInRelease(
        'replaying the downloads that finished while the app was closed has '
        'still not answered; ${next()}.',
      );
      return null;
    }
    final bool replayed;
    try {
      // The timeout is on this wait only: the replay itself carries on, and
      // the startup sweep still waits for its real outcome.
      replayed = await replay.timeout(_replayWaitLimit);
    } on TimeoutException {
      _replayTimedOut = true;
      warnInRelease(
        'replaying the downloads that finished while the app was closed did '
        'not answer within ${_replayWaitLimit.inSeconds} s; ${next()}.',
      );
      return null;
    }
    if (!replayed || cancelled()) return null;
    final completion = _byTaskId[taskId];
    if (completion == null) return null;
    final bool active;
    try {
      active = await isActive(taskId).timeout(_lookupWaitLimit);
    } on TimeoutException {
      warnInRelease(
        'looking up download $taskId did not answer within '
        '${_lookupWaitLimit.inSeconds} s; ${next()}.',
      );
      return null;
    }
    if (cancelled()) return null;
    final what =
        'download $taskId (${urlForLog(completion.url)}) finished while the '
        'app was closed';
    // Core claimed the id, or another install consumed it, while this one
    // waited.
    if (!identical(_byTaskId[taskId], completion)) {
      _notice(
        '$what, but core started a download to its path, or another install '
        'used it, while it was looked up: downloading the model.',
      );
      return null;
    }
    if (active) {
      _notice(
        '$what, but its task is live or paused; the install attaches to '
        'it.',
      );
      return null;
    }
    if (!sameDownloadSource(completion.url, url)) {
      _notice('$what from another source: downloading ${urlForLog(url)}.');
      return null;
    }
    return completion;
  }

  /// Printed in every build: a model downloaded in full again, when a
  /// finished download was kept for its path, should leave a trace.
  static void _notice(String message) {
    // ignore: avoid_print
    print('[flutter_edge_ai] ${sanitizeForLog(message)}');
  }
}
