// A turn the context window refuses ends as a context limit, and the session
// keeps working afterwards (#882).
//
// MediaPipe refuses an input that does not fit what the window has left, and
// reports it in one of two ways depending on whether the async predict started
// before the graph rejected the chunk: `generateResponseAsync` throws
// `OUT_OF_RANGE`, or the turn settles with no text and the session is dead
// afterwards. Before the fix neither reached Dart, so the turn came back empty
// and every later turn failed with "Graph has errors".
//
// A turn that decodes into the window and fills it ends normally, but the
// session it ran on is left wedged (MediaPipe never calls back on its next
// generation and keeps the engine locked). The window-full test below repeats
// one question until the window is full: every turn must end, and the ones past
// the end are refused as a context limit at once, not hung. A full window
// leaves room for no input at all, so what a later turn recalls is checked by
// the first test (a refusal that leaves room), not there.
//
// Model: Qwen2.5-0.5B-Instruct_multi-prefill-seq_q8_ekv1280.task at
// maxTokens 512, the model and the settings the report used, on the CPU
// (MediaPipe's `.task` GPU path does not load on iOS). Stage it first
// (`stagedModelPath`): on Android in /data/local/tmp/flutter_gemma_test/, on
// iOS in the app's Documents. `--dart-define=IOS_TEST_DOCS_DIR=<dir>` points an
// iOS simulator at a host directory instead.
//
// Run:
//   cd example && flutter test integration_test/mediapipe_context_limit_test.dart -d <id>
//
// What differs on iOS: its native side has no refusal code and no snapshot, so
// a refused turn is a plain error there, not a ContextLimitException, and the
// history comes back by the Dart side's replay. The rest is asked of both.
//
// The blocking arm runs the async call and waits on our own thread, because
// MediaPipe's blocking call takes the process down on a refused input before
// any Kotlin catch runs (#882). It is opt-in only because it doubles the run:
//   --dart-define=RUN_BLOCKING_REFUSAL_TEST=true
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'inference_test_helpers.dart' show registerTestEngines;
import 'voice_test_helpers.dart' show stagedModelPath;

/// The blocking arm is opt-in because it doubles the run (see the header).
const _runBlockingArm = bool.fromEnvironment('RUN_BLOCKING_REFUSAL_TEST');
const _taskFilename = 'Qwen2.5-0.5B-Instruct_multi-prefill-seq_q8_ekv1280.task';

Future<String?> _localTaskPath() async {
  const hostDir = String.fromEnvironment('IOS_TEST_DOCS_DIR');
  if (Platform.isIOS && hostDir.isNotEmpty) {
    const p = '$hostDir/$_taskFilename';
    if (File(p).existsSync()) return p;
  }
  return stagedModelPath(_taskFilename);
}

Future<void> _install() async {
  final local = await _localTaskPath();
  if (local == null) {
    fail('$_taskFilename is not staged on this device (see the header).');
  }
  await FlutterEdgeAi.installModel(
    modelType: ModelType.qwen,
    fileType: ModelFileType.task,
  ).fromFile(local).install();
}

/// A turn the window refused, as this platform reports it: only Android's
/// native side tells a refusal from another failure. A hang (a timeout), a
/// session lost with its history (a StateError) and a start that met a running
/// generation (Android: "Previous invocation still processing"; iOS: "Response
/// generation is already in progress", or its case name) are not refusals.
final Matcher _isRefusal = allOf(
  Platform.isIOS
      ? allOf(
          isNotNull,
          isNot(isA<TimeoutException>()),
          isNot(isA<StateError>()),
        )
      : isA<ContextLimitException>(),
  isNot(
    predicate<Object?>(
      (e) => RegExp(
        'Previous invocation|already in progress|illegalMethodCall',
      ).hasMatch('$e'),
      'a start refused by a running generation',
    ),
  ),
);

/// About 800 tokens: comfortably more than the 512-token window has left after
/// the first turn, and small enough that a slow prefill cannot be mistaken for
/// a turn that never settles. A larger one (2,000 tokens) made the emulator run
/// sit for the whole test timeout with no event either way, which is a
/// different question from the one this test asks.
String _tooLong() => 'The archive index follows. ' * 120;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  if (!Platform.isAndroid && !Platform.isIOS) {
    testWidgets(
      'MediaPipe context limit (#882): the .task engine has no desktop build',
      (_) async {},
      skip: true,
    );
    return;
  }

  group('MediaPipe context limit (#882)', () {
    setUpAll(() async {
      await registerTestEngines();
      await _install();
    });

    testWidgets('a refused turn is a context limit, and the session survives '
        'it with its history', (t) async {
      final model = await FlutterEdgeAi.getActiveModel(
        maxTokens: 512,
        preferredBackend: PreferredBackend.cpu,
      );
      final session = await model.openSession(temperature: 0.0, topK: 1);
      try {
        await session.addQueryChunk(
          const Message(text: 'My name is Alice. Remember it.', isUser: true),
        );
        final first = await session.getResponseAsync().join();
        // ignore: avoid_print
        print('[context-limit] first="$first"');
        expect(
          first.trim(),
          isNotEmpty,
          reason: 'the first turn should answer',
        );

        Object? refusal;
        String text = '';
        try {
          await session.addQueryChunk(Message(text: _tooLong(), isUser: true));
          final started = DateTime.now();
          text = await session.getResponseAsync().join().timeout(
            const Duration(minutes: 3),
          );
          // ignore: avoid_print
          print(
            '[context-limit] long turn took '
            '${DateTime.now().difference(started).inSeconds}s',
          );
        } catch (e) {
          refusal = e;
        }
        // ignore: avoid_print
        print('[context-limit] refusal=$refusal text="${text.length} chars"');

        // One of the two arms of the race, and both are the same event to the
        // caller. What must never happen is the silent empty reply.
        expect(
          refusal,
          _isRefusal,
          reason:
              'an input too long for the window is a context limit, not an '
              'empty answer',
        );

        // The session was put back to what it held before the refused turn, so
        // the conversation is still there and the next message works.
        await session.addQueryChunk(
          const Message(text: 'What is my name? One word.', isUser: true),
        );
        final after = await session.getResponseAsync().join();
        // ignore: avoid_print
        print('[context-limit] after="$after"');
        expect(
          after.toLowerCase(),
          contains('alice'),
          reason:
              'the session must be usable after the refusal, with the '
              'history the clone carried',
        );
      } finally {
        await session.close();
      }
    }, timeout: const Timeout(Duration(minutes: 8)));

    // A turn stopped before any text is taken back: the session builds its
    // native session again and replays the history into it. The native
    // snapshot of the next turn is then the empty session the replay went
    // into, so a refusal there has to replay the history again, or the
    // conversation is silently lost (1.3.4).
    testWidgets('a refusal after a replay keeps the history', (t) async {
      final model = await FlutterEdgeAi.getActiveModel(
        maxTokens: 512,
        preferredBackend: PreferredBackend.cpu,
      );
      final session = await model.openSession(temperature: 0.0, topK: 1);
      try {
        await session.addQueryChunk(
          const Message(text: 'My name is Alice. Remember it.', isUser: true),
        );
        final first = await session.getResponseAsync().join();
        // ignore: avoid_print
        print('[replay-refusal] first="$first"');

        // A turn stopped before its first token, so it is taken back and the
        // native session is rebuilt by replaying the history. The stop is the
        // consumer's cancel, made before the generation is asked for, so no
        // device is fast enough to write a token first (a timed stop raced
        // the first token: a fast emulator answered within 100 ms).
        await session.addQueryChunk(
          Message(
            text: 'Summarize this. ${'A short note. ' * 40}',
            isUser: true,
          ),
        );
        final stopped = StringBuffer();
        final subscription = session.getResponseAsync().listen(stopped.write);
        await subscription.cancel();
        // ignore: avoid_print
        print('[replay-refusal] stopped="${stopped.length} chars"');
        expect(stopped.toString(), isEmpty);

        Object? refusal;
        try {
          await session.addQueryChunk(Message(text: _tooLong(), isUser: true));
          await session.getResponseAsync().join().timeout(
            const Duration(minutes: 3),
          );
        } catch (e) {
          refusal = e;
        }
        // ignore: avoid_print
        print('[replay-refusal] refusal=$refusal');
        expect(refusal, _isRefusal);

        await session.addQueryChunk(
          const Message(text: 'What is my name? One word.', isUser: true),
        );
        final after = await session.getResponseAsync().join();
        // ignore: avoid_print
        print('[replay-refusal] after="$after"');
        expect(
          after.toLowerCase(),
          contains('alice'),
          reason: 'the refusal must not drop the replayed history',
        );
      } finally {
        await session.close();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    // A turn whose decode reaches the window ends normally, but MediaPipe's next
    // generation on that session never called back and left the engine locked
    // (native log: "Reached max sequence length. Decoding aborted."), so the
    // turn after it hung with no event. Each turn here repeats the same
    // question until the window is full: every one of them has to end, and the
    // turns past the end of the window are refused as a context limit.
    testWidgets(
      'a turn after one that filled the window ends instead of hanging',
      (t) async {
        final model = await FlutterEdgeAi.getActiveModel(
          maxTokens: 512,
          preferredBackend: PreferredBackend.cpu,
        );
        final session = await model.openSession(temperature: 0.0, topK: 1);
        try {
          final outcomes = <String>[];
          Object? last;
          for (var i = 1; i <= 6; i++) {
            Object? error;
            var text = '';
            try {
              await session.addQueryChunk(
                const Message(
                  text: 'Count from 1 to 60, numbers separated by spaces.',
                  isUser: true,
                ),
              );
              text = await session.getResponseAsync().join().timeout(
                const Duration(minutes: 2),
              );
            } catch (e) {
              error = e;
            }
            last = error;
            outcomes.add(
              error == null
                  ? 'text(${text.length})'
                  : error.runtimeType.toString(),
            );
            // ignore: avoid_print
            print('[context-limit fill $i] ${outcomes.last} error=$error');
            if (i == 1) {
              expect(error, isNull, reason: 'the first turn fits the window');
              expect(text.trim(), isNotEmpty, reason: 'turn 1 has no text');
            }
            expect(
              error,
              anyOf(isNull, _isRefusal),
              reason:
                  'turn $i must end with text or as a context limit, never '
                  'hang or fail otherwise (outcomes: $outcomes)',
            );
          }
          expect(
            last,
            _isRefusal,
            reason: 'a full window refuses the next turn (outcomes: $outcomes)',
          );
        } finally {
          await session.close();
        }
      },
      timeout: const Timeout(Duration(minutes: 15)),
    );

    // Last on purpose: the blocking path runs the async call and waits on our
    // own thread, so it reports the refusal instead of reaching the native
    // blocking call that aborts the process on a refused input (#882). Opt-in
    // only because it doubles the run; see the header.
    testWidgets(
      'the blocking path reports the same refusal',
      (t) async {
        final model = await FlutterEdgeAi.getActiveModel(
          maxTokens: 512,
          preferredBackend: PreferredBackend.cpu,
        );
        final session = await model.openSession(temperature: 0.0, topK: 1);
        try {
          Object? refusal;
          try {
            await session.addQueryChunk(
              Message(text: _tooLong(), isUser: true),
            );
            // ignore: avoid_print
            print('[context-limit blocking] calling');
            await session.getResponse().timeout(const Duration(minutes: 3));
            // ignore: avoid_print
            print('[context-limit blocking] returned');
          } catch (e) {
            refusal = e;
          }
          // ignore: avoid_print
          print('[context-limit blocking] refusal=$refusal');
          expect(refusal, _isRefusal);
        } finally {
          await session.close();
        }
      },
      timeout: const Timeout(Duration(minutes: 8)),
      // flutter_test takes a bool here, so the reason is in the header: the
      // process aborts inside MediaPipe on this path (#882).
      skip: !_runBlockingArm,
    );
  });
}
