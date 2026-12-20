// What a built-in OS model reports after a turn and what `chat.clone()` copies
// (core 2.9.4), on a real OS model.
//
// Run:
//   flutter test integration_test/builtin_ai_core_294_test.dart -d <device>
// and on the web:
//   flutter drive --driver=test_driver/integration_test.dart \
//     --target=integration_test/builtin_ai_core_294_test.dart -d chrome
//
// Needs the OS model on the device; otherwise every test is skipped.
// Nothing is in setUp (Rule 6b): each test calls ensureModel() first.

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_builtin_ai/flutter_edge_ai_builtin_ai.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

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

  Future<String> ask(InferenceChat chat, String text) async {
    await chat.addQueryChunk(Message(text: text, isUser: true));
    final reply = StringBuffer();
    await for (final part in chat.generateChatResponseAsync()) {
      if (part is TextResponse) reply.write(part.token);
    }
    return '$reply';
  }

  final windows = !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
  final snapshots =
      !kIsWeb &&
      const {
        TargetPlatform.android,
        TargetPlatform.iOS,
        TargetPlatform.macOS,
      }.contains(defaultTargetPlatform);

  test('a completed turn: the time to the first text, no end', () async {
    final m = await ensureModel();
    if (m == null) return markTestSkipped(unavailable!);
    final chat = await m.openChat();
    final clock = Stopwatch()..start();
    final reply = await ask(chat, 'Count from 1 to 30, separated by commas.');
    final took = clock.elapsed;
    debugPrint(
      '[core294] $took, ${chat.lastTurnMetrics}, context '
      '${await chat.contextTokens()}: $reply',
    );
    expect(chat.lastTurnEnd, isNull);
    final first = chat.lastTurnMetrics?.timeToFirstToken;
    if (windows) {
      expect(first, isNull);
    } else {
      expect(first, greaterThan(Duration.zero));
      expect(first, lessThan(took));
    }
    expect(await chat.contextTokens(), kIsWeb ? greaterThan(0) : isNull);
    await chat.close();
  });

  test('a stopped turn ends stopped, without metrics', () async {
    final m = await ensureModel();
    if (m == null) return markTestSkipped(unavailable!);
    final chat = await m.openChat();
    await chat.addQueryChunk(
      const Message(text: 'Write a long story about the sea.', isUser: true),
    );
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
    await chat.close();
  });

  test('a copy knows the conversation, and the two go on apart', () async {
    final m = await ensureModel();
    if (m == null) return markTestSkipped(unavailable!);
    final chat = await m.openChat(systemInstruction: 'Answer in one sentence.');
    await ask(chat, 'My cat is called Pixel. Remember it.');
    if (!snapshots) {
      await expectLater(chat.clone(), throwsUnsupportedError);
      return chat.close();
    }
    final copy = await chat.clone();
    final fromCopy = await ask(copy, 'What is my cat called?');
    debugPrint('[core294] copy: $fromCopy');
    expect(fromCopy, contains('Pixel'));

    await ask(copy, 'My dog is called Biscuit. Remember it.');
    final fromFirst = await ask(chat, 'What is my dog called?');
    debugPrint('[core294] first: $fromFirst');
    expect(fromFirst, isNot(contains('Biscuit')));
    expect(await ask(chat, 'What is my cat called?'), contains('Pixel'));
    await copy.close();
    await chat.close();
  });
}
