// Core's process-wide chains resume in a zone other than the one their last
// operation ended in. Each testWidgets body has its own fake-async zone,
// which runs no microtask once the test ends; a chain that awaited the last
// operation's end future directly never resumed in the next test.
//
// Run: flutter test test/core/lifecycle/zone_safe_tail_test.dart

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_install_state_store.dart';
import 'package:flutter_edge_ai/src/lifecycle/zone_safe_tail.dart';
import 'package:flutter_edge_ai/src/mobile/flutter_edge_ai_mobile.dart'
    show MobileModelManager;

/// Runs [body] in a fresh fake-async zone, lets it finish, and abandons the
/// zone, as a widget test does when it ends.
void inAbandonedZone(void Function() body) => FakeAsync().run((async) {
  body();
  async.flushMicrotasks();
  async.elapse(const Duration(seconds: 1));
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('push and idle resume after the zone of the last operation is gone', () {
    late ZoneSafeTail tail;
    inAbandonedZone(() {
      tail = ZoneSafeTail();
      final (previous, ended) = tail.push();
      previous.then((_) => ended.complete());
    });
    var idle = false;
    var started = false;
    inAbandonedZone(() {
      tail.idle.then((_) => idle = true);
      final (previous, _) = tail.push();
      previous.then((_) => started = true);
    });
    expect(idle, isTrue);
    expect(started, isTrue);
  });

  test('push waits for an operation that has not ended, in order', () {
    FakeAsync().run((async) {
      final tail = ZoneSafeTail();
      final log = <String>[];
      final (p1, e1) = tail.push();
      final (p2, e2) = tail.push();
      p1.then((_) => log.add('1'));
      p2.then((_) => log.add('2'));
      async.flushMicrotasks();
      expect(log, ['1'], reason: '2 waits for 1 to end');
      e1.complete();
      async.flushMicrotasks();
      expect(log, ['1', '2']);
      e2.complete();
    });
  });

  // initialize and dispose take turns on one chain. (A second initialize
  // in a new zone stops later, at the model manager's memoized start, which
  // is not this chain.)
  test(
    'FlutterEdgeAi.dispose in two widget-test zones completes both',
    () async {
      SharedPreferences.setMockInitialValues({});
      await FlutterEdgeAi.initialize();
      var first = false;
      inAbandonedZone(() => FlutterEdgeAi.dispose().then((_) => first = true));
      var second = false;
      inAbandonedZone(() => FlutterEdgeAi.dispose().then((_) => second = true));
      expect(first, isTrue);
      expect(second, isTrue);
    },
  );

  test('the start\'s recovery on Android, begun in a widget-test zone that '
      'ends before its 5 s, holds no lane step: dispose in the next zone '
      'completes', () async {
    // With the root sentinel the recovery reaches the file system, which a
    // fake-async zone never answers.
    SharedPreferences.setMockInitialValues({
      'fea_v2_fea_v2_root': '{"schema":1}',
    });
    await FlutterEdgeAi.initialize();
    final manager =
        FlutterEdgeAiPlugin.instance.modelManager as MobileModelManager;
    // The Android branch of the start: the lane step is queued only after
    // the delay, by a timer of the zone that started it.
    inAbandonedZone(() => manager.recoverV2Installs(isAndroid: true));
    var disposed = false;
    inAbandonedZone(() => FlutterEdgeAi.dispose().then((_) => disposed = true));
    expect(disposed, isTrue);
  });

  test('an install-state write in a second widget-test zone completes', () {
    SharedPreferences.setMockInitialValues({});
    inAbandonedZone(() => SharedPreferencesInstallStateStore().put('a', '1'));
    var done = false;
    inAbandonedZone(
      () => SharedPreferencesInstallStateStore()
          .put('b', '2')
          .then((_) => done = true),
    );
    expect(done, isTrue);
  });
}
