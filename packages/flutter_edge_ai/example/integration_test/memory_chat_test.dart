// The Memory chat screen's controller over real models: a .litertlm language
// model, EmbeddingGemma 2 as the active embedder and the SQLite store with
// text search. Two conversations are told facts, a third asks about the
// first; recall must bring back that exchange and never one of the third's
// own, and the model must answer from it. Then the first conversation is
// reopened from its saved transcript and continued.
//
//   flutter test integration_test/memory_chat_test.dart -d linux \
//     --dart-define=MEMORY_CHAT_LLM=/path/Qwen3.5-2B_int8.litertlm \
//     --dart-define=MEMORY_CHAT_LLM_TYPE=qwen35 \
//     --dart-define=EG2_MODEL_FILE=/path/embeddinggemma-2-text-270m.litertlm
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_example/memory_chat/memory_chat_controller.dart';
import 'package:flutter_edge_ai_example/memory_chat/memory_chat_recall.dart';
import 'package:flutter_edge_ai_example/memory_chat/memory_chat_transcripts.dart';
import 'package:flutter_edge_ai_example/models/embedding_model.dart' as catalog;
import 'package:flutter_edge_ai_rag/flutter_edge_ai_rag.dart';
import 'package:flutter_edge_ai_sqlite/flutter_edge_ai_sqlite.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

import 'inference_test_helpers.dart' show registerTestEngines;

const _llmPath = String.fromEnvironment('MEMORY_CHAT_LLM');
const _llmType = String.fromEnvironment(
  'MEMORY_CHAT_LLM_TYPE',
  defaultValue: 'gemma4',
);
const _backend = String.fromEnvironment(
  'MEMORY_CHAT_BACKEND',
  defaultValue: 'cpu',
);
const _eg2File = String.fromEnvironment('EG2_MODEL_FILE');
const _eg2 = catalog.EmbeddingModel.embeddingGemma2Text270m;

final class _MemoryStore implements MemoryChatKeyValueStore {
  final values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a new conversation recalls an earlier one and answers from '
      'it; a saved one reopens', (_) async {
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
    await FlutterEdgeAi.installEmbedder()
        .modelFromFile(_eg2File, filename: _eg2.filename)
        .install();
    await FlutterEdgeAi.installModel(
      modelType: ModelType.values.byName(_llmType),
      fileType: ModelFileType.litertlm,
    ).fromFile(_llmPath).install();

    final dir = await getTemporaryDirectory();
    final location =
        '${dir.path}/memory_chat_${DateTime.now().microsecondsSinceEpoch}.db';
    addTearDown(() async {
      for (final suffix in ['', '-wal', '-shm']) {
        final file = File('$location$suffix');
        if (await file.exists()) await file.delete();
      }
    });
    final index =
        await FlutterEdgeAiRag(
          providers: const [SqliteVectorStoreProvider()],
        ).open(
          spec: VectorStoreSpec(
            providerId: SqliteVectorStoreProvider.providerId,
            location: location,
            filterSchema: kMemoryChatFilterSchema,
            enableTextSearch: true,
          ),
          embedder: FlutterEdgeAiActiveEmbedder(profileId: _eg2.ragProfileId),
        );
    addTearDown(index.dispose);

    final model = await FlutterEdgeAi.getActiveModel(
      maxTokens: 2048,
      preferredBackend: PreferredBackend.values.byName(_backend),
    );
    final chat = await model.openChat(
      temperature: 0,
      topK: 1,
      modelType: ModelType.values.byName(_llmType),
      maxOutputTokens: 96,
      systemInstruction:
          'You are a helpful assistant. Answer in one short sentence. A '
          'message may start with notes from earlier conversations with the '
          'same user; use them when they answer the question.',
    );
    addTearDown(chat.close);

    final ids = ['pets', 'hobbies', 'today'].iterator;
    final transcripts = MemoryChatTranscripts(_MemoryStore());
    final controller = MemoryChatController(
      chat: chat,
      memory: MemoryChatRecall(index),
      transcripts: transcripts,
      newConversationId: () => (ids..moveNext()).current,
    );

    Future<MemoryChatTurn> say(String text) async {
      final watch = Stopwatch()..start();
      final turn = await controller.send(text);
      debugPrint(
        '[memory_chat] ${controller.conversationId} '
        '(${watch.elapsedMilliseconds} ms) user: ${turn.user}\n'
        '  recalled: ${[for (final r in turn.recalled) '${r.conversationId}#${r.turn} v${r.vectorRank} t${r.textRank}']}\n'
        '  reply: ${turn.reply}',
      );
      return turn;
    }

    expect(controller.conversationId, 'pets');
    await say('My dog is called Biscuit.');
    await say('I live in Pune.');
    await controller.newConversation();
    expect(controller.conversationId, 'hobbies');
    await say('I am learning to play the guitar.');
    await controller.newConversation();
    expect(controller.conversationId, 'today');
    await say('Dogs are great pets, are they not?');

    final asked = await say('What is the name of my dog?');
    expect(asked.recalled, isNotEmpty);
    expect(
      (asked.recalled.first.conversationId, asked.recalled.first.turn),
      ('pets', 0),
    );
    expect(
      asked.recalled.map((r) => r.conversationId),
      isNot(contains('today')),
    );
    expect(asked.reply.toLowerCase(), contains('biscuit'));

    // Reopen the first conversation from its transcript and continue it.
    final saved = await transcripts.list();
    expect(saved.map((c) => c.id).toSet(), {'pets', 'hobbies', 'today'});
    await controller.open('pets');
    expect(controller.turns, hasLength(2));
    expect(chat.fullHistory, hasLength(4));
    final city = await say('Which city did I say I live in?');
    // Its own exchanges are in the replayed context, not recalled.
    expect(city.recalled.map((r) => r.conversationId), isNot(contains('pets')));
    expect(city.reply.toLowerCase(), contains('pune'));
    expect((await transcripts.load('pets')), hasLength(6));
  }, timeout: const Timeout(Duration(minutes: 15)));
}
