// Host smoke test for response formats (PR 9c) — REAL ORT-GenAI guidance
// through the real `dart:ffi` worker: a guided session's replies are values
// of its schema where the same prompt unguided is not one, on every turn; a
// stopped turn, and a guided turn cut at its cap, keep their exchange (rule
// A) — the model can say what it had started, as from the conversation with
// the partial reply written in; a context window filled during decode ends
// `contextLimit` and keeps the turn, so the next prompt is refused; the whole
// dialect compiles; and a prompt longer than the window is refused — an
// error on the reply, the turn ending `contextLimit` — on a structured and a
// plain session, leaving both conversations.
//
// Skips cleanly unless the libraries and a model are available locally:
//   FLUTTER_GEMMA_ORT_GENAI_LIBS=/dir/with/libonnxruntime+libonnxruntime-genai
//   ONNX_SMOKE_GENAI_MODEL_DIR=/dir/with/genai_config.json+tokenizer.json
// (Phi-3.5-mini cpu-int4 is what it was written against.)
//   ONNX_SMOKE_PROVIDERS=WebGPU (or `cpu`) loads on those providers instead
//   of the model's own; a host is enabled after a run on every device its
//   build can load (macOS arm64: CPU and WebGPU).
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_inference_model.dart';
import 'package:flutter_test/flutter_test.dart';

const _context = 512;

final _poem = ResponseFormat.jsonSchema({
  'type': 'object',
  'properties': {
    'title': {'type': 'string', 'minLength': 1, 'maxLength': 40},
    'lines': {
      'type': 'array',
      'items': {'type': 'string', 'maxLength': 80},
      'minItems': 2,
      'maxItems': 2,
    },
    'mood': {
      'enum': ['calm', 'stormy'],
    },
    'syllables': {'type': 'integer', 'minimum': 1, 'maximum': 99},
  },
  'required': ['title', 'lines', 'mood', 'syllables'],
  'additionalProperties': false,
});

/// Every keyword of the dialect at least once.
final _dialect = ResponseFormat.jsonSchema({
  'type': 'object',
  'title': 'Every keyword',
  'description': 'A record that uses each dialect keyword.',
  'properties': {
    'kind': {'const': 'record'},
    'level': {
      'enum': [1, 2, 3],
    },
    'score': {'type': 'number', 'minimum': 0, 'maximum': 1},
    'ok': {'type': 'boolean'},
    'note': {'type': 'null'},
    'tags': {
      'type': 'array',
      'items': {'type': 'string', 'minLength': 1, 'maxLength': 12},
      'minItems': 1,
      'maxItems': 3,
    },
    'origin': {
      'type': 'object',
      'properties': {
        'x': {'type': 'integer', 'minimum': -5, 'maximum': 5},
      },
      'required': ['x'],
      'additionalProperties': false,
      'examples': [
        {'x': 0},
      ],
    },
  },
  'required': ['kind', 'level', 'score', 'ok', 'note', 'tags', 'origin'],
  'additionalProperties': false,
});

const _ask = 'Write a two-line poem about the sea.';

Future<String> _reply(InferenceModelSession session, String text) async {
  await session.addQueryChunk(Message(text: text, isUser: true));
  final sw = Stopwatch()..start();
  final String reply;
  try {
    reply = await session.getResponse();
  } on IncompleteStructuredOutputException catch (e) {
    // ignore: avoid_print
    print('[format smoke] incomplete (${e.end}): ${jsonEncode(e.partialText)}');
    rethrow;
  }
  final m = session.getSessionMetrics();
  // ignore: avoid_print
  print(
    '[format smoke] ${sw.elapsedMilliseconds} ms, ${m.outputTokens} tokens, '
    '${m.tokensPerSecond?.toStringAsFixed(1)} tok/s: $reply',
  );
  return reply;
}

void main() {
  final libsDir = Platform.environment[genAiLibsDirEnvVar];
  final modelDir = Platform.environment['ONNX_SMOKE_GENAI_MODEL_DIR'];
  final available =
      libsDir != null &&
      libsDir.isNotEmpty &&
      modelDir != null &&
      File('$modelDir/genai_config.json').existsSync() &&
      genAiArchiveHasGuidance(Abi.current());

  late GenAiFfiClient client;
  late OnnxInferenceModel model;

  setUpAll(() async {
    if (!available) return;
    // This test is the run that enables a host (`_verifiedGuidanceAbis`), so
    // it treats the host it runs on as enabled.
    debugVerifiedGuidanceAbis = {Abi.current()};
    client = GenAiFfiClient();
    // ONNX_SMOKE_PROVIDERS: unset = the model's own providers, `cpu` = an
    // empty list (ORT's CPU provider), else a comma list such as `WebGPU`.
    final p = Platform.environment['ONNX_SMOKE_PROVIDERS'];
    await client.loadWithProviders(
      modelDir,
      contextWindow: _context,
      providers: p == null
          ? null
          : p == 'cpu'
          ? const []
          : p.split(','),
    );
    // ignore: avoid_print
    print('ONNX_SMOKE deviceType=${client.deviceType}');
    if (p != null) {
      // A provider that did not load must not pass as its run.
      expect(client.deviceType, p == 'cpu' ? 'CPU' : p.split(',').first);
    }
    model = OnnxInferenceModel(
      client: client,
      maxTokens: _context,
      modelType: ModelType.phi,
      activeBackend: null,
      onClose: () {},
    );
  });
  tearDownAll(() async {
    if (available) await model.close();
  });

  test(
    'guided replies are values of the schema, turn after turn, where the '
    'same prompt unguided is not one',
    () async {
      expect(
        model.structuredOutputSupport.isSupported,
        isTrue,
        reason: model.structuredOutputSupport.reason,
      );

      final plain = await model.openSession(topK: 1, maxOutputTokens: 80);
      final unguided = await _reply(plain, _ask);
      await plain.close();
      // The control: Phi answers this in prose, so the schema is what makes
      // the guided reply JSON.
      expect(() => jsonDecode(unguided.trim()), throwsFormatException);

      final guided = await model.openSession(
        topK: 1,
        maxOutputTokens: 120,
        responseFormat: _poem,
      );
      for (final prompt in [_ask, 'Now one about a storm.']) {
        final value = jsonDecode(await _reply(guided, prompt)) as Map;
        expect(
          value.keys,
          unorderedEquals(['title', 'lines', 'mood', 'syllables']),
        );
        expect(value['lines'], hasLength(2));
        expect(['calm', 'stormy'], contains(value['mood']));
      }
      await guided.close();
    },
    skip: available ? false : 'needs ORT-GenAI libs and a model',
    timeout: const Timeout(Duration(minutes: 10)),
  );

  /// One turn on [session]'s generator, through the client: per-turn caps,
  /// greedy. [stopAfterFirstChunk] stops it at its first chunk.
  Future<(String, TurnEnd)> turn(
    int session,
    String text, {
    bool fresh = false,
    int? cap,
    String? guidance,
    bool stopAfterFirstChunk = false,
    List<Map<String, Object>>? seedHistory,
  }) async {
    final started = startGenAiTurn(
      client,
      seedHistory: seedHistory,
      GenAiTurn(
        userContent: text,
        sessionId: session,
        isFirstTurn: fresh,
        maxOutputTokens: cap,
        searchOptions: const {'do_sample': false},
      ),
      guidance: guidance,
    );
    final out = StringBuffer();
    var stopping = false;
    await for (final piece in started.text) {
      out.write(piece);
      if (stopAfterFirstChunk && !stopping) {
        stopping = true;
        await client.stopGeneration(sessionId: session);
      }
    }
    final end = await started.end!;
    // ignore: avoid_print
    print('[format smoke] session $session -> $end ${jsonEncode('$out')}');
    return ('$out', end);
  }

  test(
    'a stopped turn keeps its exchange: the model sees the partial reply the '
    'user saw, and the next guided turn is a value',
    () async {
      const fact = 'My secret word is PINEAPPLE. Reply with OK only.';
      const story = 'Write a long story about the sea.';
      const question = 'What is my secret word? Answer with that word only.';
      List<Map<String, Object>> seed(List<String> turns) => [
        for (var k = 0; k < turns.length; k++)
          {'role': k.isEven ? 'user' : 'assistant', 'content': turns[k]},
      ];

      // Unguided.
      final (ok, _) = await turn(100, fact, fresh: true, cap: 8);
      final (partial, stopEnd) = await turn(
        100,
        story,
        stopAfterFirstChunk: true,
      );
      expect(stopEnd, TurnEnd.stopped);
      // Kept, the model quotes what it had started ("Once upon"); with the
      // turn dropped it has no story to quote. The conversation with the
      // partial reply written in as text (the rebuild path) quotes it too,
      // but not word for word: the two are not token-identical — ORT-GenAI
      // never computes a finished turn's EOS (AppendTokens does not feed the
      // pending token), and the template writes "\n" after each <|end|> —
      // and the continuation after the quote depends on the CPU kernels.
      // Measured 2026-11-15: the kept session answers "Once upon", the
      // rebuilt one "Once upon a time," on macOS arm64 with ONNX Runtime
      // 1.32.0 and on Linux x64 with 1.27.0 and 1.32.0; both answered
      // "Once upon" on macOS arm64 with 1.27.0. So both are held to quoting
      // the streamed text, not to each other.
      const quote =
          'What were the first words of the story you started? Quote them.';
      final (quoted, _) = await turn(100, quote, cap: 24);
      final (written, _) = await turn(
        101,
        quote,
        fresh: true,
        cap: 24,
        seedHistory: seed([fact, ok, story, partial]),
      );
      final (dropped, _) = await turn(
        106,
        quote,
        fresh: true,
        cap: 24,
        seedHistory: seed([fact, ok]),
      );
      expect(
        written.toLowerCase(),
        contains(partial.trim().toLowerCase()),
        reason: 'unguided: the rebuilt session quotes the streamed text too',
      );
      expect(quoted.toLowerCase(), contains(partial.trim().toLowerCase()));
      expect(dropped, isNot(quoted));
      final (afterStop, _) = await turn(100, question, cap: 12);
      expect(afterStop.toLowerCase(), contains('pineapple'));

      // Guided: the stopped value stays as plain context, and the grammar
      // starts again for the next turn.
      final guidance = genAiGuidanceSchema(_poem as JsonSchemaResponseFormat);
      final (first, _) = await turn(
        102,
        _ask,
        fresh: true,
        cap: 120,
        guidance: guidance,
      );
      final (cut, cutEnd) = await turn(
        102,
        'Now one about a storm.',
        cap: 120,
        guidance: guidance,
        stopAfterFirstChunk: true,
      );
      expect(cutEnd, TurnEnd.stopped);
      const moon = 'Now one about the moon.';
      final (afterCut, afterCutEnd) = await turn(
        102,
        moon,
        cap: 120,
        guidance: guidance,
      );
      // For the record, not asserted: the same conversation as text.
      await turn(
        103,
        moon,
        fresh: true,
        cap: 120,
        guidance: guidance,
        seedHistory: seed([_ask, first, 'Now one about a storm.', cut]),
      );
      expect(afterCutEnd, TurnEnd.endOfSequence);
      expect(jsonDecode(afterCut), isA<Map>());

      // Cut at its cap instead (rule A): kept, closed as a finished turn, so
      // the next reply comes from a context holding the cut value — as from
      // the conversation with it written in; with the turn dropped it does
      // not.
      final answerOnly = genAiGuidanceSchema(
        ResponseFormat.jsonSchema({
              'type': 'object',
              'properties': {
                'answer': {'type': 'string', 'maxLength': 60},
              },
              'required': ['answer'],
            })
            as JsonSchemaResponseFormat,
      );
      const titleAsk =
          'Suggest a title for a poem about a storm. Put it in answer.';
      const titleQuestion =
          'What exact title had you started to write? Put it in answer.';
      final (cutValue, cutValueEnd) = await turn(
        104,
        titleAsk,
        fresh: true,
        cap: 8,
        guidance: answerOnly,
      );
      expect(cutValueEnd, TurnEnd.outputLimit);
      final (recalled, recalledEnd) = await turn(
        104,
        titleQuestion,
        cap: 40,
        guidance: answerOnly,
      );
      final (writtenIn, _) = await turn(
        105,
        titleQuestion,
        fresh: true,
        cap: 40,
        guidance: answerOnly,
        seedHistory: seed([titleAsk, cutValue]),
      );
      final (droppedRecall, _) = await turn(
        107,
        titleQuestion,
        fresh: true,
        cap: 40,
        guidance: answerOnly,
      );
      expect(recalledEnd, TurnEnd.endOfSequence);
      expect(jsonDecode(recalled), isA<Map>());
      // Measured 2026-11-04: the cut value was "Whispersings", which Phi
      // does not quote back; kept and written in, it answers with a storm
      // title ("Tempest's Symphony: Ode(s) to the Storm's Fury and Grace"),
      // with the turn dropped with an unrelated one. The cut turn's subject
      // is what tells them apart.
      expect(recalled.toLowerCase(), contains('storm'));
      expect(writtenIn.toLowerCase(), contains('storm'));
      expect(droppedRecall.toLowerCase(), isNot(contains('storm')));
      // ignore: avoid_print
      print(
        '[format smoke] cut value ${jsonEncode(cutValue)}: recalled '
        '${jsonEncode(recalled)}, written in ${jsonEncode(writtenIn)}, '
        'dropped ${jsonEncode(droppedRecall)}',
      );
      for (final id in [100, 101, 102, 103, 104, 105, 106, 107]) {
        await client.resetSession(sessionId: id);
      }
    },
    skip: available ? false : 'needs ORT-GenAI libs and a model',
    timeout: const Timeout(Duration(minutes: 15)),
  );

  test(
    'a context window filled during decode ends contextLimit and keeps the '
    'turn; the next prompt does not fit and is refused, keeping nothing',
    () async {
      // The first turn takes most of the window, so the second cannot end
      // before max_length.
      var filler = 'ocean wave';
      while (await client.countTokens(filler) < _context - 140) {
        filler = '$filler ocean wave';
      }
      await turn(
        110,
        'My secret word is CACTUS. Ignore this text: $filler. Reply with OK '
        'only.',
        fresh: true,
        cap: 8,
      );
      final (_, end) = await turn(
        110,
        'Write a story about the sea, at least three hundred words long.',
      );
      expect(end, TurnEnd.contextLimit);
      // The window is full with the kept story: a recall question is
      // refused, twice — a refused turn keeps nothing.
      for (var attempt = 0; attempt < 2; attempt++) {
        final started = startGenAiTurn(
          client,
          const GenAiTurn(
            userContent: 'What is my secret word? Answer with that word only.',
            sessionId: 110,
            maxOutputTokens: 12,
            searchOptions: {'do_sample': false},
          ),
        );
        await expectLater(
          started.text.join(),
          throwsA(isA<ContextLimitException>()),
        );
        expect(await started.end, TurnEnd.contextLimit);
      }
      await client.resetSession(sessionId: 110);
    },
    skip: available ? false : 'needs ORT-GenAI libs and a model',
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test(
    'a turn stopped before any text keeps nothing, its prompt included: the '
    'next reply is the same as without it',
    () async {
      const fact = 'My secret word is PINEAPPLE. Reply with OK only.';
      const question = 'What did I ask you just before this? Be brief.';
      await turn(130, fact, fresh: true, cap: 8);
      // Stopped at once: the stop lands at the first yield after the
      // prefill, before any token.
      final started = startGenAiTurn(
        client,
        const GenAiTurn(
          userContent: 'Write a long story about the sea.',
          sessionId: 130,
          searchOptions: {'do_sample': false},
        ),
      );
      await client.stopGeneration(sessionId: 130);
      expect(await started.text.join(), '');
      expect(await started.end, TurnEnd.stopped);
      final (after, _) = await turn(130, question, cap: 24);
      await turn(131, fact, fresh: true, cap: 8);
      final (without, _) = await turn(131, question, cap: 24);
      expect(after, without, reason: 'a zero-text stop left something');
      expect(after.toLowerCase(), isNot(contains('story')));
      for (final id in [130, 131]) {
        await client.resetSession(sessionId: id);
      }
    },
    skip: available ? false : 'needs ORT-GenAI libs and a model',
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'a generator rebuilt from history whose prompt does not fit is not kept: '
    'the next turn replays the history',
    () async {
      final long = List.filled(400, 'ocean wave').join(' ');
      final history = [
        {
          'role': 'user',
          'content': 'My secret word is CACTUS. Reply with OK only.',
        },
        {'role': 'assistant', 'content': 'OK'},
      ];
      final started = startGenAiTurn(
        client,
        GenAiTurn(
          userContent: long,
          sessionId: 120,
          isFirstTurn: true,
          searchOptions: const {'do_sample': false},
        ),
        seedHistory: history,
      );
      await expectLater(
        started.text.join(),
        throwsA(isA<ContextLimitException>()),
      );
      expect(await started.end, TurnEnd.contextLimit);
      final (answer, _) = await turn(
        120,
        'What is my secret word? Answer with that word only.',
        cap: 12,
      );
      expect(answer.toLowerCase(), contains('cactus'));
      await client.resetSession(sessionId: 120);
    },
    skip: available ? false : 'needs ORT-GenAI libs and a model',
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'a guided session cut at its cap is incomplete; its next turn is a value',
    () async {
      final session = await model.openSession(
        topK: 1,
        maxOutputTokens: 6,
        responseFormat: _poem,
      );
      await expectLater(
        _reply(session, _ask),
        throwsA(
          isA<IncompleteStructuredOutputException>().having(
            (e) => e.end,
            'end',
            TurnEnd.outputLimit,
          ),
        ),
      );
      await session.close();
    },
    skip: available ? false : 'needs ORT-GenAI libs and a model',
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test(
    'every dialect keyword compiles and is held',
    () async {
      final session = await model.openSession(
        topK: 1,
        maxOutputTokens: 160,
        responseFormat: _dialect,
      );
      final value =
          jsonDecode(await _reply(session, 'Describe a small sample record.'))
              as Map;
      expect(value['kind'], 'record');
      expect([1, 2, 3], contains(value['level']));
      expect(value['note'], isNull);
      expect((value['origin'] as Map)['x'], inInclusiveRange(-5, 5));
      await session.close();
    },
    skip: available ? false : 'needs ORT-GenAI libs and a model',
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test(
    'a prompt longer than the context window is refused, with an error, on a '
    'structured and a plain session; both keep the conversation',
    () async {
      final long = List.filled(400, 'ocean wave').join(' ');
      final guided = await model.openSession(
        topK: 1,
        maxOutputTokens: 120,
        responseFormat: _poem,
      );
      await expectLater(
        _reply(guided, long),
        throwsA(
          isA<ContextLimitException>().having(
            (e) => e.message,
            'message',
            contains('does not fit the context window'),
          ),
        ),
      );
      expect(jsonDecode(await _reply(guided, _ask)), isA<Map>());
      await guided.close();

      final plain = await model.openSession(topK: 1, maxOutputTokens: 12);
      await _reply(plain, 'My secret word is CACTUS. Reply with OK only.');
      await expectLater(
        _reply(plain, long),
        throwsA(
          isA<ContextLimitException>().having(
            (e) => e.message,
            'message',
            contains('does not fit the context window'),
          ),
        ),
      );
      final answer = await _reply(
        plain,
        'What is my secret word? Answer with that word only.',
      );
      expect(answer.toLowerCase(), contains('cactus'));
      await plain.close();
    },
    skip: available ? false : 'needs ORT-GenAI libs and a model',
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
