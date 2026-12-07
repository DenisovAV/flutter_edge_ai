// The follower and a merge error no retry fixes (CONFLICT, CORRUPT): it is
// not merged again on every pull, only after a peer sync of the space or
// an app's pull; a retryable one is merged again on every pull.
import 'package:flutter_edge_ai_any/flutter_edge_ai_any.dart';
import 'package:flutter_edge_ai_any/src/native/any_status.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/harness.dart';

Future<void> until(bool Function() f, {int ms = 8000}) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (!f()) {
    if (DateTime.now().isAfter(end)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late World w;
  setUp(() => w = World());
  tearDown(() => w.dispose());

  /// A location with a fork to merge, and every merge failing with [code].
  Future<(AnySyncAccount, AnySyncLocation, FakeSpace, FakeSdk)> forked(
    int code,
  ) async {
    final a = await w.open('a');
    final sp = await a.createSpace('s');
    final loc = AnySyncLocation(spaceId: sp.id, indexName: 'n');
    final i = await openVectors(a, loc);
    await i.addVector(id: 'x', embedding: [1, 0, 0, 0], content: 'X');
    final s = w.device('a').space(sp.id);
    s.claimLoser(doc: 'docloser');
    final sdk = w.runtimeOf('a').sdkImpl
      ..failMerge = 'leaf profiles.p1 differs'
      ..failMergeCode = code;
    return (a, loc, s, sdk);
  }

  /// A change event, then the background pull it starts, to its end.
  Future<void> backgroundPull(FakeSpace s, FakeSdk sdk) async {
    final before = sdk.manifestsCalls;
    s.change(s.objects.keys.first);
    await until(() => sdk.manifestsCalls > before);
    await Future<void>.delayed(const Duration(milliseconds: 300));
  }

  /// The sync status event of a completed peer sync of [s].
  void peerSynced(FakeSpace s, FakeSdk sdk) {
    s.lastSyncedAt = DateTime.now().add(const Duration(seconds: 1));
    w.device('a').emit({
      'kind': 'syncStatus',
      'watch': 1,
      ...sdk.spaceStatus(s.id),
    });
  }

  test('a permanent merge error waits for a peer sync or an app pull, and '
      'stays reported', () async {
    final (a, loc, s, sdk) = await forked(AnyShimStatus.conflict.code);
    await a.pull(loc);
    final m0 = sdk.mergeCalls;
    expect(m0, greaterThan(0));
    expect(
      (await a.locationStatus(loc)).lastFollowerError,
      contains('leaf profiles.p1 differs'),
    );

    // Pulls the follower starts on changes do not merge again.
    await backgroundPull(s, sdk);
    await backgroundPull(s, sdk);
    expect(sdk.mergeCalls, m0);
    final st = await a.locationStatus(loc);
    expect(st.lastFollowerError, contains('leaf profiles.p1 differs'));
    expect(
      st.lastFollowerError,
      contains('the next sync round with a peer or an app pull'),
    );

    // A peer sync of the space re-arms it once.
    peerSynced(s, sdk);
    await until(() => sdk.mergeCalls > m0);
    final m1 = sdk.mergeCalls;
    await backgroundPull(s, sdk);
    expect(sdk.mergeCalls, m1);

    // So does an app's pull.
    await a.pull(loc);
    expect(sdk.mergeCalls, greaterThan(m1));
    final m2 = sdk.mergeCalls;
    await backgroundPull(s, sdk);
    expect(sdk.mergeCalls, m2);

    // Fixed elsewhere: the next re-armed merge succeeds and clears it.
    sdk.failMerge = null;
    peerSynced(s, sdk);
    await until(() => sdk.mergeCalls > m2);
    final end = DateTime.now().add(const Duration(seconds: 8));
    while ((await a.locationStatus(loc)).lastFollowerError != null) {
      if (DateTime.now().isAfter(end)) fail('the error stayed');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  });

  test(
    'a sync status event without a new peer sync does not re-arm it',
    () async {
      final (a, loc, s, sdk) = await forked(AnyShimStatus.corrupt.code);
      // A peer sync before the merge failed, never seen as an event here.
      s.lastSyncedAt = DateTime.now().subtract(const Duration(minutes: 1));
      await a.pull(loc);
      final m0 = sdk.mergeCalls;
      w.device('a').emit({
        'kind': 'syncStatus',
        'watch': 1,
        ...sdk.spaceStatus(s.id),
      });
      await backgroundPull(s, sdk);
      expect(sdk.mergeCalls, m0);
    },
  );

  test('a peer sync the SDK reports without a sync status event re-arms it '
      'on the next change', () async {
    // any-sync-sdk 0.8.3 dedups status events with lastSyncedAt excluded
    // (internal/syncstatus/service.go rollupsEqual): a peer's change to an
    // existing object moves lastSyncedAt and emits only a change event.
    final (a, loc, s, sdk) = await forked(AnyShimStatus.conflict.code);
    await a.pull(loc);
    final m0 = sdk.mergeCalls;
    await backgroundPull(s, sdk);
    expect(sdk.mergeCalls, m0);
    s.lastSyncedAt = DateTime.now().add(const Duration(seconds: 1));
    await backgroundPull(s, sdk);
    expect(sdk.mergeCalls, greaterThan(m0));
    final m1 = sdk.mergeCalls;
    await backgroundPull(s, sdk);
    expect(sdk.mergeCalls, m1, reason: 'parked again until the next sync');
  });

  test('a peer sync during the failing merge counts after it', () async {
    final (a, loc, s, sdk) = await forked(AnyShimStatus.conflict.code);
    // The sync lands while the merge runs: the baseline is read before.
    sdk.onMerge = () =>
        s.lastSyncedAt = DateTime.now().add(const Duration(seconds: 2));
    await a.pull(loc);
    sdk.onMerge = null;
    final m0 = sdk.mergeCalls;
    await backgroundPull(s, sdk);
    expect(sdk.mergeCalls, greaterThan(m0));
  });

  test('a retryable merge error is merged again on every pull', () async {
    final (a, loc, s, sdk) = await forked(AnyShimStatus.internal.code);
    await a.pull(loc);
    final m0 = sdk.mergeCalls;
    await backgroundPull(s, sdk);
    expect(sdk.mergeCalls, greaterThan(m0));
    final m1 = sdk.mergeCalls;
    await backgroundPull(s, sdk);
    expect(sdk.mergeCalls, greaterThan(m1));
  });
}
