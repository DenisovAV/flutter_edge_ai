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

  test('resume waits for the spaces of open locations to load', () async {
    final a = await w.open('a');
    final s = await a.createSpace('s');
    final loc = AnySyncLocation(spaceId: s.id, indexName: 'n');
    final i = await openVectors(a, loc);
    expect(await a.suspend(), AnySyncAccountState.suspended);
    // The reopened SDK loads the space again; the load ends well within
    // spaceOpenWait (300 ms here), after resume() has asked for it.
    final d = w.device('a')..loading.add(s.id);
    final loaded = Timer(const Duration(milliseconds: 100), () {
      d.loading.remove(s.id);
    });
    expect(await a.resume(), AnySyncAccountState.open);
    expect(d.loading, isEmpty);
    await i.addVector(id: 'y', embedding: [1, 0, 0, 0], content: 'Y');
    expect(await idsOf(i, [1, 0, 0, 0]), ['y']);
    loaded.cancel();
    await i.dispose();
    await a.close();
  });

  test('a sync status event during resume\'s space loads starts no watch '
      'on a loading space', () async {
    final a = await w.open('a', spaceOpenWait: const Duration(seconds: 10));
    final s = await a.createSpace('s');
    final i = await openVectors(
      a,
      AnySyncLocation(spaceId: s.id, indexName: 'n'),
    );
    final events = <AnySyncFollowerEvent>[];
    final sub = a.followerEvents().listen(events.add);
    expect(await a.suspend(), AnySyncAccountState.suspended);
    final d = w.device('a')..loading.add(s.id);
    final resumed = a.resume();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    d.emit({
      'kind': 'syncStatus',
      ...w.runtimeOf('a').sdkImpl.spaceStatus(s.id),
    });
    await Future<void>.delayed(const Duration(milliseconds: 200));
    d.loading.remove(s.id);
    expect(await resumed, AnySyncAccountState.open);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(events, isEmpty);
    expect(d.watched, {s.id});
    await sub.cancel();
    await i.dispose();
    await a.close();
  });

  test(
    'a suspend during resume\'s space waits starts its close at once',
    () async {
      final a = await w.open('a', spaceOpenWait: const Duration(seconds: 10));
      final s = await a.createSpace('s');
      final i = await openVectors(
        a,
        AnySyncLocation(spaceId: s.id, indexName: 'n'),
      );
      final events = <AnySyncFollowerEvent>[];
      final sub = a.followerEvents().listen(events.add);
      expect(await a.suspend(), AnySyncAccountState.suspended);
      final d = w.device('a')..loading.add(s.id);
      final resumed = a.resume();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(d.isOpen, isTrue);
      final suspended = a.suspend();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      // The native close has begun (it waits for the load natively).
      expect(d.closing, isTrue);
      d.loading.remove(s.id);
      expect(await suspended, AnySyncAccountState.suspended);
      expect(await resumed, AnySyncAccountState.suspended);
      // The suspended account starts no watch and no follower pull.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(events, isEmpty);
      expect(d.watched, isEmpty);
      await sub.cancel();
      await i.dispose();
      await a.close();
    },
  );

  test('a second resume waits for the first one\'s space loads', () async {
    final a = await w.open('a');
    final s = await a.createSpace('s');
    final i = await openVectors(
      a,
      AnySyncLocation(spaceId: s.id, indexName: 'n'),
    );
    expect(await a.suspend(), AnySyncAccountState.suspended);
    final d = w.device('a')..loading.add(s.id);
    final loaded = Timer(const Duration(milliseconds: 100), () {
      d.loading.remove(s.id);
    });
    final first = a.resume();
    expect(await a.resume(), AnySyncAccountState.open);
    expect(d.loading, isEmpty);
    await i.addVector(id: 'y', embedding: [1, 0, 0, 0], content: 'Y');
    expect(await first, AnySyncAccountState.open);
    loaded.cancel();
    await i.dispose();
    await a.close();
  });

  test('a resume whose space loads slowly reports no follower error', () async {
    final a = await w.open('a');
    final s = await a.createSpace('s');
    final i = await openVectors(
      a,
      AnySyncLocation(spaceId: s.id, indexName: 'n'),
    );
    final events = <AnySyncFollowerEvent>[];
    final sub = a.followerEvents().listen(events.add);
    expect(await a.suspend(), AnySyncAccountState.suspended);
    final d = w.device('a')..loading.add(s.id);
    final loaded = Timer(const Duration(milliseconds: 100), () {
      d.loading.remove(s.id);
    });
    expect(await a.resume(), AnySyncAccountState.open);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(events, isEmpty);
    loaded.cancel();
    await sub.cancel();
    await i.dispose();
    await a.close();
  });

  test('a space still loading after spaceOpenWait does not fail resume; '
      'its calls are not ready until it loads', () async {
    final a = await w.open('a');
    final s = await a.createSpace('s');
    final loc = AnySyncLocation(spaceId: s.id, indexName: 'n');
    final i = await openVectors(a, loc);
    expect(await a.suspend(), AnySyncAccountState.suspended);
    final d = w.device('a')..loading.add(s.id);
    final sw = Stopwatch()..start();
    expect(await a.resume(), AnySyncAccountState.open);
    expect(sw.elapsed, greaterThanOrEqualTo(const Duration(milliseconds: 300)));
    await expectLater(
      i.addVector(id: 'y', embedding: [1, 0, 0, 0], content: 'Y'),
      notReady(AnySyncNotReadyReason.loading),
    );
    d.loading.remove(s.id);
    await i.addVector(id: 'y', embedding: [1, 0, 0, 0], content: 'Y');
    await i.dispose();
    await a.close();
  });

  test('a space load that fails does not fail resume; the location\'s next '
      'call reports it', () async {
    final a = await w.open('a');
    final s = await a.createSpace('s');
    final loc = AnySyncLocation(spaceId: s.id, indexName: 'n');
    final i = await openVectors(a, loc);
    expect(await a.suspend(), AnySyncAccountState.suspended);
    final d = w.device('a');
    final space = d.spaces.remove(s.id)!;
    expect(await a.resume(), AnySyncAccountState.open);
    await expectLater(
      i.addVector(id: 'y', embedding: [1, 0, 0, 0], content: 'Y'),
      throwsA(isA<AnySyncException>()),
    );
    d.spaces[s.id] = space;
    await i.addVector(id: 'y', embedding: [1, 0, 0, 0], content: 'Y');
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
    w.device('a').loading.remove(s.id);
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
