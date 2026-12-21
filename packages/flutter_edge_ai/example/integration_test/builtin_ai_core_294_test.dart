// What a built-in OS model reports after a turn and what `chat.clone()` copies
// (core 2.9.4), on a real OS model.
//
// Run:
//   flutter test integration_test/builtin_ai_core_294_test.dart -d <device> \
//     --dart-define=BUILTIN_AI_REQUIRED=true
// and on the web:
//   flutter drive --driver=test_driver/integration_test.dart \
//     --target=integration_test/builtin_ai_core_294_test.dart -d chrome \
//     --dart-define=BUILTIN_AI_REQUIRED=true
//
// Without the OS model every test is skipped, unless BUILTIN_AI_REQUIRED is
// set: then each fails, so a run without the model never reads green
// (`flutter drive` reports a skipped test as passed).
// Nothing is in setUp (Rule 6b): each test calls needModel() first.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_builtin_ai/flutter_edge_ai_builtin_ai.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _required = bool.fromEnvironment('BUILTIN_AI_REQUIRED');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  InferenceModel? model;
  String? unavailable;

  Future<InferenceModel?> ensureModel() async {
    if (model != null || unavailable != null) return model;
    await FlutterEdgeAi.initialize(inferenceEngines: const [BuiltInAiEngine()]);
    final status = await BuiltInAi.availability().timeout(
      const Duration(seconds: 45),
    );
    if (status != BuiltInAiAvailability.available) {
      unavailable = 'BuiltInAI is $status here';
      return null;
    }
    final spec = BuiltInAiModels.forCurrentPlatform!;
    await FlutterEdgeAi.installModel(
      modelType: spec.modelType,
      fileType: spec.fileType,
    ).fromBundled(spec.name).install();
    return model = await FlutterEdgeAi.getActiveModel(maxTokens: 4096);
  }

  /// The model, or null after marking the test skipped; a failure instead
  /// with BUILTIN_AI_REQUIRED.
  Future<InferenceModel?> needModel() async {
    final m = await ensureModel();
    if (m == null) {
      if (_required) fail('BUILTIN_AI_REQUIRED is set, but ${unavailable!}');
      markTestSkipped(unavailable!);
    }
    return m;
  }

  Future<String> ask(InferenceChat chat, String text) async {
    await chat.addQueryChunk(Message(text: text, isUser: true));
    final reply = StringBuffer();
    await for (final part in chat.generateChatResponseAsync()) {
      if (part is TextResponse) reply.write(part.token);
    }
    return '$reply';
  }

  const story = Message(
    text: 'Write a long story about the sea.',
    isUser: true,
  );
  final windows = !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
  final snapshots =
      !kIsWeb &&
      const {
        TargetPlatform.android,
        TargetPlatform.iOS,
        TargetPlatform.macOS,
      }.contains(defaultTargetPlatform);

  test('a completed turn: the time to the first text, no end', () async {
    final m = await needModel();
    if (m == null) return;
    final chat = await m.openChat();
    try {
      const prompt = 'Count from 1 to 30, separated by commas.';
      final clock = Stopwatch()..start();
      final reply = await ask(chat, prompt);
      final took = clock.elapsed;
      final first = await chat.contextTokens();
      debugPrint(
        '[core294] $took, ${chat.lastTurnMetrics}, context $first: $reply',
      );
      expect(chat.lastTurnEnd, isNull);
      final firstText = chat.lastTurnMetrics?.timeToFirstToken;
      if (windows) {
        expect(firstText, isNull);
      } else {
        expect(firstText, greaterThan(Duration.zero));
        expect(firstText, lessThan(took));
      }
      if (kIsWeb) {
        // The browser's own count holds the first prompt and rises with the
        // second turn.
        expect(
          first,
          greaterThanOrEqualTo(await chat.session.sizeInTokens(prompt)),
        );
        await ask(chat, 'And now from 31 to 40.');
        final second = await chat.contextTokens();
        debugPrint('[core294] context after the second turn: $second');
        expect(second, greaterThan(first!));
      } else {
        expect(first, isNull);
      }
    } finally {
      await chat.close();
    }
  });

  test('a stopped turn ends stopped, without metrics', () async {
    final m = await needModel();
    if (m == null) return;
    final chat = await m.openChat();
    try {
      await chat.addQueryChunk(story);
      var asked = false;
      await for (final _ in chat.generateChatResponseAsync()) {
        if (asked) continue;
        asked = true;
        await chat.stopGeneration();
      }
      expect(asked, isTrue);
      if (!windows) {
        expect(chat.lastTurnEnd, TurnEnd.stopped);
        expect(chat.lastTurnMetrics, isNull);
      }
    } finally {
      await chat.close();
    }
  });

  test('a session closed mid-reply fails the turn with StateError and keeps '
      'the partial reply', () async {
    final m = await needModel();
    if (m == null) return;
    final chat = await m.openChat();
    try {
      await chat.addQueryChunk(story);
      final seen = StringBuffer();
      Object? error;
      try {
        await for (final part in chat.generateChatResponseAsync()) {
          if (part is! TextResponse) continue;
          if (seen.isEmpty) unawaited(chat.session.close());
          seen.write(part.token);
        }
      } catch (e) {
        error = e;
      }
      debugPrint('[core294] close mid-reply: $error, ${chat.lastTurnEnd}');
      expect(seen.toString(), isNotEmpty);
      if (!windows) {
        expect(error, isA<StateError>());
        expect(chat.lastTurnEnd, TurnEnd.closed);
      }
    } finally {
      await chat.close();
    }
  });

  test('a copy knows the conversation, and the two go on apart', () async {
    final m = await needModel();
    if (m == null) return;
    final chat = await m.openChat(systemInstruction: 'Answer in one sentence.');
    InferenceChat? copy;
    try {
      await ask(chat, 'My cat is called Pixel. Remember it.');
      if (!snapshots) {
        await expectLater(chat.clone(), throwsUnsupportedError);
        return;
      }
      copy = await chat.clone();
      final fromCopy = await ask(copy, 'What is my cat called?');
      debugPrint('[core294] copy: $fromCopy');
      expect(fromCopy, contains('Pixel'));

      await ask(copy, 'My dog is called Biscuit. Remember it.');
      final fromFirst = await ask(chat, 'What is my dog called?');
      debugPrint('[core294] first: $fromFirst');
      expect(fromFirst, isNot(contains('Biscuit')));
      expect(await ask(chat, 'What is my cat called?'), contains('Pixel'));
    } finally {
      await copy?.close();
      await chat.close();
    }
  });

  test('a copy right after a stop or a cancel, ten times each', () async {
    final m = await needModel();
    if (m == null) return;
    if (!snapshots) return markTestSkipped('no snapshots on this platform');
    for (var i = 0; i < 10; i++) {
      for (final cancel in [false, true]) {
        final chat = await m.openChat();
        InferenceChat? copy;
        try {
          await chat.addQueryChunk(story);
          if (cancel) {
            final first = Completer<void>();
            final sub = chat.generateChatResponseAsync().listen((part) {
              if (part is TextResponse && !first.isCompleted) {
                first.complete();
              }
            });
            await first.future;
            await sub.cancel();
          } else {
            var asked = false;
            await for (final part in chat.generateChatResponseAsync()) {
              if (asked || part is! TextResponse) continue;
              asked = true;
              await chat.stopGeneration();
            }
          }
          final clock = Stopwatch()..start();
          copy = await chat.clone();
          debugPrint(
            '[core294] copy after ${cancel ? 'a cancel' : 'a stop'} #$i in '
            '${clock.elapsedMilliseconds} ms, end ${chat.lastTurnEnd}',
          );
          expect(chat.lastTurnEnd, TurnEnd.stopped);
          // The copy answers, so its session is free.
          expect(await ask(copy, 'Say OK.'), isNotEmpty);
        } finally {
          await copy?.close();
          await chat.close();
        }
      }
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('after a turn the native host holds queued input and exports no '
      'snapshot of it', () async {
    final m = await needModel();
    if (m == null) return;
    if (!snapshots) return markTestSkipped('no snapshots on this platform');
    final chat = await m.openChat();
    try {
      await ask(chat, 'Hello.');
      await chat.addQueryChunk(const Message(text: 'Queued.', isUser: true));
      await expectLater(chat.clone(), throwsUnsupportedError);
      // The reason: the native host refuses the snapshot itself.
      // ignore: experimental_member_use
      final native = (chat.session as BuiltInAiSession).localAiSession;
      await expectLater(
        native.exportSnapshot(),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'SESSION_HAS_PENDING_INPUT',
          ),
        ),
      );
    } finally {
      await chat.close();
    }
  });
}
