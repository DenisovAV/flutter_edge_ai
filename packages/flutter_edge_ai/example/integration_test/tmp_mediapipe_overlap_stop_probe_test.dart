// TEMPORARY probe for the flutter_edge_ai_mediapipe 1.4.0 review, not a
// regression test: delete it once its numbers are recorded.
//
// Two overlapping starts on ONE native session, through the raw platform
// calls: the Dart session never lets them overlap and rebuilds the native
// session after a stopped turn without text, so it cannot reach this code.
// The first generation (G1) is in the prefill of a long prompt when the second
// start arrives and MediaPipe refuses it. The stop must still end G1 at its
// first text:
//   A. start, stop, start: the stop is held for G1, and the refused start must
//      not take it away;
//   B. start, start, stop: the stop is held for the second start and must pass
//      back to G1 when that start is refused. Five times: when the refusal
//      comes before the stop, the stop is G1's from the start.
// A run in which no start was refused, or whose first text came before the
// stop returned, proves nothing, and fails.
//
// Model staged as for mediapipe_stop_test.dart:
//   flutter test integration_test/tmp_mediapipe_overlap_stop_probe_test.dart -d <id>
import 'dart:async';
import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
// ignore: implementation_imports — drives the native session under the probe.
import 'package:flutter_edge_ai_mediapipe/src/mobile/mobile_inference_session.dart'
    show eventChannel, platformService;
import 'package:flutter_test/flutter_test.dart';

import 'inference_test_helpers.dart';
import 'voice_test_helpers.dart' show awaitSimulatorSemantics, stagedModelPath;

const _task = String.fromEnvironment(
  'TASK',
  defaultValue: 'Qwen2.5-1.5B-Instruct_multi-prefill-seq_q8_ekv4096.task',
);

/// How many times the filler sentence is repeated: 60 is about 1,400 tokens.
const _repeats = int.fromEnvironment('REPEATS', defaultValue: 60);

String _asPrompt(String text) => Message(
  text: text,
  isUser: true,
).transformToChatPrompt(type: ModelType.qwen, fileType: ModelFileType.task);

final _longPrompt = _asPrompt(
  '${List.filled(_repeats, 'The lighthouse keeper climbed the stairs every '
  'evening, lit the lamp and wrote the weather into his log book. ').join()}'
  '\nContinue this story in 2000 words.',
);

/// A start MediaPipe refused because a generation runs: Android's text, then
/// iOS's and the name of its error case.
final _refused = RegExp(
  'Previous invocation|already in progress|illegalMethodCall',
);

/// What one overlapping pair of starts did.
class _Run {
  final clock = Stopwatch()..start();
  final text = StringBuffer();
  final refusals = <String>[];

  /// An error that is no refusal; it ends the run.
  String? failure;
  Duration? firstText;
  Duration? end;
  Duration? stopReturned;
  final ended = Completer<void>();

  void onError(String error) {
    if (_refused.hasMatch(error)) {
      refusals.add(error);
    } else {
      failure ??= error;
      if (!ended.isCompleted) ended.complete();
    }
  }

  void onEvent(Object? event) {
    if (event is! Map) return;
    if (event['code'] != null) {
      onError('${event['message']}');
      print('[overlap] error event at ${clock.elapsed}: ${event['message']}');
      return;
    }
    final part = event['partialResult'] as String? ?? '';
    if (part.isNotEmpty) firstText ??= clock.elapsed;
    text.write(part);
    if (event['done'] == true && !ended.isCompleted) {
      end = clock.elapsed;
      ended.complete();
    }
  }

  void start(int id, String name) {
    platformService
        .generateResponseAsyncForSession(id)
        .then(
          (_) => print('[overlap] $name returned at ${clock.elapsed}'),
          onError: (Object e) {
            onError('$e');
            print('[overlap] $name refused at ${clock.elapsed}: $e');
          },
        );
  }

  /// Returns once the platform has taken the stop.
  Future<void> stop(int id) {
    return platformService.stopGenerationForSession(id).then((_) {
      stopReturned = clock.elapsed;
      print('[overlap] stop returned at $stopReturned');
    }, onError: (Object e) => print('[overlap] stop failed: $e'));
  }
}

void main() {
  initIntegrationTest();
  setUpAll(awaitSimulatorSemantics);

  testWidgets(
    'a stop ends the running generation when a second start on the same '
    'native session is refused',
    skip: !(Platform.isAndroid || Platform.isIOS),
    timeout: const Timeout(Duration(minutes: 30)),
    (_) async {
      await registerTestEngines();
      final path = await stagedModelPath(_task);
      expect(path, isNotNull, reason: '$_task is not staged on this device');
      await FlutterEdgeAi.installModel(
        modelType: ModelType.qwen,
        fileType: ModelFileType.task,
      ).fromFile(path!).install();
      final model = await FlutterEdgeAi.getActiveModel(
        maxTokens: const int.fromEnvironment('MAX_TOKENS', defaultValue: 4096),
        preferredBackend: PreferredBackend.cpu,
      );
      final notExercised = <String>[];
      try {
        for (final (index, order) in [
          'start, stop, start',
          for (var i = 1; i <= 5; i++) 'start, start, stop #$i',
        ].indexed) {
          final id = 900001 + index;
          await platformService.createSessionForId(
            sessionId: id,
            temperature: 0,
            randomSeed: 1,
            topK: 1,
          );
          await platformService.addQueryChunkToSession(id, _longPrompt);
          final run = _Run();
          final events = eventChannel.receiveBroadcastStream().listen((e) {
            if (e is Map && e['sessionId'] == id) run.onEvent(e);
          });
          try {
            run.start(id, 'start 1');
            // Long enough for MediaPipe to have taken it, short of its text.
            await Future<void>.delayed(const Duration(milliseconds: 50));
            if (index == 0) {
              await run.stop(id); // or start 2 can overtake it on Android
              run.start(id, 'start 2');
            } else {
              run.start(id, 'start 2');
              await run.stop(id);
            }
            await run.ended.future.timeout(const Duration(minutes: 10));
            print(
              '[overlap] $order: ${run.refusals.length} refused, first text '
              '${run.firstText}, end ${run.end}, ${run.text.length} chars',
            );
            expect(run.failure, isNull, reason: '$order: another error');
            if (run.refusals.isEmpty) {
              notExercised.add('$order: overlap not exercised');
              continue;
            }
            expect(run.text.toString(), isNotEmpty, reason: '$order: no text');
            final stopped = run.stopReturned;
            if (stopped == null || run.firstText! <= stopped) {
              notExercised.add('$order: hold not exercised');
              continue;
            }
            expect(
              run.text.length,
              lessThan(200),
              reason: '$order: the stop was lost, the generation ran on',
            );
            expect(
              run.end! - run.firstText!,
              lessThan(const Duration(seconds: 10)),
              reason: '$order: the generation ran on past its first text',
            );
          } finally {
            await events.cancel();
            await platformService.closeSessionId(id);
          }
        }
      } finally {
        await model.close();
      }
      if (notExercised.isNotEmpty) {
        fail('$notExercised');
      }
    },
  );
}
