// Where the runtime side's types meet core's: an app that drives the public
// `GenAiFfiClient` sees core's types only.
@TestOn('vm')
library;

import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/core_types.dart';
import 'package:flutter_edge_ai_onnx/src/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/runtime/runtime_log.dart';
import 'package:flutter_edge_ai_onnx/src/runtime/runtime_types.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes/fake_gen_ai_worker.dart';

void main() {
  test('each backend and turn end maps to the one of its name', () {
    expect(
      RuntimeBackend.values.map((b) => b.core.name),
      RuntimeBackend.values.map((b) => b.name),
    );
    expect(
      PreferredBackend.values.map((b) => b.runtime.name),
      PreferredBackend.values.map((b) => b.name),
    );
    expect(
      RuntimeTurnEnd.values.map((e) => e.core.name),
      TurnEnd.values.map((e) => e.name),
    );
  });

  test("a turn's metrics keep their fields", () {
    final metrics = const RuntimeTurnMetrics(
      inputTokens: 1,
      outputTokens: 2,
      timeToFirstToken: Duration(milliseconds: 3),
      tokensPerSecond: 4,
    ).core;
    expect(metrics.inputTokens, 1);
    expect(metrics.outputTokens, 2);
    expect(metrics.timeToFirstToken, const Duration(milliseconds: 3));
    expect(metrics.tokensPerSecond, 4);
  });

  test("a refused prompt fails generate() with core's exception", () async {
    final client = GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry);
    addTearDown(client.shutdown);
    await client.load('model');
    await expectLater(
      client
          .generate(
            GenAiTurn(
              userContent: jsonEncode({'contextFull': true}),
              isFirstTurn: true,
            ),
          )
          .drain<void>(),
      throwsA(isA<ContextLimitException>()),
    );
  });

  test("withCoreErrors keeps the stack and every other error", () async {
    final stack = StackTrace.fromString('here');
    Object? error;
    StackTrace? seen;
    withCoreErrors(
      Stream.error(const RuntimeContextLimitException('full'), stack),
    ).listen(null, onError: (Object e, StackTrace s) => (error, seen) = (e, s));
    await pumpEventQueue();
    expect(error, isA<ContextLimitException>());
    expect((error! as ContextLimitException).message, 'full');
    expect('$seen', 'here');

    final other = StateError('other');
    await expectLater(withCoreErrors(Stream.error(other)), emitsError(other));
  });

  test("a client sends this isolate's log to core's", () {
    final print = debugPrint;
    addTearDown(() => debugPrint = print);
    final printed = <String?>[];
    debugPrint = (message, {wrapWidth}) => printed.add(message);
    GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry);
    runtimeLog('here');
    expect(printed, ['here']);
  });

  test("a verbose line keeps its level on the way to core's log", () {
    final print = debugPrint;
    final level = edgeAiLogLevel;
    addTearDown(() {
      debugPrint = print;
      edgeAiLogLevel = level;
    });
    final printed = <String?>[];
    debugPrint = (message, {wrapWidth}) => printed.add(message);
    GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry);
    edgeAiLogLevel = EdgeAiLogLevel.info;
    runtimeLog('a prompt', verbose: true);
    expect(printed, isEmpty);
    edgeAiLogLevel = EdgeAiLogLevel.verbose;
    runtimeLog('a prompt', verbose: true);
    expect(printed, ['a prompt']);
  });

  test("a client's worker logs at core's level", () async {
    final level = edgeAiLogLevel;
    addTearDown(() => edgeAiLogLevel = level);
    for (final core in EdgeAiLogLevel.values) {
      edgeAiLogLevel = core;
      final client = GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry);
      addTearDown(client.shutdown);
      await client.load('model');
      expect(
        await client
            .generate(
              GenAiTurn(
                userContent: jsonEncode({
                  'echoLogLevel': true,
                  'chunks': <String>[],
                }),
                isFirstTurn: true,
              ),
            )
            .join(),
        core.name,
      );
    }
  });
}
