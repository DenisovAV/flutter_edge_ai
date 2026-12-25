// The Memory chat screen's logic: recall of earlier conversations through
// hybrid search over the real SQLite store (package:sqlite3, FTS5 and the
// vec0 loadable) with a fake embedder, and its saved transcripts.
//
//   flutter test test/memory_chat_test.dart

import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_edge_ai/engine_io.dart'
    show
        firstExistingPath,
        hostNativeDirName,
        hostNativeLibraryCandidates,
        hostNativeLibraryFileName;
import 'package:flutter_edge_ai/flutter_edge_ai.dart' show Message;
import 'package:flutter_edge_ai_example/memory_chat/memory_chat_recall.dart';
import 'package:flutter_edge_ai_example/memory_chat/memory_chat_transcripts.dart';
import 'package:flutter_edge_ai_rag/flutter_edge_ai_rag.dart';
import 'package:flutter_edge_ai_sqlite/flutter_edge_ai_sqlite.dart';
import 'package:flutter_test/flutter_test.dart';

/// The vec0 loadable the SQLite package's hook fetched (`flutter test` does
/// not bundle native assets), or null.
String? get _vec0 {
  final host = hostNativeDirName();
  final name = hostNativeLibraryFileName('vec0');
  return firstExistingPath(
    hostNativeLibraryCandidates(
      libFileName: name,
      envOverride: Platform.environment['VEC0_DYLIB'],
      cacheNamespace: 'sqlite_vec',
      relativePaths: host == null
          ? const []
          : [
              'packages/flutter_edge_ai_sqlite/native/sqlite_vec/prebuilt/'
                  '$host/$name',
            ],
    ),
  );
}

/// Words hashed into a unit vector: exchanges that share words are close,
/// which is all recall needs to be checked.
final class _WordEmbedder implements RagEmbedder {
  static const _dimension = 64;
  var documents = 0;
  var queries = 0;

  @override
  Future<EmbeddingProfile> resolveProfile() async =>
      EmbeddingProfile(id: 'memory-chat-test-words-v1', dimension: _dimension);

  @override
  Set<EmbeddingModality> get modalities => {EmbeddingModality.text};

  @override
  Future<List<double>> embedDocument(EmbeddingInput document) async {
    documents++;
    return _embed(document.text!);
  }

  @override
  Future<List<double>> embedQuery(
    EmbeddingInput query, {
    required EmbeddingModality documentModality,
  }) async {
    queries++;
    return _embed(query.text!);
  }

  static List<double> _embed(String text) {
    final vector = List<double>.filled(_dimension, 0);
    const stop = {'user', 'assistant', 'is', 'my', 'a', 'the', 'i', 'what'};
    for (final word in text.toLowerCase().split(RegExp(r"[^a-z]+"))) {
      if (word.isEmpty || stop.contains(word)) continue;
      // A word's hash, so the same word always lands in the same place.
      var hash = 17;
      for (final unit in word.codeUnits) {
        hash = (hash * 31 + unit) & 0x7fffffff;
      }
      vector[hash % _dimension] += 1;
    }
    final norm = math.sqrt(vector.fold<double>(0, (s, v) => s + v * v));
    // A text of stop words only still gets a valid unit vector.
    if (norm == 0) return [1, ...List.filled(_dimension - 1, 0)];
    return [for (final v in vector) v / norm];
  }
}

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
  final vec0 = _vec0;
  final skip = vec0 == null
      ? 'vec0 loadable not found in the hook cache; run `flutter test` once '
            'in packages/flutter_edge_ai_sqlite, or set VEC0_DYLIB'
      : null;

  group('recall over the SQLite store', () {
    late String path;
    late _WordEmbedder embedder;

    setUpAll(() {
      if (vec0 != null) {
        // ignore: invalid_use_of_visible_for_testing_member
        SqliteVectorStore.debugOverrideDylibPath = vec0;
      }
    });

    setUp(() {
      final dir = Directory.systemTemp.createTempSync('memory_chat');
      addTearDown(() => dir.deleteSync(recursive: true));
      path = '${dir.path}/memory_chat.db';
      embedder = _WordEmbedder();
    });

    Future<MemoryChatRecall> open() async {
      final index =
          await FlutterEdgeAiRag(
            providers: const [SqliteVectorStoreProvider()],
          ).open(
            spec: VectorStoreSpec(
              providerId: SqliteVectorStoreProvider.providerId,
              location: path,
              filterSchema: kMemoryChatFilterSchema,
              enableTextSearch: true,
            ),
            embedder: embedder,
          );
      addTearDown(index.dispose);
      return MemoryChatRecall(index);
    }

    Future<void> rememberTwoConversations(MemoryChatRecall memory) async {
      await memory.remember(
        conversationId: 'pets',
        turn: 0,
        user: 'My dog is called Biscuit.',
        reply: 'Biscuit is a lovely name for a dog.',
      );
      await memory.remember(
        conversationId: 'pets',
        turn: 1,
        user: 'I live in Pune.',
        reply: 'Pune is a nice city.',
      );
      await memory.remember(
        conversationId: 'hobbies',
        turn: 0,
        user: 'I am learning to play the guitar.',
        reply: 'Start with a few open chords.',
      );
      await memory.remember(
        conversationId: 'hobbies',
        turn: 1,
        user: 'My favourite food is dosa.',
        reply: 'Dosa with sambar is a classic.',
      );
    }

    test('a third conversation recalls the exchange it asks about, and '
        'never its own', () async {
      final memory = await open();
      await rememberTwoConversations(memory);
      // The current conversation asked the same question a turn ago, so it
      // is the best match of all: it must not come back, the model already
      // has it in its context.
      await memory.remember(
        conversationId: 'today',
        turn: 0,
        user: 'What is my dog called?',
        reply: 'You told me about your dog called Biscuit in another chat.',
      );

      final recalled = await memory.recall(
        'What is my dog called?',
        currentConversationId: 'today',
      );

      expect(recalled, isNotEmpty);
      expect((recalled.first.conversationId, recalled.first.turn), ('pets', 0));
      expect(recalled.first.text, contains('Biscuit'));
      expect(recalled.first.vectorRank, 1);
      expect(recalled.first.textRank, 1);
      expect(recalled.map((r) => r.conversationId), isNot(contains('today')));
      expect(recalled.length, lessThanOrEqualTo(3));
    });

    test('the memory survives reopening the store', () async {
      await rememberTwoConversations(await open());
      final reopened = await open();
      final recalled = await reopened.recall(
        'Which city do I live in?',
        currentConversationId: 'new',
      );
      expect((recalled.first.conversationId, recalled.first.turn), ('pets', 1));
    });

    test('remembering a turn again replaces it', () async {
      final memory = await open();
      await memory.remember(
        conversationId: 'pets',
        turn: 0,
        user: 'My dog is called Biscuit.',
        reply: 'Nice.',
      );
      await memory.remember(
        conversationId: 'pets',
        turn: 0,
        user: 'My dog is called Pepper.',
        reply: 'Nice.',
      );
      final recalled = await memory.recall(
        'dog called',
        currentConversationId: 'new',
      );
      expect(recalled.single.text, contains('Pepper'));
      expect((await memory.index.stats()).documentCount, 1);
    });

    test('forgetting a conversation deletes its exchanges', () async {
      final memory = await open();
      await rememberTwoConversations(memory);
      expect(await memory.forget('pets'), 2);
      final recalled = await memory.recall(
        'What is my dog called?',
        currentConversationId: 'new',
      );
      expect(recalled.map((r) => r.conversationId), everyElement('hobbies'));
    });

    test('an empty message recalls nothing and embeds nothing', () async {
      final memory = await open();
      await rememberTwoConversations(memory);
      final queries = embedder.queries;
      expect(await memory.recall('  ', currentConversationId: 'new'), isEmpty);
      expect(embedder.queries, queries);
    });
  }, skip: skip);

  group('the prompt', () {
    test('puts the recalled exchanges before the message, one per line', () {
      final prompt = promptWithRecall('What is my dog called?', const [
        RecalledExchange(
          conversationId: 'pets',
          turn: 0,
          text: 'User: My dog is called Biscuit.\nAssistant: Nice.',
          score: 0.03,
        ),
      ]);
      expect(
        prompt,
        'From earlier conversations (use them only if they help):\n'
        '- User: My dog is called Biscuit. Assistant: Nice.\n\n'
        'What is my dog called?',
      );
    });

    test('is the message alone when nothing was recalled', () {
      expect(promptWithRecall('Hello', const []), 'Hello');
    });
  });

  group('saved transcripts', () {
    final messages = [
      const Message(text: 'My dog is called Biscuit.', isUser: true),
      const Message(text: 'Biscuit is a lovely name.'),
      const Message(text: 'And my cat?', isUser: true),
      const Message(text: 'You have not told me about a cat.'),
    ];

    test(
      'round-trip through the codec, the newest conversation first',
      () async {
        final transcripts = MemoryChatTranscripts(_MemoryStore());
        await transcripts.save(
          id: 'pets',
          messages: messages,
          now: DateTime.utc(2026, 12, 1),
        );
        await transcripts.save(
          id: 'hobbies',
          messages: [const Message(text: 'Guitar tips?', isUser: true)],
          now: DateTime.utc(2026, 12, 2),
        );

        expect((await transcripts.list()).map((c) => c.id), [
          'hobbies',
          'pets',
        ]);
        final pets = (await transcripts.list()).last;
        expect(pets.title, 'My dog is called Biscuit.');
        expect(pets.messageCount, 4);
        expect(await transcripts.load('pets'), messages);
      },
    );

    test('saving again replaces the transcript and moves it first', () async {
      final transcripts = MemoryChatTranscripts(_MemoryStore());
      await transcripts.save(
        id: 'pets',
        messages: messages.take(2).toList(),
        now: DateTime.utc(2026, 12, 1),
      );
      await transcripts.save(
        id: 'hobbies',
        messages: [const Message(text: 'Guitar tips?', isUser: true)],
        now: DateTime.utc(2026, 12, 2),
      );
      await transcripts.save(
        id: 'pets',
        messages: messages,
        now: DateTime.utc(2026, 12, 3),
      );
      final list = await transcripts.list();
      expect(list.map((c) => c.id), ['pets', 'hobbies']);
      expect(list.first.messageCount, 4);
      expect(await transcripts.load('pets'), messages);
    });

    test('delete removes the transcript and its entry', () async {
      final store = _MemoryStore();
      final transcripts = MemoryChatTranscripts(store);
      await transcripts.save(id: 'pets', messages: messages);
      await transcripts.delete('pets');
      expect(await transcripts.list(), isEmpty);
      expect(store.values.keys, hasLength(1), reason: 'only the empty list');
      await expectLater(transcripts.load('pets'), throwsFormatException);
    });

    test(
      'a corrupt transcript is an error, not an empty conversation',
      () async {
        final store = _MemoryStore();
        final transcripts = MemoryChatTranscripts(store);
        await transcripts.save(id: 'pets', messages: messages);
        final key = store.values.keys.firstWhere((k) => k.endsWith('pets'));
        store.values[key] = '{"format": "something else"}';
        await expectLater(transcripts.load('pets'), throwsFormatException);
      },
    );

    test('a title is the first user line, cut to 60 characters', () {
      expect(
        MemoryChatTranscripts.titleOf([
          const Message(text: 'Hi.'),
          Message(text: '${'a' * 80}\nsecond line', isUser: true),
        ]),
        '${'a' * 57}...',
      );
      expect(MemoryChatTranscripts.titleOf(const []), 'Untitled conversation');
    });
  });
}
