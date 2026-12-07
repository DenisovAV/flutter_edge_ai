// Account lifecycle and readiness (design §1 exceptions, §2.1 gate, §4).
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_edge_ai_any/flutter_edge_ai_any.dart';
import 'package:flutter_edge_ai_any/src/native/any_native.dart';
import 'package:flutter_edge_ai_rag/flutter_edge_ai_rag.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/harness.dart';

Matcher notReady(AnySyncNotReadyReason r) => throwsA(
  isA<AnySyncNotReadyException>()
      .having((e) => e.reason, 'reason', r)
      .having((e) => e.retryable, 'retryable', true),
);

void main() {
  late World w;
  setUp(() => w = World());
  tearDown(() => w.dispose());

  test('one account per directory per process', () async {
    await w.open('a');
    await expectLater(
      w.open('a'),
      throwsA(
        isA<AnySyncBusyException>().having(
          (e) => e.reason,
          'reason',
          AnySyncBusyReason.alreadyOpenInProcess,
        ),
      ),
    );
  });

  test('a directory a previous instance holds: waits, then '
      'previousInstanceClosing', () async {
    final a = await w.open('a');
    await a.close();
    // A previous hot-restart generation still holds it.
    w.device('a')
      ..isOpen = true
      ..ownerToken = 'previous generation';
    await expectLater(
      w.open('a'),
      throwsA(
        isA<AnySyncBusyException>()
            .having(
              (e) => e.reason,
              'reason',
              AnySyncBusyReason.previousInstanceClosing,
            )
            .having((e) => e.retryable, 'retryable', true),
      ),
    );
    // Released while the open waits: the open succeeds.
    Future<void>.delayed(
      const Duration(milliseconds: 100),
      () => w.device('a').isOpen = false,
    );
    final again = await w.open(
      'a',
      previousInstanceWait: const Duration(seconds: 3),
    );
    await again.close();
  });

  test('a 31-byte key is refused', () async {
    debugAnyNativeOverride = w.net.native();
    await expectLater(
      AnySyncAccount.open(
        dataDirectory: '${w.root}/k/sdk',
        indexDirectory: '${w.root}/k/index',
        mnemonic: 'm',
        deviceKey: 'd',
        nodeConfYaml: nodeConf,
        localEncryptionKey: Uint8List(31),
      ),
      throwsArgumentError,
    );
  });

  for (final (android, wait) in [(true, 0), (false, 25000)]) {
    test(
      'suspend ${android ? 'on' : 'off'} Android gives space loads in flight '
      '$wait ms',
      () async {
        debugAnyHostIsAndroid = android;
        try {
          final a = await w.open('a');
          expect(await a.suspend(), AnySyncAccountState.suspended);
          expect(w.runtimeOf('a').sdkImpl.lastCloseWaitLoadsMs, wait);
          await a.close();
        } finally {
          debugAnyHostIsAndroid = null;
        }
      },
    );
  }

  test('suspend: the SDK is closed, local search goes on; resume', () async {
    final a = await w.open('a');
    final s = await a.createSpace('s');
    final loc = AnySyncLocation(spaceId: s.id, indexName: 'n');
    final i = await openVectors(a, loc);
    await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
    expect(await a.suspend(), AnySyncAccountState.suspended);
    expect(await a.suspend(), AnySyncAccountState.suspended);
    expect(w.device('a').isOpen, isFalse);
    expect(await idsOf(i, [1, 0, 0, 0]), ['x']);
    await expectLater(
      i.addVector(id: 'y', embedding: [1, 0, 0, 0], content: 'Y'),
      throwsA(
        isA<AnySyncSuspendedException>().having(
          (e) => e.retryable,
          'retryable',
          true,
        ),
      ),
    );
    await expectLater(
      a.createSpace('t'),
      throwsA(isA<AnySyncSuspendedException>()),
    );
    expect(await a.resume(), AnySyncAccountState.open);
    await i.addVector(id: 'y', embedding: [1, 0, 0, 0], content: 'Y');
    await i.dispose();
    await a.close();
    await expectLater(
      a.createSpace('u'),
      throwsA(isA<AnySyncClosedException>()),
    );
    expect(await a.resume(), AnySyncAccountState.closed);
  });

  // ---------------------------------------------------- resume and loads

  /// Polls [cond] until it holds (at most 10 s): what a test waits for is a
  /// state, not a time, so a slow runner only makes it wait longer.
  Future<void> eventually(bool Function() cond, String what) async {
    final sw = Stopwatch()..start();
    while (!cond()) {
      if (sw.elapsed > const Duration(seconds: 10)) {
        fail('timed out waiting for: $what');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// An account with one open location, suspended, its space loading.
  Future<
    ({
      AnySyncAccount a,
      AnySyncLocation loc,
      RagIndex i,
      FakeDevice d,
      List<AnySyncFollowerEvent> events,
      StreamSubscription<AnySyncFollowerEvent> sub,
    })
  >
  suspendedLoading({
    Duration spaceOpenWait = const Duration(seconds: 10),
  }) async {
    final a = await w.open('a', spaceOpenWait: spaceOpenWait);
    final s = await a.createSpace('s');
    final loc = AnySyncLocation(spaceId: s.id, indexName: 'n');
    final i = await openVectors(a, loc);
    await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
    final events = <AnySyncFollowerEvent>[];
    final sub = a.followerEvents().listen(events.add);
    expect(await a.suspend(), AnySyncAccountState.suspended);
    final d = w.device('a')..loading.add(s.id);
    return (a: a, loc: loc, i: i, d: d, events: events, sub: sub);
  }

  test('resume waits for the spaces of open locations to load', () async {
    final t = await suspendedLoading();
    var done = false;
    final resumed = t.a.resume().whenComplete(() => done = true);
    await eventually(() => t.d.isOpen, 'the SDK reopened');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(done, isFalse, reason: 'resume returned before the load ended');
    t.d.loading.remove(t.loc.spaceId);
    expect(await resumed, AnySyncAccountState.open);
    // No retry: the space is loaded when resume returns.
    await t.i.addVector(id: 'y', embedding: [1, 0, 0, 0], content: 'Y');
    await eventually(() => t.d.watched.contains(t.loc.spaceId), 'watched');
    expect(t.events.map((e) => e.error), isEmpty);
    await t.sub.cancel();
    await t.i.dispose();
    await t.a.close();
  });

  test('a space still loading after spaceOpenWait: resume returns, the '
      'location\'s calls are not ready, the follower says the space is '
      'still loading; watched and recovered once it loads', () async {
    final t = await suspendedLoading(
      spaceOpenWait: const Duration(milliseconds: 300),
    );
    final sw = Stopwatch()..start();
    expect(await t.a.resume(), AnySyncAccountState.open);
    expect(sw.elapsed, greaterThanOrEqualTo(const Duration(milliseconds: 300)));
    await expectLater(
      t.i.addVector(id: 'y', embedding: [1, 0, 0, 0], content: 'Y'),
      notReady(AnySyncNotReadyReason.loading),
    );
    // A load that outlasts spaceOpenWait is not silent.
    await eventually(() => t.events.isNotEmpty, 'a follower event');
    expect(t.events.first.error, contains('still loading'));
    expect(
      (await t.a.locationStatus(t.loc)).lastFollowerError,
      contains('still loading'),
    );
    expect(t.d.watched, isEmpty);
    t.d.loading.remove(t.loc.spaceId);
    await eventually(() => t.d.watched.contains(t.loc.spaceId), 'watched');
    await eventually(
      () => t.events.last.error == null,
      'the follower recovered',
    );
    await t.i.addVector(id: 'y', embedding: [1, 0, 0, 0], content: 'Y');
    await t.sub.cancel();
    await t.i.dispose();
    await t.a.close();
  });

  test('a sync status event during resume\'s loads starts no watch and wakes '
      'no follower', () async {
    final t = await suspendedLoading();
    final resumed = t.a.resume();
    await eventually(() => t.d.isOpen, 'the SDK reopened');
    t.d.emit({
      'kind': 'syncStatus',
      ...w.runtimeOf('a').sdkImpl.spaceStatus(t.loc.spaceId),
    });
    // Past the follower's 200 ms debounce, the space still loading.
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    expect(t.events.map((e) => e.error), isEmpty);
    expect(t.d.watched, isEmpty);
    t.d.loading.remove(t.loc.spaceId);
    expect(await resumed, AnySyncAccountState.open);
    await eventually(() => t.d.watched.contains(t.loc.spaceId), 'watched');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(t.events.map((e) => e.error), isEmpty);
    expect((await t.a.locationStatus(t.loc)).lastFollowerError, isNull);
    await t.sub.cancel();
    await t.i.dispose();
    await t.a.close();
  });

  test('a suspend during resume\'s loads starts its close at once; the '
      'suspended account then watches nothing (iOS: the close waits for '
      'the load natively)', () async {
    debugAnyHostIsAndroid = false;
    try {
      final t = await suspendedLoading();
      final resumed = t.a.resume();
      await eventually(() => t.d.isOpen, 'the SDK reopened');
      final suspended = t.a.suspend();
      // The native close has begun (it waits for the load natively).
      await eventually(() => t.d.closing, 'the native close began');
      t.d.loading.remove(t.loc.spaceId);
      expect(await suspended, AnySyncAccountState.suspended);
      expect(await resumed, AnySyncAccountState.suspended);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(t.events.map((e) => e.error), isEmpty);
      expect(t.d.watched, isEmpty);
      await t.sub.cancel();
      await t.i.dispose();
      await t.a.close();
    } finally {
      debugAnyHostIsAndroid = null;
    }
  });

  test('on Android a suspend during resume\'s loads ends them: it '
      'completes while the load never does', () async {
    debugAnyHostIsAndroid = true;
    try {
      final t = await suspendedLoading();
      final resumed = t.a.resume();
      await eventually(() => t.d.isOpen, 'the SDK reopened');
      expect(await t.a.suspend(), AnySyncAccountState.suspended);
      expect(await resumed, AnySyncAccountState.suspended);
      expect(t.d.isOpen, isFalse);
      expect(t.d.loading, contains(t.loc.spaceId));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(t.events.map((e) => e.error), isEmpty);
      expect(t.d.watched, isEmpty);
      t.d.loading.remove(t.loc.spaceId);
      await t.sub.cancel();
      await t.i.dispose();
      await t.a.close();
    } finally {
      debugAnyHostIsAndroid = null;
    }
  });

  test('with a short spaceOpenWait a background load does not spin', () async {
    final t = await suspendedLoading(
      spaceOpenWait: const Duration(milliseconds: 50),
    );
    expect(await t.a.resume(), AnySyncAccountState.open);
    final sdk = w.runtimeOf('a').sdkImpl;
    final starts = sdk.resolveStarts;
    await Future<void>.delayed(const Duration(milliseconds: 1000));
    // At most one resolve per 250 ms, with slack for a loaded runner.
    expect(sdk.resolveStarts - starts, lessThanOrEqualTo(6));
    t.d.loading.remove(t.loc.spaceId);
    await eventually(() => t.d.watched.contains(t.loc.spaceId), 'watched');
    await t.sub.cancel();
    await t.i.dispose();
    await t.a.close();
  });

  test('a second resume waits for the first one\'s loads', () async {
    final t = await suspendedLoading();
    final first = t.a.resume();
    await eventually(() => t.d.isOpen, 'the SDK reopened');
    var done = false;
    final second = t.a.resume().whenComplete(() => done = true);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(done, isFalse, reason: 'the second resume did not wait');
    t.d.loading.remove(t.loc.spaceId);
    expect(await second, AnySyncAccountState.open);
    await t.i.addVector(id: 'y', embedding: [1, 0, 0, 0], content: 'Y');
    expect(await first, AnySyncAccountState.open);
    await t.sub.cancel();
    await t.i.dispose();
    await t.a.close();
  });

  test('a space load that fails does not fail resume; it is reported on '
      'followerEvents and by the location\'s calls', () async {
    final t = await suspendedLoading();
    t.d.loadFailures[t.loc.spaceId] = () => AnyShimException(
      'any_shim_space_resolve_start',
      AnyShimStatus.io.code,
      'disk gone',
    );
    t.d.loading.remove(t.loc.spaceId);
    expect(await t.a.resume(), AnySyncAccountState.open);
    await eventually(() => t.events.isNotEmpty, 'a follower event');
    expect(t.events.first.error, contains('loading the space failed'));
    expect(t.events.first.error, contains('disk gone'));
    await expectLater(
      t.i.addVector(id: 'y', embedding: [1, 0, 0, 0], content: 'Y'),
      throwsA(
        isA<AnySyncException>()
            .having((e) => e, 'type', isNot(isA<AnySyncNotReadyException>()))
            .having((e) => e.message, 'message', contains('disk gone')),
      ),
    );
    expect(t.d.watched, isEmpty);
    // The load is tried again: once it succeeds the space is watched and
    // the follower recovers.
    t.d.loadFailures.clear();
    await eventually(() => t.d.watched.contains(t.loc.spaceId), 'watched');
    await eventually(
      () => t.events.isNotEmpty && t.events.last.error == null,
      'the follower recovered',
    );
    await t.sub.cancel();
    await t.i.dispose();
    await t.a.close();
  });

  test('an error of another kind from a resume load does not fail this '
      'resume or a later one', () async {
    final t = await suspendedLoading();
    t.d.loadFailures[t.loc.spaceId] = () => StateError('worker gone');
    t.d.loading.remove(t.loc.spaceId);
    expect(await t.a.resume(), AnySyncAccountState.open);
    expect(await t.a.resume(), AnySyncAccountState.open);
    await eventually(() => t.events.isNotEmpty, 'a follower event');
    expect(t.events.first.error, contains('worker gone'));
    // Tried again like any failure: a load never ends without the space
    // loading, so the location is not left unwatched.
    t.d.loadFailures.clear();
    await eventually(() => t.d.watched.contains(t.loc.spaceId), 'watched');
    await t.sub.cancel();
    await t.i.dispose();
    await t.a.close();
  });

  test('resume waits only for the first round of a failing load', () async {
    final t = await suspendedLoading();
    t.d.loadFailures[t.loc.spaceId] = () => AnyShimException(
      'any_shim_space_resolve_start',
      AnyShimStatus.io.code,
      'disk gone',
    );
    t.d.loading.remove(t.loc.spaceId);
    final sw = Stopwatch()..start();
    expect(await t.a.resume(), AnySyncAccountState.open);
    // spaceOpenWait is 10 s; the first round failed at once.
    expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
    t.d.loadFailures.clear();
    await t.sub.cancel();
    await t.i.dispose();
    await t.a.close();
  });

  test('a load sleeping after a failure is woken when another open needs '
      'the space', () async {
    final base = debugEventsBackoffBase;
    debugEventsBackoffBase = const Duration(seconds: 60);
    try {
      final t = await suspendedLoading();
      t.d.loadFailures[t.loc.spaceId] = () => AnyShimException(
        'any_shim_space_resolve_start',
        AnyShimStatus.io.code,
        'disk gone',
      );
      t.d.loading.remove(t.loc.spaceId);
      expect(await t.a.resume(), AnySyncAccountState.open);
      await eventually(() => t.events.isNotEmpty, 'a follower event');
      t.d.loadFailures.clear();
      // The load sleeps 60 s now; opening another location of the space
      // loads it, and the sleeping load is tried again at once.
      final j = await openVectors(
        t.a,
        AnySyncLocation(spaceId: t.loc.spaceId, indexName: 'm'),
      );
      await eventually(() => t.d.watched.contains(t.loc.spaceId), 'watched');
      await j.dispose();
      await t.sub.cancel();
      await t.i.dispose();
      await t.a.close();
    } finally {
      debugEventsBackoffBase = base;
    }
  });

  test('a sync status event while a failed load waits to retry starts no '
      'watch', () async {
    final base = debugEventsBackoffBase;
    debugEventsBackoffBase = const Duration(seconds: 60);
    try {
      final t = await suspendedLoading();
      t.d.loadFailures[t.loc.spaceId] = () => AnyShimException(
        'any_shim_space_resolve_start',
        AnyShimStatus.io.code,
        'disk gone',
      );
      t.d.loading.remove(t.loc.spaceId);
      expect(await t.a.resume(), AnySyncAccountState.open);
      await eventually(() => t.events.isNotEmpty, 'the load failed');
      t.d.emit({
        'kind': 'syncStatus',
        ...w.runtimeOf('a').sdkImpl.spaceStatus(t.loc.spaceId),
      });
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(t.d.watched, isEmpty);
      expect(
        t.events.map((e) => e.error),
        everyElement(isNot(contains('watching the space failed'))),
      );
      t.d.loadFailures.clear();
      await t.sub.cancel();
      await t.i.dispose();
      await t.a.close();
    } finally {
      debugEventsBackoffBase = base;
    }
  });

  test('a load failing with an error the shim does not classify is tried '
      'again', () async {
    final t = await suspendedLoading();
    t.d.loadFailures[t.loc.spaceId] = () => AnyShimException(
      'any_shim_space_resolve_start',
      AnyShimStatus.internal.code,
      'peer gone mid-pull',
    );
    t.d.loading.remove(t.loc.spaceId);
    expect(await t.a.resume(), AnySyncAccountState.open);
    final sdk = w.runtimeOf('a').sdkImpl;
    final starts = sdk.resolveStarts;
    await eventually(() => sdk.resolveStarts > starts + 1, 'retried');
    t.d.loadFailures.clear();
    await eventually(() => t.d.watched.contains(t.loc.spaceId), 'watched');
    await t.sub.cancel();
    await t.i.dispose();
    await t.a.close();
  });

  test(
    'a space that stays loading is not resolved round after round',
    () async {
      final base = debugEventsBackoffBase;
      debugEventsBackoffBase = const Duration(seconds: 1);
      try {
        final t = await suspendedLoading(
          spaceOpenWait: const Duration(milliseconds: 300),
        );
        final sdk = w.runtimeOf('a').sdkImpl;
        final starts = sdk.resolveStarts;
        expect(await t.a.resume(), AnySyncAccountState.open);
        await Future<void>.delayed(const Duration(seconds: 3));
        // Rounds back off (1 s, 2 s, ...): not one resolve per 300 ms, which
        // kept the SDK worker busy and sent an event per round.
        expect(sdk.resolveStarts - starts, lessThanOrEqualTo(3));
        expect(t.events.length, lessThanOrEqualTo(3));
        t.d.loading.remove(t.loc.spaceId);
        await t.sub.cancel();
        await t.i.dispose();
        await t.a.close();
      } finally {
        debugEventsBackoffBase = base;
      }
    },
  );

  test('opening another location of a loaded space keeps a failing '
      'follower\'s backoff', () async {
    final base = debugFollowerBackoffBase;
    debugFollowerBackoffBase = const Duration(seconds: 60);
    try {
      final a = await w.open('a');
      final s = await a.createSpace('s');
      final i = await openVectors(
        a,
        AnySyncLocation(spaceId: s.id, indexName: 'n'),
      );
      final events = <AnySyncFollowerEvent>[];
      final sub = a.followerEvents().listen(events.add);
      final d = w.device('a');
      d.loadFailures[s.id] = () =>
          AnyShimException('fake', AnyShimStatus.io.code, 'disk gone');
      d.emit({'kind': 'overflow'});
      await eventually(() => events.isNotEmpty, 'the follower failed');
      d.loadFailures.clear();
      final j = await openVectors(
        a,
        AnySyncLocation(spaceId: s.id, indexName: 'm'),
      );
      await Future<void>.delayed(const Duration(seconds: 1));
      // Its retry is 60 s away: the other open did not pull it early.
      expect(
        events.where((e) => e.location?.indexName == 'n').last.error,
        isNotNull,
      );
      await j.dispose();
      await sub.cancel();
      await i.dispose();
      await a.close();
    } finally {
      debugFollowerBackoffBase = base;
    }
  });

  test('an open that fails on its space\'s load reports no follower '
      'error', () async {
    final a = await w.open('a', spaceOpenWait: const Duration(seconds: 2));
    final s = await a.createSpace('s');
    final events = <AnySyncFollowerEvent>[];
    final sub = a.followerEvents().listen(events.add);
    final d = w.device('a');
    d.loadFailures[s.id] = () => AnyShimException(
      'any_shim_space_resolve_start',
      AnyShimStatus.io.code,
      'disk gone',
    );
    await expectLater(
      openVectors(a, AnySyncLocation(spaceId: s.id, indexName: 'n')),
      throwsA(isA<AnySyncException>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(events.map((e) => e.error), isEmpty);
    d.loadFailures.clear();
    await sub.cancel();
    await a.close();
  });

  test('opening a location whose space loads within spaceOpenWait reports '
      'no follower error', () async {
    final a = await w.open('a', spaceOpenWait: const Duration(seconds: 10));
    final s = await a.createSpace('s');
    final events = <AnySyncFollowerEvent>[];
    final sub = a.followerEvents().listen(events.add);
    final d = w.device('a')..loading.add(s.id);
    final opened = openVectors(
      a,
      AnySyncLocation(spaceId: s.id, indexName: 'n'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    d.loading.remove(s.id);
    final i = await opened;
    await eventually(() => d.watched.contains(s.id), 'watched');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(events.map((e) => e.error), isEmpty);
    await sub.cancel();
    await i.dispose();
    await a.close();
  });

  test('the account closes before its store: search works until the store '
      'closes', () async {
    final a = await w.open('a');
    final s = await a.createSpace('s');
    final i = await openVectors(
      a,
      AnySyncLocation(spaceId: s.id, indexName: 'n'),
    );
    await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
    await a.close();
    expect(await idsOf(i, [1, 0, 0, 0]), ['x']);
    await expectLater(
      i.addVector(id: 'y', embedding: [1, 0, 0, 0], content: 'Y'),
      throwsA(isA<AnySyncClosedException>()),
    );
    await i.dispose();
    expect(w.runtimeOf('a').disposed, isTrue);
  });

  test('unknown and loading spaces are not ready', () async {
    final a = await w.open('a');
    await expectLater(
      openVectors(a, AnySyncLocation(spaceId: 'nosuch.space', indexName: 'n')),
      notReady(AnySyncNotReadyReason.unknownSpace),
    );
    final s = await a.createSpace('s');
    w.device('a').loading.add(s.id);
    await expectLater(
      openVectors(a, AnySyncLocation(spaceId: s.id, indexName: 'n')),
      notReady(AnySyncNotReadyReason.loading),
    );
    // The failed open leaves no load running in the background: no
    // location of the space is open.
    final sdk = w.runtimeOf('a').sdkImpl;
    final starts = sdk.resolveStarts;
    await Future<void>.delayed(const Duration(milliseconds: 1000));
    expect(sdk.resolveStarts, starts);
    w.device('a').loading.remove(s.id);
    // The failed open's background load ends with no location of the
    // space open: nothing is watched for it.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(w.device('a').watched, isEmpty);
    await (await openVectors(
      a,
      AnySyncLocation(spaceId: s.id, indexName: 'n'),
    )).dispose();
  });

  group('the publish gate', () {
    test('a device that synced with a peer once, alone now, may not '
        'publish', () async {
      final a = await w.open('a');
      final s = await a.createSpace('s');
      final b = await w.open('b');
      w.net.link(w.device('a'), w.device('b'));
      await b.spaces(sync: true);
      await b.spaceStatus(s.id);
      w.net.sync(w.device('a'), w.device('b'));
      w.net.unlink(w.device('a'), w.device('b'));
      expect((await b.spaceStatus(s.id)).everPeerSynced, isTrue);
      await expectLater(
        openVectors(b, AnySyncLocation(spaceId: s.id, indexName: 'n')),
        notReady(AnySyncNotReadyReason.manifestNotSynced),
      );
      // A converged round with the peer: nobody has the manifest, publish.
      w.net.link(w.device('a'), w.device('b'));
      final i = await openVectors(
        b,
        AnySyncLocation(spaceId: s.id, indexName: 'n'),
      );
      await i.dispose();
    });

    test('the creator binds alone (S3)', () async {
      final a = await w.open('a');
      final s = await a.createSpace('s');
      expect((await a.spaceStatus(s.id)).createdHere, isTrue);
      final i = await openVectors(
        a,
        AnySyncLocation(spaceId: s.id, indexName: 'n'),
      );
      final m = (await a.locationStatus(
        AnySyncLocation(spaceId: s.id, indexName: 'n'),
      )).manifest!;
      expect(m.documents, EmbeddingModality.text);
      expect(m.profiles.single.id, profile4.id);
      await i.dispose();
    });

    test('a converged peer manifest is used, not overwritten', () async {
      final p = await pair(w);
      final m = (await p.b.locationStatus(p.loc)).manifest!;
      expect(m.profiles, hasLength(1));
    });
  });

  test(
    'a reader binds when nothing needs publishing, and cannot write',
    () async {
      final p = await pair(w);
      await p.ib.dispose();
      final c = await w.open('c');
      w.net.link(w.device('a'), w.device('c'));
      await c.spaces(sync: true);
      w.device('c').readOnly = true;
      final ic = await openVectors(c, p.loc);
      await expectLater(
        ic.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X'),
        throwsA(isA<AnySyncReadOnlyException>()),
      );
      await expectLater(
        openVectors(
          c,
          AnySyncLocation(spaceId: p.loc.spaceId, indexName: 'other'),
        ),
        throwsA(isA<AnySyncReadOnlyException>()),
      );
      await ic.dispose();
    },
  );

  test('a reader whose location was deleted gets read-only errors, not '
      '"reopen"', () async {
    final p = await pair(w);
    await p.ia.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
    await p.sync();
    final c = await w.open('c');
    w.net.link(w.device('a'), w.device('c'));
    await c.spaces(sync: true);
    w.device('c').readOnly = true;
    // Bound once while the manifest was there.
    await (await openVectors(c, p.loc)).dispose();
    await p.ia.dispose();
    await p.ib.dispose();
    await p.a.deleteLocation(p.loc);
    w.net.sync(w.device('a'), w.device('c'));
    // The reopen finds no manifest and cannot publish one.
    final ic = await openVectors(c, p.loc);
    await expectLater(
      ic.addVector(id: 'y', embedding: [1, 0, 0, 0], content: 'Y'),
      throwsA(isA<AnySyncReadOnlyException>()),
    );
    await expectLater(
      ic.remove(id: 'x'),
      throwsA(isA<AnySyncReadOnlyException>()),
    );
    await ic.dispose();
  });

  test('compact deletes dominated objects, keeps a superseded one whose '
      'successor has not synced (D10), repairs blank bodies', () async {
    final a = await w.open('a', writeDisplayBody: true);
    final s = await a.createSpace('s');
    final loc = AnySyncLocation(spaceId: s.id, indexName: 'n');
    final i = await openVectors(a, loc);
    final space = w.device('a').space(s.id);
    w.runtimeOf('a').sdkImpl.failBodies = true;
    await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'v1');
    w.runtimeOf('a').sdkImpl.failBodies = false;
    await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'v2');
    await i.addVector(id: 'y', embedding: [0, 1, 0, 0], content: 'Y');
    w.runtimeOf('a').sdkImpl.failBodies = true;
    await i.addVector(id: 'z', embedding: [0, 1, 0, 0], content: 'Z');
    w.runtimeOf('a').sdkImpl.failBodies = false;
    // A peer's older version of y: dominated, and no supersede waits on it.
    craftDoc(space, indexName: 'n', key: 'y', rev: 5, content: 'old y');
    await a.pull(loc);
    var st = await a.locationStatus(loc);
    expect(st.dominatedObjects, 2);
    expect(st.pendingSupersedeDeletes, 1);
    expect(st.blankBodies, 2);
    final c = await a.compact(loc);
    expect(c.deleted, 1, reason: 'the peer object; v1 waits for v2 to sync');
    expect(c.bodiesRepaired, 1, reason: 'the superseded one gets none');
    expect(docObjects(space).map(contentOf).toSet(), {'v1', 'v2', 'Y', 'Z'});
    expect(docObjects(space).firstWhere((o) => contentOf(o) == 'Z').body, 'Z');
    st = await a.locationStatus(loc);
    expect(st.dominatedObjects, 1);
    expect(st.pendingSupersedeDeletes, 1);
    // v1 keeps its mark: it may be the winner again (D-R12).
    expect(st.blankBodies, 1);
    expect(await idsOf(i, [1, 0, 0, 0]), containsAll(['x', 'y', 'z']));
  });

  test('locationStatus reports totals', () async {
    final p = await pair(w);
    await p.ia.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
    await p.ia.remove(id: 'x');
    final st = await p.a.locationStatus(p.loc);
    expect(st.documents, 0);
    expect(st.tombstones, 1);
    expect(st.lastPull, isNotNull);
    expect(st.rebuilding, isFalse);
    expect(st.conflict, isNull);
    expect(st.firstPullPending, isFalse);
  });

  test('syncNow reports the peer round and the pull', () async {
    final p = await pair(w);
    await p.ia.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
    final r = await p.b.syncNow(p.loc);
    expect(r.reachedPeer, isTrue);
    expect(r.timedOut, isFalse);
    expect(r.pull.applied, 1);
    expect(await idsOf(p.ib, [1, 0, 0, 0]), ['x']);
  });

  test('spaces: local and with peers', () async {
    final a = await w.open('a');
    final s = await a.createSpace('notes');
    final b = await w.open('b');
    expect((await b.spaces()).spaces, isEmpty);
    w.net.link(w.device('a'), w.device('b'));
    final list = await b.spaces(sync: true);
    expect(list.spaces.map((x) => x.id), [s.id]);
    expect(list.timedOut, isFalse);
  });
}
