// The Memory chat screen's logic: recall of earlier conversations through
// hybrid search over the real SQLite store (package:sqlite3, FTS5 and the
// vec0 loadable) with a fake embedder, the controller over a fake chat, the
// saved transcripts, and the screen's setup error.
//
//   flutter test test/memory_chat_test.dart

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_edge_ai/engine_io.dart'
    show
        firstExistingPath,
        hostNativeDirName,
        hostNativeLibraryCandidates,
        hostNativeLibraryFileName;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart'
    show Message, MessageTranscriptCodec, ModelResponse, TextResponse;
import 'package:flutter_edge_ai_example/memory_chat/memory_chat_app.dart'
    show MemoryChatMissing, MemoryChatSetupException;
import 'package:flutter_edge_ai_example/memory_chat/memory_chat_controller.dart';
import 'package:flutter_edge_ai_example/memory_chat/memory_chat_recall.dart';
import 'package:flutter_edge_ai_example/memory_chat/memory_chat_transcripts.dart';
import 'package:flutter_edge_ai_example/memory_chat_screen.dart';
import 'package:flutter_edge_ai_rag/flutter_edge_ai_rag.dart';
import 'package:flutter_edge_ai_sqlite/flutter_edge_ai_sqlite.dart';
import 'package:flutter_test/flutter_test.dart';

/// Where the vec0 loadable is looked for (`flutter test` does not bundle
/// native assets): \$VEC0_DYLIB, a local prebuilt, the hook's cache.
List<String> get _vec0Candidates {
  final host = hostNativeDirName();
  final name = hostNativeLibraryFileName('vec0');
  return hostNativeLibraryCandidates(
    libFileName: name,
    envOverride: Platform.environment['VEC0_DYLIB'],
    cacheNamespace: 'sqlite_vec',
    relativePaths: host == null
        ? const []
        : [
            'packages/flutter_edge_ai_sqlite/native/sqlite_vec/prebuilt/'
                '$host/$name',
          ],
  );
}

/// Words hashed into a unit vector: exchanges that share words are close,
/// which is all recall needs to be checked.
final class _WordEmbedder implements RagEmbedder {
  static const _dimension = 64;
  var documents = 0;
  var queries = 0;

  /// Makes the next document embeddings fail, as a closed embedder does.
  Object? failDocuments;

  /// When set, a query embedding waits for it.
  Completer<void>? queryHold;

  @override
  Future<EmbeddingProfile> resolveProfile() async =>
      EmbeddingProfile(id: 'memory-chat-test-words-v1', dimension: _dimension);

  @override
  Set<EmbeddingModality> get modalities => {EmbeddingModality.text};

  @override
  Future<List<double>> embedDocument(EmbeddingInput document) async {
    if (failDocuments case final error?) throw error;
    documents++;
    return _embed(document.text!);
  }

  @override
  Future<List<double>> embedQuery(
    EmbeddingInput query, {
    required EmbeddingModality documentModality,
  }) async {
    await queryHold?.future;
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

/// A chat that answers with [replies] in order, or throws [failWith], and
/// records what the controller did to it.
final class _FakeChat implements MemoryChatModel {
  final replies = <String>[];
  Object? failWith;
  Object? failReplayWith;

  /// When set, the reply waits for it, then fails with [failWith].
  Completer<void>? hold;

  /// When set, the reply streams its first word, waits for it, then ends
  /// normally (an engine that reports no turn end, closed meanwhile).
  Completer<void>? pauseAfterFirstWord;

  /// When set, a replay waits for it.
  Completer<void>? replayHold;
  final queries = <String>[];

  /// Each clearHistory call's replay (null for none).
  final replays = <List<Message>?>[];
  var closed = false;

  @override
  Future<void> addQuery(Message message) async {
    expect(message.isUser, isTrue);
    queries.add(message.text);
  }

  @override
  Stream<ModelResponse> generateChatResponseAsync() async* {
    if (hold case final hold?) await hold.future;
    if (failWith case final error?) throw error;
    for (final (i, word) in replies.removeAt(0).split(' ').indexed) {
      yield TextResponse('$word ');
      if (i == 0) await pauseAfterFirstWord?.future;
    }
  }

  @override
  Future<void> clearHistory({List<Message>? replayHistory}) async {
    // Every call, also one that throws, so a count says what was tried.
    replays.add(replayHistory);
    // As core's since #1088: a closed chat throws and opens no session.
    if (closed) throw StateError('The chat is closed.');
    if (replayHistory != null) await replayHold?.future;
    if (closed) {
      throw StateError(
        'The chat was closed while clearHistory replayed its history.',
      );
    }
    if (failReplayWith case final error? when replayHistory != null) {
      throw error;
    }
  }

  @override
  Future<void> close() async => closed = true;
}

final class _FailingStore implements MemoryChatKeyValueStore {
  @override
  Future<String?> read(String key) async => null;

  @override
  Future<void> write(String key, String value) async =>
      throw StateError('disk full');

  @override
  Future<void> delete(String key) async => throw StateError('disk full');
}

final class _MemoryStore implements MemoryChatKeyValueStore {
  final values = <String, String>{};

  /// When set, a read waits for it.
  Completer<void>? readHold;

  @override
  Future<String?> read(String key) async {
    await readHold?.future;
    return values[key];
  }

  /// When set, the next write throws it.
  Object? failNextWrite;

  @override
  Future<void> write(String key, String value) async {
    if (failNextWrite case final error?) {
      failNextWrite = null;
      throw error;
    }
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async => values.remove(key);
}

void main() {
  final vec0 = firstExistingPath(_vec0Candidates);
  final missing =
      'vec0 loadable not found. Looked in: ${_vec0Candidates.join(', ')} '
      '(cwd: ${Directory.current.path}). Run `flutter test` once in '
      'packages/flutter_edge_ai_sqlite, or set VEC0_DYLIB.';
  // On CI a missing library is a failure: a skipped group reads as green.
  final onCi = Platform.environment.containsKey('CI');
  final skip = vec0 == null && !onCi ? missing : null;

  test('the vec0 loadable is found (required on CI)', () {
    expect(vec0, isNotNull, reason: missing);
  }, skip: onCi ? null : skip);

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
    test('a hit whose metadata is not an exchange is an error, not a '
        'smaller recall', () async {
      final memory = await open();
      await rememberTwoConversations(memory);
      await memory.index.add(
        id: 'foreign',
        document: EmbeddingInput(text: 'My dog is called Rex.'),
        content: 'My dog is called Rex.',
        metadata: jsonEncode({'conversation': 'pets'}),
      );
      await expectLater(
        memory.recall('dog called', currentConversationId: 'new'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('foreign'),
          ),
        ),
      );
    });

    test('a limit below 1 is refused', () async {
      final memory = await open();
      await expectLater(
        memory.recall('dog', currentConversationId: 'new', limit: 0),
        throwsArgumentError,
      );
    });

    group('the controller', () {
      late _FakeChat chat;
      late _MemoryStore store;
      late MemoryChatTranscripts transcripts;
      late MemoryChatRecall memory;
      late MemoryChatController controller;

      setUp(() async {
        chat = _FakeChat();
        store = _MemoryStore();
        transcripts = MemoryChatTranscripts(store, profileId: 'words');
        memory = await open();
        final ids = ['pets', 'hobbies', 'today', 'later'].iterator;
        controller = MemoryChatController(
          chat: chat,
          memory: memory,
          transcripts: transcripts,
          newConversationId: () => (ids..moveNext()).current,
        );
      });

      Future<void> tell() async {
        chat.replies.addAll([
          'Biscuit is a lovely name.',
          'Pune is a nice city.',
          'Start with open chords.',
        ]);
        await controller.send('My dog is called Biscuit.');
        await controller.send('I live in Pune.');
        await controller.newConversation();
        await controller.send('I am learning to play the guitar.');
        await controller.newConversation();
      }

      test('a turn recalls the other conversations, saves what the user '
          'saw and remembers it under its number', () async {
        await tell();
        chat.replies.add('Your dog is Biscuit.');
        final recalled = <RecalledExchange>[];
        final turn = await controller.send(
          'What is my dog called?',
          onRecalled: recalled.addAll,
        );

        expect(controller.conversationId, 'today');
        expect(turn.recalled, recalled);
        expect(
          (recalled.first.conversationId, recalled.first.turn),
          ('pets', 0),
        );
        // The model got the block; the transcript holds the plain text.
        expect(chat.queries.last, startsWith('From earlier conversations'));
        expect(chat.queries.last, endsWith('What is my dog called?'));
        expect(await transcripts.load('today'), [
          const Message(text: 'What is my dog called?', isUser: true),
          const Message(text: 'Your dog is Biscuit.'),
        ]);
        expect(
          (await memory.index.stats()).documentCount,
          4,
          reason: 'pets#0, pets#1, hobbies#0, today#0',
        );
      });

      test('a failed reply keeps nothing and puts the chat back to the '
          'transcript', () async {
        chat.replies.add('Biscuit is a lovely name.');
        await controller.send('My dog is called Biscuit.');
        chat.failWith = StateError('engine failed');

        await expectLater(
          controller.send('I live in Pune.'),
          throwsA(isA<StateError>()),
        );

        expect(controller.turns, hasLength(1));
        expect(chat.replays.last, controller.transcript);
        expect(await transcripts.load('pets'), hasLength(2));
        expect((await memory.index.stats()).documentCount, 1);
      });

      test('an empty reply is a failure, not a remembered turn', () async {
        chat.replies.add('   ');
        await expectLater(
          controller.send('Hello?'),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('empty reply'),
            ),
          ),
        );
        expect(controller.turns, isEmpty);
        expect(chat.replays.single, isEmpty);
        expect(await transcripts.list(), isEmpty);
        expect((await memory.index.stats()).documentCount, 0);
      });

      test('a failed restore is reported with the failure, and leaves a new, '
          'empty conversation as core does', () async {
        chat.replies.add('Biscuit is a lovely name.');
        await controller.send('My dog is called Biscuit.');
        chat
          ..failWith = StateError('engine failed')
          ..failReplayWith = StateError('out of memory');
        await expectLater(
          controller.send('Hello?'),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(contains('engine failed'), contains('out of memory')),
            ),
          ),
        );
        expect(controller.turns, isEmpty);
        expect(controller.conversationId, 'hobbies');
      });

      test('a reply that just ends because the chat was closed is not a '
          'turn', () async {
        chat
          ..replies.add('Biscuit is a lovely name.')
          ..pauseAfterFirstWord = Completer<void>();
        final turn = controller.send('My dog is called Biscuit.');
        await pumpEventQueue();
        await controller.close();
        chat.pauseAfterFirstWord!.complete();
        await expectLater(turn, throwsStateError);
        expect(controller.turns, isEmpty);
        expect(store.values, isEmpty);
        expect((await memory.index.stats()).documentCount, 0);
      });

      test('closing during a reopen\'s replay fails the reopen and leaves '
          'no conversation on screen', () async {
        await tell();
        await controller.open('hobbies');
        expect(controller.turns, hasLength(1));
        chat.replayHold = Completer<void>();
        final opening = controller.open('pets');
        await pumpEventQueue();
        await controller.close();
        expect(chat.closed, isTrue, reason: 'close does not wait');
        chat.replayHold!.complete();
        await expectLater(
          opening,
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'The chat was closed while clearHistory replayed its history.',
            ),
          ),
        );
        expect(controller.turns, isEmpty);
        expect(controller.conversationId, isNot('pets'));
        await expectLater(controller.newConversation(), throwsStateError);
      });

      test('closing during a turn fails it without replaying into the '
          'closed chat', () async {
        chat
          ..hold = Completer<void>()
          ..failWith = StateError('The chat was closed during the turn.');
        final turn = controller.send('Hello?');
        await pumpEventQueue();
        await controller.close();
        chat.hold!.complete();
        await expectLater(
          turn,
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'The chat was closed during the turn.',
            ),
          ),
        );
        expect(chat.replays, isEmpty);
        expect(controller.isClosed, isTrue);
        await expectLater(
          controller.send('Again?'),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'The memory chat is closed.',
            ),
          ),
        );
      });

      test('a turn that is not saved stays, and says so', () async {
        chat.replies.add('Biscuit is a lovely name.');
        final failing = MemoryChatController(
          chat: chat,
          memory: memory,
          transcripts: MemoryChatTranscripts(
            _FailingStore(),
            profileId: 'words',
          ),
          newConversationId: () => 'pets',
        );
        await expectLater(
          failing.send('My dog is called Biscuit.'),
          throwsA(
            isA<MemoryChatTurnNotKeptException>().having(
              (e) => e.what,
              'what',
              'saved, so not remembered yet',
            ),
          ),
        );
        expect(failing.turns, hasLength(1));
        expect(chat.replays, isEmpty);
        // Not remembered: no list shows it, so nothing could forget it.
        expect((await memory.index.stats()).documentCount, 0);
      });

      test('each turn is embedded once', () async {
        final before = embedder.documents;
        await tell();
        expect(embedder.documents - before, 3);
      });

      test('a turn whose save failed is remembered by the next save', () async {
        chat.replies.addAll(['Biscuit is a lovely name.', 'Pune is nice.']);
        store.failNextWrite = StateError('disk full');
        await expectLater(
          controller.send('My dog is called Biscuit.'),
          throwsA(isA<MemoryChatTurnNotKeptException>()),
        );
        expect((await memory.index.stats()).documentCount, 0);

        await controller.send('I live in Pune.');
        expect(await transcripts.load('pets'), hasLength(4));
        expect((await memory.index.stats()).documentCount, 2);
        final hits = await memory.recall(
          'What is my dog called?',
          currentConversationId: 'other',
        );
        expect((hits.first.conversationId, hits.first.turn), ('pets', 0));
      });

      test(
        'a turn that is saved but not remembered stays, and says so',
        () async {
          embedder.failDocuments = StateError('embedder closed');
          chat.replies.add('Biscuit is a lovely name.');

          await expectLater(
            controller.send('My dog is called Biscuit.'),
            throwsA(
              isA<MemoryChatTurnNotKeptException>().having(
                (e) => e.what,
                'what',
                'remembered',
              ),
            ),
          );

          expect(controller.turns, hasLength(1));
          expect(await transcripts.load('pets'), hasLength(2));
          expect(chat.replays, isEmpty, reason: 'the chat keeps the turn');
          // The next save remembers both, each under its own number.
          embedder.failDocuments = null;
          chat.replies.add('Pune is a nice city.');
          await controller.send('I live in Pune.');
          expect((await memory.index.stats()).documentCount, 2);
          final hits = await memory.recall(
            'Pune',
            currentConversationId: 'new',
          );
          expect((hits.first.conversationId, hits.first.turn), ('pets', 1));
          final dog = await memory.recall(
            'What is my dog called?',
            currentConversationId: 'new',
          );
          expect((dog.first.conversationId, dog.first.turn), ('pets', 0));
        },
      );

      test(
        'reopening replays the transcript and continues its numbering',
        () async {
          await tell();
          await controller.open('pets');

          expect(controller.conversationId, 'pets');
          expect(controller.turns.map((t) => t.user), [
            'My dog is called Biscuit.',
            'I live in Pune.',
          ]);
          expect(chat.replays.last, await transcripts.load('pets'));
          chat.replies.add('You live in Pune.');
          await controller.send('Where do I live?');
          expect(await transcripts.load('pets'), hasLength(6));
          final hits = await memory.recall(
            'Where do I live',
            currentConversationId: 'other',
          );
          expect(
            hits.map((h) => (h.conversationId, h.turn)),
            contains(('pets', 2)),
          );
        },
      );

      test(
        'a reopened conversation recalls none of its own exchanges',
        () async {
          await tell();
          // Its own exchange is the best match of all.
          final best = await memory.recall(
            'What is my dog called?',
            currentConversationId: 'other',
          );
          expect((best.first.conversationId, best.first.turn), ('pets', 0));
          await controller.open('pets');
          chat.replies.add('Your dog is Biscuit.');
          final turn = await controller.send('What is my dog called?');
          expect(turn.recalled, isNotEmpty);
          expect(
            turn.recalled.map((r) => r.conversationId),
            everyElement(isNot('pets')),
          );
        },
      );

      test('closing while a saved conversation loads never replays into the '
          'closed chat', () async {
        await tell();
        final replays = chat.replays.length;
        store.readHold = Completer<void>();
        final opening = controller.open('pets');
        await pumpEventQueue();
        await controller.close();
        store.readHold!.complete();
        await expectLater(
          opening,
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'The memory chat is closed.',
            ),
          ),
        );
        expect(chat.replays, hasLength(replays));
      });

      test('closing during recall never sends the turn to the closed '
          'chat', () async {
        await tell();
        final queries = chat.queries.length;
        embedder.queryHold = Completer<void>();
        final turn = controller.send('What is my dog called?');
        await pumpEventQueue();
        await controller.close();
        embedder.queryHold!.complete();
        await expectLater(
          turn,
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'The memory chat is closed.',
            ),
          ),
        );
        expect(chat.queries, hasLength(queries));
        await expectLater(controller.delete('pets'), throwsStateError);
        expect((await transcripts.list()).map((c) => c.id), contains('pets'));
      });

      test('a reopened conversation\'s next save remembers the turns an '
          'earlier session did not', () async {
        await tell();
        // As if the session that saved them could not remember them.
        await memory.forget('pets');
        await controller.open('pets');
        chat.replies.add('Yes, Biscuit.');
        await controller.send('Is my dog still called Biscuit?');
        // pets 0-2 and hobbies 0.
        expect((await memory.index.stats()).documentCount, 4);
        final hits = await memory.recall(
          'What is my dog called?',
          currentConversationId: 'other',
        );
        expect(
          {
            for (final h in hits)
              if (h.conversationId == 'pets') h.turn,
          },
          {0, 1, 2},
        );
      });

      test('closing during the restore of a failed turn reports the turn\'s '
          'own error', () async {
        chat
          ..failWith = StateError('engine failed')
          ..replayHold = Completer<void>();
        final turn = controller.send('Hello?');
        await pumpEventQueue();
        expect(chat.replays, hasLength(1), reason: 'the restore runs');
        await controller.close();
        chat.replayHold!.complete();
        await expectLater(
          turn,
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'engine failed',
            ),
          ),
        );
      });

      test('a turn finished as the chat closes is saved and not '
          'remembered', () async {
        chat.replies.add('Biscuit is a lovely name.');
        store.readHold = Completer<void>();
        final turn = controller.send('My dog is called Biscuit.');
        await pumpEventQueue();
        await controller.close();
        store.readHold!.complete();
        expect((await turn).reply, 'Biscuit is a lovely name.');
        expect(await transcripts.load('pets'), hasLength(2));
        expect((await memory.index.stats()).documentCount, 0);
      });

      test('a failed replay leaves a new, empty conversation', () async {
        await tell();
        chat.failReplayWith = StateError('replay failed');
        await expectLater(controller.open('pets'), throwsStateError);
        expect(controller.turns, isEmpty);
        expect(controller.conversationId, 'later');
      });

      test('a transcript that is not exchanges changes nothing', () async {
        await tell();
        final key = store.values.keys.firstWhere((k) => k.endsWith('pets'));
        store.values[key] = jsonEncode(
          await const MessageTranscriptCodec().encode([
            const Message(text: 'one', isUser: true),
            const Message(text: 'two', isUser: true),
          ]),
        );
        final replays = chat.replays.length;
        await expectLater(controller.open('pets'), throwsFormatException);
        expect(chat.replays, hasLength(replays));
        expect(controller.conversationId, 'today');
      });

      test('delete forgets, then unlists; a failed forget keeps it '
          'listed', () async {
        await tell();
        await controller.delete('pets');
        expect((await transcripts.list()).map((c) => c.id), ['hobbies']);
        final hits = await memory.recall(
          'What is my dog called?',
          currentConversationId: 'new',
        );
        expect(hits.map((h) => h.conversationId), everyElement('hobbies'));

        await memory.index.dispose();
        await expectLater(controller.delete('hobbies'), throwsStateError);
        expect((await transcripts.list()).map((c) => c.id), ['hobbies']);
      });

      test('a transcript with an unanswered message changes nothing', () async {
        await tell();
        final key = store.values.keys.firstWhere((k) => k.endsWith('pets'));
        store.values[key] = jsonEncode(
          await const MessageTranscriptCodec().encode([
            const Message(text: 'one', isUser: true),
            const Message(text: 'two'),
            const Message(text: 'three', isUser: true),
          ]),
        );
        final replays = chat.replays.length;
        await expectLater(
          controller.open('pets'),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('3 messages'),
            ),
          ),
        );
        expect(chat.replays, hasLength(replays));
      });

      test('deleting the conversation on screen starts a new one', () async {
        chat.replies.add('Biscuit is a lovely name.');
        await controller.send('My dog is called Biscuit.');
        await controller.delete('pets');
        expect(controller.conversationId, 'hobbies');
        expect(controller.turns, isEmpty);
        expect(chat.replays.last, isNull);
      });

      test('a recall limit below 1 is refused', () {
        expect(
          () => MemoryChatController(
            chat: chat,
            memory: memory,
            transcripts: transcripts,
            recallLimit: 0,
          ),
          throwsArgumentError,
        );
      });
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

    test('cuts a long exchange to the snippet length', () {
      final prompt = promptWithRecall('Hi', [
        RecalledExchange(
          conversationId: 'c',
          turn: 0,
          text: 'x' * 1000,
          score: 0.01,
        ),
      ]);
      final line = prompt.split('\n')[1];
      expect(line, '- ${'x' * (kMemoryChatSnippetLength - 3)}...');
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
        final transcripts = MemoryChatTranscripts(
          _MemoryStore(),
          profileId: 'words',
        );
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
      final transcripts = MemoryChatTranscripts(
        _MemoryStore(),
        profileId: 'words',
      );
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
      final transcripts = MemoryChatTranscripts(store, profileId: 'words');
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
        final transcripts = MemoryChatTranscripts(store, profileId: 'words');
        await transcripts.save(id: 'pets', messages: messages);
        final key = store.values.keys.firstWhere((k) => k.endsWith('pets'));
        store.values[key] = '{"format": "something else"}';
        await expectLater(transcripts.load('pets'), throwsFormatException);
      },
    );

    test('each embedding space has its own list and transcripts', () async {
      final store = _MemoryStore();
      final eg2 = MemoryChatTranscripts(store, profileId: 'eg2-270m');
      final gecko = MemoryChatTranscripts(store, profileId: 'gecko');
      await eg2.save(id: 'pets', messages: messages);
      await gecko.save(id: 'hobbies', messages: messages.take(2).toList());

      expect((await eg2.list()).map((c) => c.id), ['pets']);
      expect((await gecko.list()).map((c) => c.id), ['hobbies']);
      await expectLater(gecko.load('pets'), throwsFormatException);
      await eg2.delete('pets');
      expect(await eg2.list(), isEmpty);
      expect((await gecko.list()).map((c) => c.id), ['hobbies']);
      expect(
        () => MemoryChatTranscripts(store, profileId: ''),
        throwsArgumentError,
      );
    });

    test('a corrupt list entry is a FormatException naming it', () async {
      final store = _MemoryStore();
      final transcripts = MemoryChatTranscripts(store, profileId: 'words');
      await transcripts.save(id: 'pets', messages: messages);
      final key = store.values.keys.firstWhere((k) => !k.endsWith('pets'));
      store.values[key] = jsonEncode([
        {'id': 'pets', 'title': 'x', 'updatedAt': '2026-12-01T00:00:00Z'},
      ]);
      await expectLater(
        transcripts.list(),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('saved conversation 0'),
          ),
        ),
      );
    });

    test('a title is the first user line, cut to 60 characters', () {
      expect(
        MemoryChatTranscripts.titleOf([
          const Message(text: 'Hi.'),
          Message(text: '${'a' * 80}\nsecond line', isUser: true),
        ]),
        '${'a' * 57}...',
      );
      expect(MemoryChatTranscripts.titleOf(const []), 'Untitled conversation');
      // Never half an emoji.
      final emoji = MemoryChatTranscripts.titleOf([
        Message(text: '${'a' * 56}🐶🐶🐶🐶🐶', isUser: true),
      ]);
      expect(emoji, '${'a' * 56}🐶...');
    });
  });

  group('the screen', () {
    testWidgets('a setup error opens the model list that fixes it, then '
        'tries again', (tester) async {
      var opens = 0;
      final lists = <MemoryChatMissing>[];
      await tester.pumpWidget(
        MaterialApp(
          home: MemoryChatScreen(
            open: () async {
              opens++;
              throw const MemoryChatSetupException(
                'No embedding model is active.',
                missing: MemoryChatMissing.embedder,
              );
            },
            openModelList: (_, missing) async => lists.add(missing),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('No embedding model is active.'), findsOneWidget);
      expect(find.text('Open Embedding Models'), findsOneWidget);

      await tester.tap(find.byKey(const Key('memory-chat-choose-model')));
      await tester.pump();
      expect(lists, [MemoryChatMissing.embedder]);
      expect(opens, 2);
    });

    testWidgets('another open failure offers to try again', (tester) async {
      var opens = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: MemoryChatScreen(
            open: () async {
              opens++;
              throw StateError('location is already open');
            },
          ),
        ),
      );
      await tester.pump();
      expect(find.textContaining('already open'), findsOneWidget);
      await tester.tap(find.byKey(const Key('memory-chat-retry')));
      await tester.pump();
      expect(opens, 2);
    });
  });
}
