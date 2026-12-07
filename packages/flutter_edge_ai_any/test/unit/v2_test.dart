// 0.2 rules: created roots and found manifests (forks and duplicates
// merged), the 0.1 refusal, display bodies off by default, deleteLocation.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_edge_ai_any/flutter_edge_ai_any.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:flutter_edge_ai_any/src/native/any_status.dart';

import 'package:flutter_edge_ai_any/src/native/any_native.dart'
    show debugAnyBeforeMergeLock, debugAnyResolveRetry;

import '../support/harness.dart';

void main() {
  late World w;
  setUp(() => w = World());
  tearDown(() => w.dispose());

  Future<(AnySyncAccount, AnySyncLocation, FakeSpace)> one({
    bool body = false,
  }) async {
    final a = await w.open('a', writeDisplayBody: body);
    final s = await a.createSpace('s');
    return (
      a,
      AnySyncLocation(spaceId: s.id, indexName: 'n'),
      w.device('a').space(s.id),
    );
  }

  List<FakeObject> manifestsOf(FakeSpace s, String name) => [
    for (final o in s.objects.values)
      if (!o.deleted && o.scalars['loc']?.value == name) o,
  ];

  group('display bodies', () {
    test('off by default: no body is written', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      expect(docObjects(s).single.body, isNull);
    });

    test('on: the body is the content', () async {
      final (a, loc, s) = await one(body: true);
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      expect(docObjects(s).single.body, 'X');
    });

    test('off: compact repairs no body, a mark from an earlier open with '
        'bodies on stays', () async {
      var a = await w.open('a', writeDisplayBody: true);
      final sp = await a.createSpace('s');
      final loc = AnySyncLocation(spaceId: sp.id, indexName: 'n');
      var i = await openVectors(a, loc);
      w.runtimeOf('a').sdkImpl.failBodies = true;
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.dispose();
      await a.close();
      a = await w.open('a');
      i = await openVectors(a, loc);
      w.runtimeOf('a').sdkImpl.failBodies = false;
      final c = await a.compact(loc);
      expect(c.bodiesRepaired, 0);
      expect(docObjects(w.device('a').space(sp.id)).single.body, isNull);
      expect((await a.locationStatus(loc)).blankBodies, 1);
    });
  });

  group('manifests', () {
    test('the first publish creates one manifest found by its name', () async {
      final (a, loc, s) = await one();
      await openVectors(a, loc);
      final ms = manifestsOf(s, 'n');
      expect(ms, hasLength(1));
      expect(ms.single.typeId, locRoot);
      expect(ms.single.derived, isFalse);
    });

    test('a duplicate manifest is merged into the canonical one and the '
        'location keeps working', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      final canonical = manifestsOf(s, 'n').single;
      // A second device published the first manifest at the same time:
      // a larger id, with a field leaf the canonical one lacks.
      final dup = FakeObject('zzzz-dup', locRoot)
        ..scalars['loc'] = FakeVal('n')
        ..leaves['fields'] = {
          'extra': FakeVal({'fmt': 1, 'name': 'e', 'type': 'string'}),
        };
      s.objects[dup.id] = dup;
      s.change(dup.id);
      final merges = w.runtimeOf('a').sdkImpl.mergeCalls;
      await a.pull(loc);
      expect(w.runtimeOf('a').sdkImpl.mergeCalls, greaterThan(merges));
      expect(canonical.leaves['fields']!.keys, contains('extra'));
      expect(await idsOf(i, [1, 0, 0, 0]), ['x']);
    });

    test('a reopen checks the binding against the manifest it moves to, '
        'not the one it had', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.dispose();
      // Another device's concurrent first manifest, canonical (smaller id),
      // declaring another modality for this location.
      final other = FakeObject('0000-first', locRoot)
        ..scalars['loc'] = FakeVal('n')
        ..leaves['core'] = {
          'image': FakeVal({'fmt': 1}),
        };
      s.objects[other.id] = other;
      s.change(other.id);
      await expectLater(
        openVectors(a, loc),
        throwsA(isA<AnySyncConflictException>()),
      );
    });

    test('a merged fork is resolved: later pulls run no merge', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      s.claimLoser(doc: 'docloser');
      craftDoc(s, indexName: 'n', key: 'y', rev: 5, type: 'docloser');
      final sdk = w.runtimeOf('a').sdkImpl;
      await a.pull(loc);
      expect(s.resolvedRoots, contains('docloser'));
      expect(
        s.objects.values.where((o) => !o.deleted && o.typeId == 'docloser'),
        isEmpty,
      );
      final work = sdk.mergeWork;
      for (var k = 0; k < 3; k++) {
        await a.pull(loc);
      }
      expect(sdk.mergeWork, work, reason: 'no loser left: no merge pass');
    });

    test('a loser holding a document that has not arrived stays until it '
        'moves', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      s.claimLoser(doc: 'docloser');
      s.objects['half'] = FakeObject('half', 'docloser')
        ..leaves['vecs'] = {'p': FakeVal(<String, Object?>{})};
      s.change('half');
      await a.pull(loc);
      expect(s.resolvedRoots, isNot(contains('docloser')));
      expect((await a.locationStatus(loc)).pendingMoves, 1);
      s.objects['half']!.scalars['doc'] = FakeVal(
        '{"fmt":1,"loc":"n","key":"h","rev":7,"mod":"text","content":"H",'
        '"meta":null}',
      );
      s.change('half');
      await a.pull(loc);
      expect(s.resolvedRoots, contains('docloser'));
      expect((await a.locationStatus(loc)).pendingMoves, 0);
    });

    test('a device whose space has not converged moves documents but '
        'resolves nothing', () async {
      final p = await pair(w);
      await p.ia.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await p.sync();
      p.sb.claimLoser(doc: 'docloser');
      craftDoc(p.sb, indexName: 'n', key: 'y', rev: 5, type: 'docloser');
      final sdk = w.runtimeOf('b').sdkImpl;
      p.db.neverConverges = true;
      await p.b.pull(p.loc);
      expect(
        p.sb.objects.values.where((o) => !o.deleted && o.typeId == 'docloser'),
        isEmpty,
        reason: 'the move does not wait for the gate',
      );
      expect(sdk.resolveCalls, 0);
      expect(p.sb.resolvedRoots, isNot(contains('docloser')));
      // Converged: the next open's merge resolves it.
      p.db.neverConverges = false;
      debugAnyResolveRetry = Duration.zero;
      addTearDown(() => debugAnyResolveRetry = const Duration(seconds: 60));
      await p.ib.dispose();
      await openVectors(p.b, p.loc);
      expect(sdk.resolveCalls, greaterThan(0));
      expect(p.sb.resolvedRoots, contains('docloser'));
    });

    test('a refused ResolveLoser is recorded and refuses no open', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      s.claimLoser(doc: 'docloser');
      craftDoc(s, indexName: 'n', key: 'y', rev: 5, type: 'docloser');
      w.runtimeOf('a').sdkImpl.failResolve = true;
      await a.pull(loc);
      expect(
        (await a.locationStatus(loc)).lastFollowerError,
        contains('resolving'),
      );
      await openVectors(
        a,
        AnySyncLocation(spaceId: loc.spaceId, indexName: 'other'),
      );
    });

    test(
      'a loser whose tree has not arrived waits, without an error',
      () async {
        final (a, loc, s) = await one();
        final i = await openVectors(a, loc);
        await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
        s.claimLoser(doc: 'docloser');
        final sdk = w.runtimeOf('a').sdkImpl..loserNotSynced.add('docloser');
        await a.pull(loc);
        expect(s.resolvedRoots, isNot(contains('docloser')));
        expect((await a.locationStatus(loc)).lastFollowerError, isNull);
        sdk.loserNotSynced.clear();
        debugAnyResolveRetry = Duration.zero;
        addTearDown(() => debugAnyResolveRetry = const Duration(seconds: 60));
        await a.pull(loc);
        expect(s.resolvedRoots, contains('docloser'));
      },
    );

    test('the gate runs once a minute per space, whichever location asks, '
        'and its failure is not the pull\'s', () async {
      final p = await pair(w);
      await p.ia.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await p.sync();
      final other = AnySyncLocation(spaceId: p.loc.spaceId, indexName: 'm');
      await openVectors(p.b, other);
      p.sb.claimLoser(doc: 'docloser');
      craftDoc(p.sb, indexName: 'n', key: 'y', rev: 5, type: 'docloser');
      final sdk = w.runtimeOf('b').sdkImpl..failSyncHeads = true;
      final before = sdk.syncHeadsCalls;
      await p.b.pull(p.loc);
      await p.b.pull(other);
      await p.b.pull(p.loc);
      expect(sdk.syncHeadsCalls - before, 1);
      expect(sdk.resolveCalls, 0);
      expect(p.sb.resolvedRoots, isNot(contains('docloser')));
    });

    test('a resolve error is cleared once a peer resolved the loser', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      s.claimLoser(doc: 'docloser');
      craftDoc(s, indexName: 'n', key: 'y', rev: 5, type: 'docloser');
      final sdk = w.runtimeOf('a').sdkImpl..failResolve = true;
      await a.pull(loc);
      expect(
        (await a.locationStatus(loc)).lastFollowerError,
        contains('resolving'),
      );
      // A peer resolved it; the next pull has nothing to fold.
      sdk.failResolve = false;
      s.resolvedRoots.add('docloser');
      await a.pull(loc);
      expect((await a.locationStatus(loc)).lastFollowerError, isNull);
    });

    test(
      'pendingMoves goes back to 0 when a peer resolved the loser',
      () async {
        final (a, loc, s) = await one();
        final i = await openVectors(a, loc);
        await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
        s.claimLoser(doc: 'docloser');
        s.objects['half'] = FakeObject('half', 'docloser')
          ..leaves['vecs'] = {'p': FakeVal(<String, Object?>{})};
        s.change('half');
        await a.pull(loc);
        expect((await a.locationStatus(loc)).pendingMoves, 1);
        // A peer moved it and resolved the loser; both changes arrive here.
        s.objects['half']!.deleted = true;
        s.change('half', deleted: true);
        s.resolvedRoots.add('docloser');
        await a.pull(loc);
        expect((await a.locationStatus(loc)).pendingMoves, 0);
      },
    );

    test('a merge runs in bounded calls until it is done', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      s.claimLoser(doc: 'docloser');
      for (var k = 0; k < 120; k++) {
        craftDoc(s, indexName: 'n', key: 'k$k', rev: 5, type: 'docloser');
      }
      final sdk = w.runtimeOf('a').sdkImpl;
      final before = sdk.mergeCalls;
      await a.pull(loc);
      expect(sdk.mergeCalls - before, greaterThanOrEqualTo(3));
      expect(
        s.objects.values.where((o) => !o.deleted && o.typeId == 'docloser'),
        isEmpty,
      );
      expect((await a.missingVectors(loc, limit: 500)).items, hasLength(120));
    });

    test('51 duplicate manifests (more than one bounded call) all reach '
        'the canonical one', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      final canonical = manifestsOf(s, 'n').single;
      for (var k = 0; k < 51; k++) {
        final dup =
            FakeObject('zzzz-dup-${k.toString().padLeft(2, '0')}', locRoot)
              ..scalars['loc'] = FakeVal('n')
              ..leaves['fields'] = {
                'f$k': FakeVal({'fmt': 1, 'name': 'f$k', 'type': 'string'}),
              };
        s.objects[dup.id] = dup;
        s.change(dup.id);
      }
      final sdk = w.runtimeOf('a').sdkImpl;
      final attempts = sdk.copyAttempts;
      await a.pull(loc);
      expect(canonical.leaves['fields']!.keys, containsAll(['f0', 'f50']));
      // Each duplicate once per pass (the copy pass, then the resolve pass
      // after the gate): a resumed call went on after the first.
      expect(sdk.copyAttempts - attempts, 102);
      expect((await a.locationStatus(loc)).lastFollowerError, isNull);
      // Folded and deleted: the next pull runs no merge.
      expect(manifestsOf(s, 'n'), hasLength(1));
      final work = sdk.mergeWork;
      await a.pull(loc);
      expect(sdk.mergeWork, work);
    });

    test('a merge that asks for more without progress is an error, not a '
        'loop', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      s.claimLoser(doc: 'docloser');
      craftDoc(s, indexName: 'n', key: 'y', rev: 5, type: 'docloser');
      w.runtimeOf('a').sdkImpl.mergeStuck = true;
      await a.pull(loc);
      expect(
        (await a.locationStatus(loc)).lastFollowerError,
        contains('without progress'),
      );
    });

    test('a conflict in this location\'s manifests refuses a bind for good '
        'and names deleteLocation', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.dispose();
      s.claimLoser(doc: 'docloser');
      final sdk = w.runtimeOf('a').sdkImpl
        ..failMerge = 'leaf profiles.p1 differs'
        ..failMergeCode = AnyShimStatus.conflict.code
        ..failMergeLoc = 'm';
      final other = AnySyncLocation(spaceId: loc.spaceId, indexName: 'm');
      await expectLater(
        openVectors(a, other),
        throwsA(
          isA<AnySyncException>()
              .having((e) => e.retryable, 'retryable', isFalse)
              .having((e) => e.message, 'message', contains('deleteLocation')),
        ),
      );
      // The same error is about 'm', not about 'k': a first bind of 'k'
      // goes ahead.
      sdk.failMerge = 'leaf profiles.p1 differs';
      await openVectors(
        a,
        AnySyncLocation(spaceId: loc.spaceId, indexName: 'k'),
      );
    });

    test('the same leaf in a newer format is not a conflict', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      final canonical = manifestsOf(s, 'n').single;
      final key = canonical.leaves['profiles']!.keys.single;
      final value = Map<String, Object?>.from(
        canonical.leaves['profiles']![key]!.value! as Map,
      );
      final dup = FakeObject('zzzz-newer', locRoot)
        ..scalars['loc'] = FakeVal('n')
        ..leaves['profiles'] = {
          key: FakeVal({...value, 'fmt': 2}),
        };
      s.objects[dup.id] = dup;
      s.change(dup.id);
      await a.pull(loc);
      expect((await a.locationStatus(loc)).lastFollowerError, isNull);
      expect((canonical.leaves['profiles']![key]!.value! as Map)['fmt'], 2);
    });

    test('with merge errors a pull still follows the winner: documents '
        'another device moved there stay found', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      // An older install wins; another device already moved a document of
      // this location under it. This device's merge fails.
      s.locClaims['locearly'] = 0;
      s.docClaims['docearly'] = 0;
      craftDoc(
        s,
        indexName: 'n',
        key: 'moved',
        rev: 5,
        type: 'docearly',
        vecs: {
          leafKeyOf(profile4): leafValue([0, 1, 0, 0], 'crafted'),
        },
      );
      w.runtimeOf('a').sdkImpl.failMerge = 'injected';
      await a.pull(loc);
      expect(await idsOf(i, [0, 1, 0, 0]), contains('moved'));
      expect(
        (await a.locationStatus(loc)).lastFollowerError,
        contains('injected'),
      );
    });

    test('a merge error is not replaced by a refused vector\'s', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      s.claimLoser(doc: 'docloser');
      w.runtimeOf('a').sdkImpl.failMerge = 'merge-injected';
      // A peer's document whose vector the index refuses.
      craftDoc(
        s,
        indexName: 'n',
        key: 'bad',
        rev: 5,
        vecs: {
          leafKeyOf(profile4): leafValue([0, 0, 0, 7], 'crafted'),
        },
      );
      FakeIndex.refuseVector = (v) => v[3] == 7;
      addTearDown(() => FakeIndex.refuseVector = null);
      await a.pull(loc);
      expect(
        (await a.locationStatus(
          loc,
        )).unindexable[AnySyncUnindexableReason.rejectedByIndex],
        1,
      );
      expect(
        (await a.locationStatus(loc)).lastFollowerError,
        contains('merge-injected'),
      );
    });

    test('a failed merge refuses a bind, retryable', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.dispose();
      s.claimLoser(doc: 'docloser');
      craftDoc(s, indexName: 'm', key: 'y', rev: 5, type: 'docloser');
      w.runtimeOf('a').sdkImpl.failMerge = 'injected';
      await expectLater(
        openVectors(a, AnySyncLocation(spaceId: loc.spaceId, indexName: 'm')),
        throwsA(
          isA<AnySyncException>()
              .having((e) => e.retryable, 'retryable', isTrue)
              .having((e) => e.message, 'message', contains('injected')),
        ),
      );
    });

    test('a failed merge in a pull is reported until a merge succeeds, and '
        'the roots stay', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      s.claimLoser(doc: 'docloser');
      craftDoc(s, indexName: 'n', key: 'y', rev: 5, type: 'docloser');
      final sdk = w.runtimeOf('a').sdkImpl;
      sdk.failMerge = 'injected';
      await a.pull(loc);
      var st = await a.locationStatus(loc);
      expect(st.lastFollowerError, contains('injected'));
      await a.pull(loc);
      st = await a.locationStatus(loc);
      expect(st.lastFollowerError, contains('injected'));
      sdk.failMerge = null;
      await a.pull(loc);
      st = await a.locationStatus(loc);
      expect(st.lastFollowerError, isNull);
      expect(
        s.objects.values.where((o) => !o.deleted && o.typeId == 'docloser'),
        isEmpty,
      );
    });

    test(
      'a move waiting for its doc shows in locationStatus().pendingMoves',
      () async {
        final (a, loc, s) = await one();
        final i = await openVectors(a, loc);
        await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
        expect((await a.locationStatus(loc)).pendingMoves, 0);
        s.claimLoser(doc: 'docloser');
        // A loser document whose doc has not arrived yet.
        final half = FakeObject('zzz-waiting', 'docloser')
          ..leaves['vecs'] = {'p': FakeVal(<String, Object?>{})};
        s.objects[half.id] = half;
        s.change(half.id);
        await a.pull(loc);
        expect((await a.locationStatus(loc)).pendingMoves, 1);
      },
    );

    test('pendingMoves counts the waiting documents of every call of a '
        'pass', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      s.claimLoser(doc: 'docloser');
      // 60 movable documents and 4 waiting ones spread over them: with 50
      // moves a call, the pass takes two calls and both meet some.
      for (var k = 0; k < 64; k++) {
        final id = 'd${k.toString().padLeft(3, '0')}';
        if (k % 16 == 15) {
          s.objects[id] = FakeObject(id, 'docloser')
            ..leaves['vecs'] = {'p': FakeVal(<String, Object?>{})};
          s.change(id);
        } else {
          craftDoc(
            s,
            indexName: 'n',
            key: 'k$k',
            rev: 5,
            type: 'docloser',
            id: id,
          );
        }
      }
      await a.pull(loc);
      expect((await a.locationStatus(loc)).pendingMoves, 4);
    });

    test('a document under a forked type is moved to the winner and '
        'indexed', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      s.claimLoser(doc: 'docloser');
      craftDoc(s, indexName: 'n', key: 'y', rev: 5, type: 'docloser');
      await a.pull(loc);
      // Emptied, the loser is resolved.
      expect(s.resolvedRoots, contains('docloser'));
      expect(
        (await a.missingVectors(loc)).items.map((m) => m.key),
        contains('y'),
      );
      expect(
        s.objects.values.where((o) => !o.deleted && o.typeId == 'docloser'),
        isEmpty,
      );
    });
  });

  test('an install held by the SDK\'s index gate is definitionsNotSynced, '
      'and installs nothing', () async {
    final (a, loc, s) = await one();
    w.runtimeOf('a').sdkImpl.ensureIndexNotSynced = true;
    await expectLater(
      openVectors(a, loc),
      throwsA(
        isA<AnySyncNotReadyException>().having(
          (e) => e.reason,
          'reason',
          AnySyncNotReadyReason.definitionsNotSynced,
        ),
      ),
    );
    expect(s.definitions, isFalse);
  });

  test('a write queued behind a pull that moves the roots lands under the '
      'new winner', () async {
    final (a, loc, s) = await one();
    final i = await openVectors(a, loc);
    await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
    // An install older than this device's (another device's, apart until
    // now) becomes the winner: the next pull moves the location to it.
    s.locClaims['locearly'] = 0;
    s.docClaims['docearly'] = 0;
    final pulling = a.pull(loc);
    final adding = i.addVector(id: 'y', embedding: [0, 1, 0, 0], content: 'Y');
    await Future.wait([pulling, adding]);
    final y = s.objects.values.singleWhere(
      (o) =>
          !o.deleted &&
          (o.scalars['doc']?.value as String?)?.contains('"key":"y"') == true,
    );
    expect(y.typeId, 'docearly');
    expect(await idsOf(i, [0, 1, 0, 0]), contains('y'));
  });

  test('a location whose manifests are all under a losing root keeps its '
      'manifest, not "deleted elsewhere"', () async {
    final (a, loc, s) = await one();
    final i = await openVectors(a, loc);
    await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
    // Another install wins; its merge has not produced a winner manifest
    // here yet.
    w.runtimeOf('a').sdkImpl.mergeNoop = true;
    s.locClaims['locearly'] = 0;
    s.docClaims['docearly'] = 0;
    await a.pull(loc);
    await i.remove(id: 'x');
    expect(await idsOf(i, [1, 0, 0, 0]), isEmpty);
  });

  group('forks', () {
    test('a device whose own install lost moves to the winner; a remove it '
        'made through its own manifest meanwhile still lands', () async {
      final a = await w.open('a');
      final space = await a.createSpace('s');
      final loc = AnySyncLocation(spaceId: space.id, indexName: 'n');
      final b = await w.open('b');
      final c = await w.open('c');
      final (da, db, dc) = (w.device('a'), w.device('b'), w.device('c'));
      w.net.link(da, db);
      w.net.link(da, dc);
      await b.spaces(sync: true);
      await c.spaces(sync: true);
      // b installs (its gate reached a), then loses touch with a before a
      // passes the install on; c's gate reaches a, which has none: c
      // installs too. b's install is the older one: c's loses.
      final ib = await openVectors(b, loc);
      await ib.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      w.net.unlink(da, db);
      final ic = await openVectors(c, loc);
      await ic.addVector(id: 'y', embedding: [0, 1, 0, 0], content: 'Y');
      await ic.addVector(id: 'z', embedding: [0, 0, 1, 0], content: 'Z');
      final sc = dc.space(space.id);
      expect(sc.locClaims.keys, ['$locRoot-2']);
      // They meet; b merges c's install into its own.
      w.net.link(da, db);
      w.net.sync(db, da);
      w.net.sync(da, dc);
      await b.pull(loc);
      // c has not pulled yet: it removes z through its own manifest.
      await ic.remove(id: 'z');
      w.net.sync(dc, da);
      w.net.sync(da, db);
      await b.pull(loc);
      await c.pull(loc);
      for (final i in [ib, ic]) {
        expect(await idsOf(i, [1, 0, 0, 0]), contains('x'));
        expect(await idsOf(i, [0, 1, 0, 0]), contains('y'));
        expect(await idsOf(i, [0, 0, 1, 0]), isNot(contains('z')));
      }
      // c follows the winner, and its loser root stays claimed.
      expect(sc.locWinner, locRoot);
      expect(sc.locClaims.keys, containsAll([locRoot, '$locRoot-2']));
    });

    test(
      'two linked devices opening a new location at once converge',
      () async {
        final a = await w.open('a');
        final space = await a.createSpace('s');
        final loc = AnySyncLocation(spaceId: space.id, indexName: 'n');
        final b = await w.open('b');
        final c = await w.open('c');
        final (da, db, dc) = (w.device('a'), w.device('b'), w.device('c'));
        w.net
          ..link(da, db)
          ..link(da, dc)
          ..link(db, dc);
        await b.spaces(sync: true);
        await c.spaces(sync: true);
        final (ib, ic) = await (openVectors(b, loc), openVectors(c, loc)).wait;
        await ib.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
        await ic.addVector(id: 'y', embedding: [0, 1, 0, 0], content: 'Y');
        for (var k = 0; k < 2; k++) {
          w.net.sync(db, dc);
          await b.pull(loc);
          await c.pull(loc);
        }
        for (final i in [ib, ic]) {
          expect(await idsOf(i, [1, 0, 0, 0]), contains('x'));
          expect(await idsOf(i, [0, 1, 0, 0]), contains('y'));
        }
        expect(db.space(space.id).locWinner, dc.space(space.id).locWinner);
      },
    );
  });

  test('a bind whose manifests cannot be read yet is definitionsNotSynced, '
      'retryable', () async {
    final (a, loc, _) = await one();
    w.runtimeOf('a').sdkImpl.manifestsNotSynced = true;
    await expectLater(
      openVectors(a, loc),
      throwsA(
        isA<AnySyncNotReadyException>().having(
          (e) => e.reason,
          'reason',
          AnySyncNotReadyReason.definitionsNotSynced,
        ),
      ),
    );
  });

  group('0.1 locations', () {
    test('refused by name, not retryable', () async {
      final (a, loc, s) = await one();
      s.v1Locations.add('n');
      await expectLater(
        openVectors(a, loc),
        throwsA(
          isA<AnySyncException>()
              .having((e) => e.retryable, 'retryable', isFalse)
              .having(
                (e) => e.message,
                'message',
                allOf(
                  contains('flutter_edge_ai_any 0.1'),
                  contains('flutter_edge_ai.rag.location/v1'),
                ),
              ),
        ),
      );
    });

    test('another index name in the same space opens', () async {
      final (a, loc, s) = await one();
      s.v1Locations.add('old');
      await openVectors(a, loc);
    });

    Matcher v1Refusal() => throwsA(
      isA<AnySyncException>()
          .having((e) => e.retryable, 'retryable', isFalse)
          .having((e) => e.message, 'message', contains('0.1'))
          .having((e) => '$e', 'toString', startsWith('AnySyncException: ')),
    );

    test('the refusal comes before any install and writes nothing', () async {
      final (a, loc, s) = await one();
      s.v1Locations.add('n');
      final seq = s.seq;
      await expectLater(openVectors(a, loc), v1Refusal());
      expect(s.definitions, isFalse);
      expect(s.seq, seq);
    });

    test('a device that cannot reach a peer is refused too, not told to '
        'wait', () async {
      final p = await pair(w);
      w.net.unlink(p.da, p.db);
      final other = AnySyncLocation(spaceId: p.loc.spaceId, indexName: 'old');
      p.sb.v1Locations.add('old');
      await expectLater(openVectors(p.b, other), v1Refusal());
    });

    test('any other error keeps the follower, with backoff', () async {
      final (a, loc, s) = await one();
      await openVectors(a, loc);
      final sdk = w.runtimeOf('a').sdkImpl..failManifestsOnce = true;
      craftDoc(s, indexName: 'n', key: 'y', rev: 5); // a change event
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(
        (await a.locationStatus(loc)).lastFollowerError,
        contains('injected'),
      );
      final calls = sdk.manifestsCalls;
      // The backoff retry (1 s) pulls again, and it succeeds.
      await Future<void>.delayed(const Duration(milliseconds: 1400));
      expect(sdk.manifestsCalls, greaterThan(calls));
      expect((await a.locationStatus(loc)).lastFollowerError, isNull);
    });

    test('an app\'s pull restarts a follower a 0.1 refusal stopped', () async {
      final (a, loc, s) = await one();
      await openVectors(a, loc);
      s.v1Locations.add('n');
      craftDoc(s, indexName: 'n', key: 'y', rev: 5);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(
        (await a.locationStatus(loc)).lastFollowerError,
        contains('follower stopped'),
      );
      s.v1Locations.remove('n'); // (a test's way to clear the cause)
      await a.pull(loc);
      final sdk = w.runtimeOf('a').sdkImpl;
      final calls = sdk.manifestsCalls;
      craftDoc(s, indexName: 'n', key: 'z', rev: 6);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(sdk.manifestsCalls, greaterThan(calls));
    });

    test('a 0.1 manifest that appears later stops the follower: no retry '
        'loop', () async {
      final (a, loc, s) = await one();
      await openVectors(a, loc);
      s.v1Locations.add('n');
      final sdk = w.runtimeOf('a').sdkImpl;
      craftDoc(s, indexName: 'n', key: 'y', rev: 5); // a change event
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect((await a.locationStatus(loc)).lastFollowerError, contains('0.1'));
      final calls = sdk.manifestsCalls;
      craftDoc(s, indexName: 'n', key: 'z', rev: 6);
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(sdk.manifestsCalls, calls, reason: 'no backoff retry, no pull');
    });

    test('a 0.1 manifest that appears later fails the pull', () async {
      final (a, loc, s) = await one();
      await openVectors(a, loc);
      s.v1Locations.add('n');
      await expectLater(a.pull(loc), v1Refusal());
    });

    Future<void> withLocalFormat(Object? fmt, Matcher m) async {
      final (a, loc, _) = await one();
      final i = await openVectors(a, loc);
      await i.dispose();
      final file = w.net.files.values.singleWhere(
        (f) => f.state['cfg'] != null,
      );
      final cfg = (jsonDecode(file.state['cfg']!) as Map)..['fmt'] = fmt;
      if (fmt == null) cfg.remove('fmt');
      file.state['cfg'] = jsonEncode(cfg);
      await expectLater(openVectors(a, loc), m);
    }

    test('a local index 0.1 bound (no format) is refused as 0.1', () async {
      await withLocalFormat(null, v1Refusal());
    });

    test('a local index of a newer format is refused as newer', () async {
      await withLocalFormat(
        3,
        throwsA(
          isA<AnySyncException>()
              .having((e) => e.retryable, 'retryable', isFalse)
              .having((e) => e.message, 'message', contains('newer')),
        ),
      );
    });
  });

  group('deleteLocation', () {
    test('deletes its documents, its manifest and its local files, not '
        'another location\'s', () async {
      final (a, loc, s) = await one();
      final other = AnySyncLocation(spaceId: loc.spaceId, indexName: 'm');
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.addVector(id: 'y', embedding: [0, 1, 0, 0], content: 'Y');
      final j = await openVectors(a, other);
      await j.addVector(id: 'z', embedding: [1, 0, 0, 0], content: 'Z');
      await i.dispose();
      final dirs = Directory('${w.root}/a/index').listSync().length;
      await a.deleteLocation(loc);
      expect(docObjects(s).map(contentOf), ['Z']);
      expect(manifestsOf(s, 'n'), isEmpty);
      expect(manifestsOf(s, 'm'), hasLength(1));
      expect(Directory('${w.root}/a/index').listSync(), hasLength(dirs - 1));
      expect(await idsOf(j, [1, 0, 0, 0]), ['z']);
      // A re-open starts an empty location.
      final again = await openVectors(a, loc);
      expect(await idsOf(again, [1, 0, 0, 0]), isEmpty);
    });

    test('deletes the location\'s documents under a forked type too', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.dispose();
      s.claimLoser(doc: 'docloser');
      final l = craftDoc(s, indexName: 'n', key: 'y', rev: 5, type: 'docloser');
      final m = craftDoc(s, indexName: 'm', key: 'z', rev: 5, type: 'docloser');
      await a.deleteLocation(loc);
      expect(l.deleted, isTrue);
      expect(m.deleted, isFalse);
      expect(docObjects(s), isEmpty);
    });

    test('refused while a store of the location is open', () async {
      final (a, loc, _) = await one();
      await openVectors(a, loc);
      await expectLater(a.deleteLocation(loc), throwsStateError);
    });

    test('a failed delete keeps the manifest and the local files and is '
        'reported; a second call finishes', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.dispose();
      final sdk = w.runtimeOf('a').sdkImpl;
      sdk.failDeletes = true;
      final r = await a.deleteLocation(loc);
      expect(r.failed, 1);
      expect(r.firstFailure, contains('injected'));
      expect(r.complete, isFalse);
      expect(docObjects(s), hasLength(1));
      // A document left: the manifest stays, so a later call finds it.
      expect(manifestsOf(s, 'n'), hasLength(1));
      sdk.failDeletes = false;
      final again = await a.deleteLocation(loc);
      expect(again.complete, isTrue);
      expect(again.deleted, 2); // the document, then the manifest
      expect(docObjects(s), isEmpty);
      expect(manifestsOf(s, 'n'), isEmpty);
    });

    test('an object listed but not on this device yet keeps the manifest '
        'and is reported, retryable', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.dispose();
      // Its vectors are here, its doc is not: maybe this location's.
      final half = FakeObject('zzz-half', docRoot)
        ..leaves['vecs'] = {'p': FakeVal(<String, Object?>{})};
      s.objects[half.id] = half;
      // No typed row at all: nobody's here, not counted.
      final bare = FakeObject('zzz-bare', docRoot);
      s.objects[bare.id] = bare;
      final r = await a.deleteLocation(loc);
      expect((r.notHere, r.complete), (1, false));
      expect(docObjects(s).map((o) => o.id), ['zzz-half', 'zzz-bare']);
      expect(manifestsOf(s, 'n'), hasLength(1));
    });

    test('with no peer reachable it deletes what it has and says so', () async {
      final p = await pair(w);
      await p.ia.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await p.sync();
      await p.ib.dispose();
      w.net.unlink(p.da, p.db);
      final r = await p.b.deleteLocation(p.loc);
      expect((r.reachedPeer, r.complete), (false, true));
      expect(docObjects(p.sb), isEmpty);
      expect(manifestsOf(p.sb, 'n'), isEmpty);
    });

    test('a peer that answers while the space does not converge is not '
        '"reached"', () async {
      final p = await pair(w);
      await p.ia.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await p.sync();
      await p.ib.dispose();
      p.db.neverConverges = true;
      expect((await p.b.deleteLocation(p.loc)).reachedPeer, isFalse);
    });

    test(
      'documents moved into the winner during the pass are deleted too',
      () async {
        final (a, loc, s) = await one();
        final i = await openVectors(a, loc);
        await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
        await i.dispose();
        s.claimLoser(doc: 'docloser');
        craftDoc(s, indexName: 'n', key: 'y', rev: 5, type: 'docloser');
        var first = true;
        s.onTypePage = (_) {
          if (!first) return;
          first = false;
          // A merge on this device moves a loser document meanwhile.
          craftDoc(s, indexName: 'n', key: 'z', rev: 6);
        };
        await a.deleteLocation(loc);
        expect(docObjects(s), isEmpty);
      },
    );

    test(
      'a forked type with a document of the location that arrives '
      'during the pass is deleted too, before the deletion is complete',
      () async {
        final (a, loc, s) = await one();
        final i = await openVectors(a, loc);
        await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
        await i.dispose();
        var first = true;
        s.onTypePage = (_) {
          if (!first) return;
          first = false;
          // A peer sync lands: a fork of the document type, with a document
          // of this location, after the deletion read the roots.
          s.claimLoser(doc: 'docloser2');
          craftDoc(s, indexName: 'n', key: 'late', rev: 7, type: 'docloser2');
        };
        final r = await a.deleteLocation(loc);
        expect(r.complete, isTrue);
        // Every document object of the location, under any install of the
        // type, is gone.
        expect([
          for (final o in s.objects.values)
            if (!o.deleted && o.scalars['doc'] != null) o.typeId,
        ], isEmpty);
      },
    );

    test('a merge another location of the space runs during the deletion '
        'waits until it is done', () async {
      final (a, loc, s) = await one();
      final other = AnySyncLocation(spaceId: loc.spaceId, indexName: 'm');
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.dispose();
      final j = await openVectors(a, other);
      // A fork to merge: the other location's pull merges the space.
      s.claimLoser(doc: 'docloser');
      craftDoc(s, indexName: 'm', key: 'z', rev: 5, type: 'docloser');
      var deleting = true;
      var mergedWhileDeleting = false;
      var queuedWhileDeleting = false;
      final sdk = w.runtimeOf('a').sdkImpl;
      sdk.onMerge = () {
        if (deleting) mergedWhileDeleting = true;
      };
      // The merge reached the lock while the deletion ran: the test would
      // pass trivially if it only started after.
      // Armed once the deletion holds the lock (its first page), so only a
      // merge that queued behind it counts.
      var lockHeld = false;
      debugAnyBeforeMergeLock = () {
        if (lockHeld && deleting) queuedWhileDeleting = true;
      };
      addTearDown(() => debugAnyBeforeMergeLock = null);
      Future<AnySyncPull>? pulled;
      var first = true;
      s.onTypePage = (_) {
        if (!first) return;
        first = false;
        lockHeld = true;
        pulled = a.pull(other);
      };
      final r = await a.deleteLocation(loc);
      deleting = false;
      await pulled;
      expect(r.complete, isTrue);
      expect(queuedWhileDeleting, isTrue);
      expect(mergedWhileDeleting, isFalse);
      expect(sdk.mergeCalls, greaterThan(0));
      await j.dispose();
    });

    test('a fork that arrives during a pass that deletes nothing is read '
        'before the deletion is complete', () async {
      final (a, loc, s) = await one();
      // The location has no document: the first pass deletes nothing.
      await (await openVectors(a, loc)).dispose();
      var first = true;
      s.onTypePage = (_) {
        if (!first) return;
        first = false;
        s.claimLoser(doc: 'docloser3');
        craftDoc(s, indexName: 'n', key: 'late', rev: 7, type: 'docloser3');
      };
      final r = await a.deleteLocation(loc);
      expect(r.complete, isTrue);
      expect([
        for (final o in s.objects.values)
          if (!o.deleted && o.scalars['doc'] != null) o.typeId,
      ], isEmpty);
    });

    test('a winner that changes during a pass, with no new root, does not '
        'leave the old winner\'s documents', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.dispose();
      s.claimLoser(doc: 'docloser');
      var first = true;
      s.onTypePage = (_) {
        if (!first) return;
        first = false;
        // The loser's page is read first; the registry's winner moves to it
        // (a root the deletion already knows), away from the one holding x.
        s.docClaims['docloser'] = -1;
      };
      final r = await a.deleteLocation(loc);
      expect(r.complete, isTrue);
      expect([
        for (final o in s.objects.values)
          if (!o.deleted && o.scalars['doc'] != null) o.typeId,
      ], isEmpty);
    });

    test('a winner that moves during the last pass\'s winner page is read '
        'again', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.dispose();
      s.claimLoser(doc: 'docloser');
      var pages = 0;
      s.onTypePage = (_) {
        // Pages: pass 1 loser, pass 1 winner (x deleted), pass 2 loser,
        // pass 2 winner: there a merge moves the winner to the loser root
        // and a copy of this location's document lands in it.
        if (++pages != 4) return;
        s.docClaims['docloser'] = -1;
        craftDoc(s, indexName: 'n', key: 'moved', rev: 9, type: 'docloser');
      };
      final r = await a.deleteLocation(loc);
      expect(r.complete, isTrue);
      expect([
        for (final o in s.objects.values)
          if (!o.deleted && o.scalars['doc'] != null) o.typeId,
      ], isEmpty);
    });

    test('an object not here in one pass and gone in the next does not keep '
        'the deletion incomplete', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.dispose();
      // Listed with its vectors, its doc not here.
      final half = FakeObject('zzz-half', docRoot)
        ..leaves['vecs'] = {'p': FakeVal(<String, Object?>{})};
      s.objects[half.id] = half;
      var first = true;
      s.onTypePage = (_) {
        // Right after the first pass listed it: another device deletes it.
        if (!first) return;
        first = false;
        half.deleted = true;
      };
      final r = await a.deleteLocation(loc);
      expect((r.notHere, r.complete), (0, true));
    });

    test('an object not here in one pass and deleted in a later one does not '
        'keep the deletion incomplete', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.dispose();
      // Listed with its vectors, its doc not here yet.
      final half = FakeObject('zzz-half', docRoot)
        ..leaves['vecs'] = {'p': FakeVal(<String, Object?>{})};
      s.objects[half.id] = half;
      var first = true;
      s.onTypePage = (_) {
        if (!first) return;
        first = false;
        // Its doc arrives during the first pass.
        half.scalars['doc'] = FakeVal(
          jsonEncode({
            'fmt': 1,
            'loc': 'n',
            'key': 'h',
            'rev': 1,
            'mod': 'text',
            'content': 'H',
            'meta': null,
          }),
        );
      };
      final r = await a.deleteLocation(loc);
      expect((r.notHere, r.failed, r.complete), (0, 0, true));
      expect(half.deleted, isTrue);
    });

    test(
      'an open of the location while it is being deleted is refused',
      () async {
        final (a, loc, _) = await one();
        final i = await openVectors(a, loc);
        await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
        await i.dispose();
        final deleting = a.deleteLocation(loc);
        await expectLater(
          openVectors(a, loc),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'm',
              contains('deleted'),
            ),
          ),
        );
        await deleting;
      },
    );

    test(
      'closing the account mid-pass stops it; a later call finishes',
      () async {
        final (a, loc, s) = await one();
        final i = await openVectors(a, loc);
        await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
        await i.dispose();
        Future<void>? closing;
        s.onTypePage = (_) => closing ??= a.close();
        await expectLater(
          a.deleteLocation(loc),
          throwsA(isA<AnySyncException>()),
        );
        await closing;
        s.onTypePage = null;
        final again = await w.open('a');
        await again.deleteLocation(loc);
        expect(docObjects(s), isEmpty);
        expect(manifestsOf(s, 'n'), isEmpty);
      },
    );

    test(
      'local files that cannot be deleted make the result incomplete, '
      'with the counts',
      skip: Platform.isWindows
          ? 'a read-only directory is made with chmod, which Windows ignores'
          : null,
      () async {
        final (a, loc, s) = await one();
        final i = await openVectors(a, loc);
        await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
        await i.dispose();
        final index = '${w.root}/a/index';
        Process.runSync('chmod', ['555', index]);
        addTearDown(() => Process.runSync('chmod', ['755', index]));
        final r = await a.deleteLocation(loc);
        expect((r.deleted, r.complete), (2, false));
        expect(r.firstFailure, isNotNull);
        expect(docObjects(s), isEmpty);
      },
    );

    test('a manifest answered "not here" keeps the result incomplete and the '
        'local files', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.dispose();
      final manifest = manifestsOf(s, 'n').single;
      w.runtimeOf('a').sdkImpl.deleteNotHereIds.add(manifest.id);
      final dirs = Directory('${w.root}/a/index').listSync().length;
      final r = await a.deleteLocation(loc);
      expect((r.notHere, r.complete), (1, false));
      expect(Directory('${w.root}/a/index').listSync(), hasLength(dirs));
    });

    test('a delete answered "not here" is not counted as deleted', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.dispose();
      w.runtimeOf('a').sdkImpl.deleteNotHere = true;
      final r = await a.deleteLocation(loc);
      expect((r.deleted, r.notHere, r.complete), (0, 1, false));
      expect(manifestsOf(s, 'n'), hasLength(1));
    });

    test('a 0.1 location of the same name does not stop it: the 0.2 '
        'objects go', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.dispose();
      s.v1Locations.add('n');
      final r = await a.deleteLocation(loc);
      expect(r.complete, isTrue);
      expect(docObjects(s), isEmpty);
      expect(manifestsOf(s, 'n'), isEmpty);
    });

    test('a store open on the other device reopens the location afresh and '
        'publishes it again', () async {
      final p = await pair(w);
      await p.ia.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await p.sync();
      await p.ia.dispose();
      await p.a.deleteLocation(p.loc);
      w.net.sync(p.da, p.db);
      await p.b.pull(p.loc);
      await p.ib.dispose();
      final file = w.net.files.values.singleWhere(
        (f) =>
            f.path.contains(RegExp(r'[\\/]b[\\/]')) && f.state['cfg'] != null,
      );
      final swaps = file.swaps;
      final ib = await openVectors(p.b, p.loc);
      // No rebuild: the pull before already dropped the rows, and the reopen
      // writes to the manifest it published, so its first pull moves nothing.
      expect(file.swaps, swaps);
      await ib.addVector(id: 'y', embedding: [0, 1, 0, 0], content: 'Y');
      await ib.remove(id: 'y');
      await ib.addVector(id: 'z', embedding: [0, 0, 1, 0], content: 'Z');
      expect(manifestsOf(p.sb, p.loc.indexName), hasLength(1));
      w.net.sync(p.da, p.db);
      final ia = await openVectors(p.a, p.loc);
      expect(await idsOf(ia, [0, 0, 1, 0]), ['z']);
    });

    test('a store open through the delete refuses writes clearly until '
        'it is reopened', () async {
      final p = await pair(w);
      await p.ia.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await p.sync();
      await p.ia.dispose();
      await p.a.deleteLocation(p.loc);
      w.net.sync(p.da, p.db);
      await p.b.pull(p.loc);
      final refused = throwsA(
        isA<AnySyncException>()
            .having((e) => e.retryable, 'retryable', isTrue)
            .having((e) => e.message, 'message', contains('reopen')),
      );
      await expectLater(p.ib.remove(id: 'x'), refused);
      // An add would bring the deleted location back undescribed.
      await expectLater(
        p.ib.addVector(id: 'y', embedding: [0, 1, 0, 0], content: 'Y'),
        refused,
      );
      w.net.sync(p.db, p.da);
      final again = await openVectors(p.a, p.loc);
      expect(await idsOf(again, [0, 1, 0, 0]), isEmpty);
    });

    test('a manifest a merge creates during the document pass is deleted '
        'too', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.dispose();
      // Another location's follower merges the space between the delete's
      // calls and writes a manifest of this location.
      var added = false;
      s.onTypePage = (_) {
        if (added) return;
        added = true;
        final late = FakeObject('zzzz-late', locRoot)
          ..scalars['loc'] = FakeVal('n');
        s.objects[late.id] = late;
        s.change(late.id);
      };
      final r = await a.deleteLocation(loc);
      s.onTypePage = null;
      expect(added, isTrue);
      expect(r.complete, isTrue, reason: '$r');
      expect(manifestsOf(s, 'n'), isEmpty);
    });

    test('a manifest a merge creates between the manifest deletes is '
        'deleted too', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.dispose();
      final sdk = w.runtimeOf('a').sdkImpl;
      var added = false;
      sdk.onDeleted = (sp, o) {
        if (added || o.scalars['loc']?.value != 'n') return;
        added = true;
        final late = FakeObject('zzzz-late', locRoot)
          ..scalars['loc'] = FakeVal('n');
        sp.objects[late.id] = late;
        sp.change(late.id);
      };
      final r = await a.deleteLocation(loc);
      sdk.onDeleted = null;
      expect(added, isTrue);
      expect(r.complete, isTrue, reason: '$r');
      expect(manifestsOf(s, 'n'), isEmpty);
    });

    test('an object already deleted elsewhere counts as deleted', () async {
      final (a, loc, s) = await one();
      final i = await openVectors(a, loc);
      await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await i.dispose();
      final sdk = w.runtimeOf('a').sdkImpl;
      sdk.deleteAlreadyGone = true;
      await a.deleteLocation(loc);
      expect(manifestsOf(s, 'n'), isEmpty);
    });

    test('the other device sees the documents gone', () async {
      final p = await pair(w);
      await p.ia.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
      await p.sync();
      expect(await idsOf(p.ib, [1, 0, 0, 0]), ['x']);
      await p.ia.dispose();
      await p.a.deleteLocation(p.loc);
      w.net.sync(p.da, p.db);
      await p.b.pull(p.loc);
      expect(await idsOf(p.ib, [1, 0, 0, 0]), isEmpty);
    });
  });
}
