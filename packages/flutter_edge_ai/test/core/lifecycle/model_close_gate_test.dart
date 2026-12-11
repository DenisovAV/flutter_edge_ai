import 'dart:async';

import 'package:flutter_edge_ai/src/lifecycle/model_close_gate.dart';
import 'package:flutter_edge_ai/src/interface.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('waits for the close, then lets the build through', () async {
    final gate = ModelCloseGate();
    final model = _ClosingModel();

    var waited = false;
    final wait = gate
        .closeAndWait(model, label: 'a')
        .then((_) => waited = true);
    await pumpEventQueue();
    expect(gate.isClosing, isTrue);
    expect(waited, isFalse);

    model.finish();
    await wait;
    expect(waited, isTrue);
    expect(gate.isClosing, isFalse);
  });

  test('a close that never ends times out, with one deadline for every '
      'caller', () async {
    final gate = ModelCloseGate(const Duration(milliseconds: 100));
    final model = _ClosingModel();

    final first = expectLater(
      gate.closeAndWait(model, label: 'stuck-model'),
      throwsA(isA<TimeoutException>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));
    // A caller arriving late gets what is left of the deadline, not a fresh
    // limit.
    final watch = Stopwatch()..start();
    await expectLater(
      gate.wait(),
      throwsA(
        isA<TimeoutException>().having(
          (e) => e.message,
          'message',
          allOf(contains('stuck-model'), contains('0.1 s')),
        ),
      ),
    );
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 80)));
    await first;
    // The close keeps running, and the gate holds builds back until it ends.
    expect(gate.isClosing, isTrue);
    model.finish();
    await pumpEventQueue();
    expect(gate.isClosing, isFalse);
  });

  test('a close that fails is not passed on to the caller, and is reported '
      'in release too', () async {
    final printed = await _printed(() async {
      final gate = ModelCloseGate();
      final model = _ClosingModel()..error = StateError('native close failed');

      final wait = gate.closeAndWait(model, label: 'old-model');
      model.finish();
      await expectLater(wait, completes);
      expect(gate.isClosing, isFalse);
    });
    // `print`, which release builds keep: the debug-only log would leave a
    // model possibly still resident with nothing said about it.
    expect(
      printed,
      contains(
        allOf(
          contains('WARNING'),
          contains('(old-model)'),
          contains('native close failed'),
        ),
      ),
    );
  });

  test('a close that outlived a caller says when it ends', () async {
    final printed = await _printed(() async {
      final gate = ModelCloseGate(const Duration(milliseconds: 20));
      final model = _ClosingModel();
      await expectLater(
        gate.closeAndWait(model, label: 'slow-model'),
        throwsA(isA<TimeoutException>()),
      );
      model.finish();
      await pumpEventQueue();
    });
    expect(
      printed,
      contains(allOf(contains('(slow-model)'), contains('finished closing'))),
    );
  });

  test('a close nobody gave up on ends without a word', () async {
    final printed = await _printed(() async {
      final gate = ModelCloseGate();
      final model = _ClosingModel();
      final wait = gate.closeAndWait(model, label: 'a');
      model.finish();
      await wait;
      await pumpEventQueue();
    });
    expect(printed, isEmpty);
  });
}

/// What [body] prints.
Future<List<String>> _printed(Future<void> Function() body) async {
  final lines = <String>[];
  await runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) => lines.add(line),
    ),
  );
  return lines;
}

final class _ClosingModel extends InferenceModel {
  _ClosingModel() {
    // Core calls closeModel after the model's sessions: an error set before
    // that is still the close's, not an unhandled one.
    _done.future.ignore();
  }

  final _done = Completer<void>();
  Object? error;

  @override
  InferenceModelSession? get session => null;

  void finish() {
    if (error case final e?) {
      _done.completeError(e);
    } else {
      _done.complete();
    }
  }

  @override
  Future<void> closeModel() => _done.future;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
