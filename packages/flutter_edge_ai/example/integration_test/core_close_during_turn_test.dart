// Closes that happen while a turn streams, on a real LiteRT-LM engine (core
// owns the close of every role):
// - a model close while one session streams a long reply and a second
//   openSession waits behind that turn (its native create waits for the
//   engine's native mutex, which the running turn holds): the close stops the
//   running turn first, so it ends in about the time a stop takes, not after
//   the whole generation;
// - getActiveModel with other parameters while a turn streams: the cache
//   closes the old model, whose turn ends at once, and hands out the new one;
// - a legacy createSession while the previous session is still closing.
//
// Every bound is generous (seconds); the turns asked for run for minutes.
//
// Models: macOS ~/models (container Documents fallback), Linux ~/models,
// Windows %USERPROFILE%\models, Android /data/local/tmp/flutter_gemma_test.
//
// Run, one backend at a time:
//   flutter test integration_test/core_close_during_turn_test.dart -d macos
//   flutter test integration_test/core_close_during_turn_test.dart -d macos \
//     --dart-define=CLOSE_BACKEND=gpu
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'inference_test_helpers.dart' show registerTestEngines;
import 'local_model_file_io.dart' show macosStagedFilePath;
import 'voice_test_helpers.dart' show stagedModelPath;

const _backendName = String.fromEnvironment(
  'CLOSE_BACKEND',
  defaultValue: 'cpu',
);
const _modelFile = String.fromEnvironment(
  'CLOSE_MODEL',
  defaultValue: 'gemma-4-E2B-it.litertlm',
);

/// A reply that runs for minutes on every backend.
const _longPrompt =
    'Count from 1 to 5000, writing each number on its own line, '
    'with no other text.';

/// What a close during a turn may take: a stop, plus the engine's close.
const _closeBound = Duration(seconds: 10);

Future<String> _modelPath() async {
  final home = Platform.environment['HOME'];
  String? path;
  if (Platform.isMacOS) {
    path = macosStagedFilePath(_modelFile);
  } else if (Platform.isLinux) {
    path = '$home/models/$_modelFile';
  } else if (Platform.isWindows) {
    path = '${Platform.environment['USERPROFILE']}\\models\\$_modelFile';
  } else {
    path = await stagedModelPath(_modelFile);
  }
  if (path == null || !File(path).existsSync()) {
    throw StateError('$_modelFile is not staged for this platform ($path)');
  }
  return path;
}

void _result(String line) =>
    debugPrint('RESULT close_during_turn/$_backendName $line');

/// A turn of [session] on [_longPrompt], streaming, through the engine's
/// turn API as core's chat runs it: completes once its first text arrived.
Future<_Streaming> _startLongTurn(InferenceModelSession session) async {
  await session.addQueryChunk(const Message(text: _longPrompt, isUser: true));
  // ignore: invalid_use_of_protected_member
  final turn = session.startTurn();
  final streaming = _Streaming(turn);
  await streaming.firstText.future.timeout(
    const Duration(minutes: 2),
    onTimeout: () => fail('the long turn produced no text'),
  );
  return streaming;
}

final class _Streaming {
  _Streaming(this.turn) {
    turn.text.listen(
      (chunk) {
        chars += chunk.length;
        if (!firstText.isCompleted && chunk.isNotEmpty) firstText.complete();
      },
      onError: (Object e) {
        error = e;
        if (!firstText.isCompleted) firstText.completeError(e);
      },
      onDone: () {
        textDone.complete();
        stopwatch.stop();
      },
    );
  }

  final EngineTurn turn;
  final firstText = Completer<void>();
  final textDone = Completer<void>();
  final stopwatch = Stopwatch()..start();
  var chars = 0;
  Object? error;

  /// The text stream's end and the turn's end, bounded.
  Future<TurnEnd?> ended(Duration bound) async {
    await textDone.future.timeout(
      bound,
      onTimeout: () => fail('the turn text did not end within $bound'),
    );
    return turn.end?.timeout(bound);
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final backend = PreferredBackend.values.byName(_backendName);

  Future<InferenceModel> load({required int maxTokens}) async {
    await registerTestEngines();
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemma4,
      fileType: ModelFileType.litertlm,
    ).fromFile(await _modelPath()).install();
    return FlutterEdgeAi.getActiveModel(
      maxTokens: maxTokens,
      preferredBackend: backend,
    );
  }

  testWidgets('a model close while one session streams and a second '
      'openSession waits behind its turn ends in seconds', (tester) async {
    final model = await load(maxTokens: 4096);
    final first = await model.openSession(topK: 1);
    final streaming = await _startLongTurn(first);

    Object? secondOutcome;
    var secondSettled = false;
    final second = model
        .openSession(topK: 1)
        .then<void>(
          (s) {
            secondOutcome = s;
            secondSettled = true;
          },
          onError: (Object e) {
            secondOutcome = e;
            secondSettled = true;
          },
        );
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final secondWasPending = !secondSettled;

    final sw = Stopwatch()..start();
    Object? closeError;
    try {
      await model.close().timeout(const Duration(seconds: 90));
    } catch (e) {
      closeError = e;
    }
    sw.stop();
    final end = await streaming.ended(_closeBound);
    await second.timeout(_closeBound);
    if (secondOutcome case final InferenceModelSession s) await s.close();

    _result(
      'model_close_ms=${sw.elapsedMilliseconds} closeError=$closeError '
      'secondPending=$secondWasPending '
      'second=${secondOutcome.runtimeType} turnEnd=$end '
      'turnError=${streaming.error?.runtimeType} chars=${streaming.chars}',
    );
    expect(closeError, isNull);
    expect(secondWasPending, isTrue, reason: 'the open did not wait');
    expect(sw.elapsed, lessThan(_closeBound));
    expect(end, anyOf(TurnEnd.closed, TurnEnd.stopped));
    expect(streaming.error, anyOf(isNull, isA<StateError>()));
    expect(
      secondOutcome,
      anyOf(isA<StateError>(), isA<InferenceModelSession>()),
    );
  });

  testWidgets('getActiveModel with other parameters while a turn streams '
      'closes the old model at once', (tester) async {
    final old = await load(maxTokens: 4096);
    final session = await old.openSession(topK: 1);
    final streaming = await _startLongTurn(session);

    final sw = Stopwatch()..start();
    final replaced = FlutterEdgeAi.getActiveModel(
      maxTokens: 2048,
      preferredBackend: backend,
    );
    final end = await streaming.ended(_closeBound);
    final turnEndedMs = sw.elapsedMilliseconds;
    final model = await replaced.timeout(const Duration(seconds: 60));
    final newModelMs = sw.elapsedMilliseconds;

    final check = await model.openSession(topK: 1);
    await check.addQueryChunk(
      const Message(text: 'Reply with the word OK only.', isUser: true),
    );
    final reply = await check.getResponse();
    await check.close();

    _result(
      'old_turn_end_ms=$turnEndedMs new_model_ms=$newModelMs turnEnd=$end '
      'turnError=${streaming.error?.runtimeType} '
      'newModelReply="${reply.trim()}"',
    );
    expect(identical(model, old), isFalse);
    expect(end, anyOf(TurnEnd.closed, TurnEnd.stopped));
    expect(streaming.error, anyOf(isNull, isA<StateError>()));
    expect(reply.trim(), isNotEmpty);
  });

  testWidgets('a legacy createSession while the previous session is still '
      'closing gets a working session in seconds', (tester) async {
    final model = await load(maxTokens: 2048);
    // The legacy lane is what this test covers.
    // ignore: deprecated_member_use
    final previous = await model.createSession(topK: 1);
    await previous.addQueryChunk(
      const Message(text: _longPrompt, isUser: true),
    );
    final firstChunk = Completer<void>();
    final previousDone = Completer<void>();
    Object? previousError;
    previous.getResponseAsync().listen(
      (chunk) {
        if (!firstChunk.isCompleted && chunk.isNotEmpty) firstChunk.complete();
      },
      onError: (Object e) => previousError = e,
      onDone: previousDone.complete,
    );
    await firstChunk.future.timeout(const Duration(minutes: 2));

    final sw = Stopwatch()..start();
    Object? closeError;
    final closing = previous.close().catchError((Object e) {
      closeError = e;
    });
    final next = await model
        // ignore: deprecated_member_use
        .createSession(topK: 1)
        .timeout(const Duration(seconds: 90));
    final createMs = sw.elapsedMilliseconds;
    await closing.timeout(_closeBound);
    await previousDone.future.timeout(_closeBound);

    await next.addQueryChunk(
      const Message(text: 'Reply with the word OK only.', isUser: true),
    );
    final reply = await next.getResponse();
    await next.close();
    await model.close();

    _result(
      'create_session_ms=$createMs previousCloseError=$closeError '
      'previousStreamError=${previousError?.runtimeType} '
      'nextReply="${reply.trim()}"',
    );
    expect(closeError, isNull);
    expect(createMs, lessThan(_closeBound.inMilliseconds));
    expect(reply.trim(), isNotEmpty);
  });
}
