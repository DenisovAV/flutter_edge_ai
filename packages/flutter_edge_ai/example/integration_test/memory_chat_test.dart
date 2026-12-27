// The Memory chat screen's wiring over real models: openMemoryChat (the
// app's SQLite location for the active embedding space, its preferences,
// its embedder and chat settings) with a .litertlm language model and
// EmbeddingGemma 2 270M. Two conversations are told facts, a third asks
// about the first; recall must bring back that exchange and never one of the
// third's own, and the model must answer from it. Then the first
// conversation is reopened from its saved transcript and continued, and
// deleting it forgets it.
//
//   flutter test integration_test/memory_chat_test.dart -d linux \
//     --dart-define=MEMORY_CHAT_LLM=/path/Qwen3.5-2B_int8.litertlm \
//     --dart-define=MEMORY_CHAT_LLM_TYPE=qwen35 \
//     --dart-define=MEMORY_CHAT_LLM_BACKEND=cpu \
//     --dart-define=EG2_MODEL_FILE=/path/embeddinggemma-2-text-270m.litertlm
//
// On Android push both files to /data/local/tmp/flutter_gemma_test/ and pass
// those paths with `-d <device id>`. On macOS the paths must be inside the
// app's sandbox container (~/Library/Containers/<bundle id>/Data/...); on
// iOS copy the files into the app's container first.
//
// It writes the app's own Memory chat preferences and database, and clears
// both before and after.
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_example/constants/app_keys.dart';
import 'package:flutter_edge_ai_example/memory_chat/memory_chat_app.dart';
import 'package:flutter_edge_ai_example/memory_chat/memory_chat_controller.dart';
import 'package:flutter_edge_ai_example/models/embedding_model.dart' as catalog;
import 'package:flutter_edge_ai_example/rag_demo/rag_storage_location.dart';
import 'package:flutter_edge_ai_example/services/embedding_catalog_provenance.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'inference_test_helpers.dart' show registerTestEngines;

const _llmPath = String.fromEnvironment('MEMORY_CHAT_LLM');
const _llmType = String.fromEnvironment(
  'MEMORY_CHAT_LLM_TYPE',
  defaultValue: 'gemma4',
);
const _eg2File = String.fromEnvironment('EG2_MODEL_FILE');
const _eg2 = catalog.EmbeddingModel.embeddingGemma2Text270m;

/// Removes the screen's saved conversations and its database.
Future<void> _clearMemoryChat() async {
  final prefs = await SharedPreferences.getInstance();
  for (final key in prefs.getKeys().toList()) {
    if (key.startsWith(AppKeys.memoryChatConversations) ||
        key.startsWith(AppKeys.memoryChatTranscriptPrefix)) {
      await prefs.remove(key);
    }
  }
  final location = await resolveRagStorageLocation(
    'memory_chat_${_eg2.ragProfileId}.db',
  );
  for (final suffix in ['', '-wal', '-shm']) {
    final file = File('$location$suffix');
    if (await file.exists()) await file.delete();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a new conversation recalls an earlier one and answers from '
      'it; a saved one reopens; a deleted one is forgotten', (_) async {
    // In the body, not in setUp: a failed install must fail the test.
    expect(
      _llmPath,
      isNotEmpty,
      reason: 'pass --dart-define=MEMORY_CHAT_LLM=<.litertlm>',
    );
    expect(
      _eg2File,
      isNotEmpty,
      reason: 'pass --dart-define=EG2_MODEL_FILE=<EG2 270m>',
    );
    await registerTestEngines();
    // A local copy is accepted only with the pinned bytes, and then recorded
    // as the catalog entry, as an install from the list would be, so the
    // app names its embedding space.
    final digest = await sha256.bind(File(_eg2File).openRead()).first;
    expect(
      '$digest',
      _eg2.sha256,
      reason: '$_eg2File is not the pinned ${_eg2.filename}',
    );
    await FlutterEdgeAi.installEmbedder()
        .modelFromFile(_eg2File, filename: _eg2.filename)
        .install();
    await persistVerifiedEmbeddingCatalogSelection(
      _eg2,
      spec: EmbeddingModelSpec(
        name: _eg2.filename,
        modelSource: ModelSource.network(_eg2.url),
        modelFilename: _eg2.filename,
      ),
    );
    await FlutterEdgeAi.installModel(
      modelType: ModelType.values.byName(_llmType),
      fileType: ModelFileType.litertlm,
    ).fromFile(_llmPath).install();

    await _clearMemoryChat();
    addTearDown(_clearMemoryChat);

    final controller = await openMemoryChat();
    var closed = false;
    addTearDown(() async {
      if (!closed) await closeMemoryChat(controller);
      // The active model the screen left loaded.
      await FlutterEdgeAiPlugin.instance.initializedModel?.close();
    });
    expect(
      controller.memory.index.embeddingProfile.id,
      _eg2.ragProfileId,
      reason: 'the app wiring must bind the active embedding space',
    );

    Future<MemoryChatTurn> say(String text) async {
      final watch = Stopwatch()..start();
      final turn = await controller.send(text);
      debugPrint(
        '[memory_chat] ${controller.conversationId} '
        '(${watch.elapsedMilliseconds} ms) user: ${turn.user}\n'
        '  recalled: ${[for (final r in turn.recalled) '${r.conversationId}#${r.turn} v${r.vectorRank} t${r.textRank} cos ${r.vectorSimilarity?.toStringAsFixed(3)}']}\n'
        '  reply: ${turn.reply}',
      );
      return turn;
    }

    final pets = controller.conversationId;
    await say('My dog is called Biscuit.');
    await say('I live in Pune.');
    await controller.newConversation();
    final hobbies = controller.conversationId;
    expect(hobbies, isNot(pets));
    await say('I am learning to play the guitar.');
    await controller.newConversation();
    final today = controller.conversationId;
    await say('Dogs are great pets, are they not?');

    final asked = await say('What is the name of my dog?');
    expect(asked.recalled, isNotEmpty);
    expect(
      (asked.recalled.first.conversationId, asked.recalled.first.turn),
      (pets, 0),
    );
    expect(asked.recalled.map((r) => r.conversationId), isNot(contains(today)));
    expect(asked.reply.toLowerCase(), contains('biscuit'));

    // Saved through the app's preferences store.
    final saved = await controller.transcripts.list();
    expect(saved.map((c) => c.id).toSet(), {pets, hobbies, today});

    // Reopen the first conversation from its transcript and continue it.
    await controller.open(pets);
    expect(controller.conversationId, pets);
    expect(controller.turns, hasLength(2));
    final city = await say('Which city did I say I live in?');
    // Its own exchanges are in the replayed context, not recalled.
    expect(city.recalled.map((r) => r.conversationId), isNot(contains(pets)));
    expect(city.reply.toLowerCase(), contains('pune'));
    expect(await controller.transcripts.load(pets), hasLength(6));

    // Delete and forget: the dog is no longer recalled anywhere.
    await controller.delete(pets);
    expect(controller.conversationId, isNot(pets));
    expect(
      (await controller.transcripts.list()).map((c) => c.id),
      isNot(contains(pets)),
    );
    final after = await controller.memory.recall(
      'What is the name of my dog?',
      currentConversationId: controller.conversationId,
    );
    expect(after.map((r) => r.conversationId), isNot(contains(pets)));

    // The store survives a close and reopen (the web flushes on each write).
    await closeMemoryChat(controller);
    closed = true;
    final reopened = await openMemoryChat();
    addTearDown(() => closeMemoryChat(reopened));
    final again = await reopened.memory.recall(
      'guitar',
      currentConversationId: reopened.conversationId,
    );
    expect(again.first.conversationId, hobbies);
  }, timeout: const Timeout(Duration(minutes: 15)));
}
