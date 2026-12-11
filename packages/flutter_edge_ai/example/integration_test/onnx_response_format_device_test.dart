// The response-format suite on a device: the same tests as
// `packages/flutter_edge_ai_onnx/test/onnx_response_format_host_smoke_test.dart`
// (keep the two in step), run inside the example app, so the ORT-GenAI it
// loads is the one the app bundles. This is the run a device's ABI needs
// before it joins `_verifiedGuidanceAbis` in `gen_ai_client.dart` (#859).
//
// Model: an ORT-GenAI directory with `genai_config.json` and `tokenizer.json`
// (written against Phi-3.5-mini cpu-int4-awq), pushed to the DDP staging dir:
//   adb shell mkdir -p /data/local/tmp/flutter_gemma_test/onnx_phi
//   adb push <model dir>/. /data/local/tmp/flutter_gemma_test/onnx_phi/
//   adb shell chmod -R a+rX /data/local/tmp/flutter_gemma_test/onnx_phi
// ONNX_GENAI_MODEL_DIR names another directory. The model loads on the CPU
// (`providers: const []`), whatever its `genai_config.json` names.
// Libraries: the client's own lookup, the app's bundled code assets (on a
// desktop target, FLUTTER_GEMMA_ORT_GENAI_LIBS in the environment comes
// first). To run an ORT-GenAI build that is not published yet, put it in the
// hook's local prebuilt directory, native/onnx_genai/prebuilt/<target>/.
//
//   flutter test integration_test/onnx_response_format_device_test.dart \
//     -d <device> [--dart-define=ONNX_GENAI_MODEL_DIR=<dir>]
//
// Fails, instead of skipping, when the model is missing or the bundled
// archive has no guidance: a device run that skipped would read as passed.
// Those checks and the load run inside each test (`_ensureModel`), not in a
// setUpAll: under `am instrument` (DDP) a throwing setUpAll can read as a
// pass (AGENTS.md Rule 6b).
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
// ignore: implementation_imports — drives the ORT-GenAI client's turns and guidance gate directly, as the host smoke does
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_client.dart';
// ignore: implementation_imports — builds the ONNX model over that client without going through core's install
import 'package:flutter_edge_ai_onnx/src/onnx_inference_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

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

const _modelDir = String.fromEnvironment(
  'ONNX_GENAI_MODEL_DIR',
  defaultValue: '/data/local/tmp/flutter_gemma_test/onnx_phi',
);

GenAiFfiClient? _loadedClient;
OnnxInferenceModel? _loadedModel;
Future<void>? _loading;

/// Called first in every test, so a failure here fails that test (Rule 6b).
/// A failed load stays failed: every later test fails too.
Future<void> ensureModel() => _loading ??= () async {
  if (!File('$_modelDir/genai_config.json').existsSync()) {
    fail('no ORT-GenAI model in $_modelDir (ONNX_GENAI_MODEL_DIR)');
  }
  if (!genAiArchiveHasGuidance(Abi.current())) {
    fail('the ORT-GenAI archive for ${Abi.current()} has no guidance');
  }
  // This test is the run that enables a host (`_verifiedGuidanceAbis`), so
  // it treats the host it runs on as enabled.
  debugVerifiedGuidanceAbis = {Abi.current()};
  final c = GenAiFfiClient();
  _loadedClient = c;
  // The CPU, whatever genai_config.json names: `providers: null` would
  // take its providers and bypass OnnxEngine's Android WebGPU gate.
  await c.loadWithProviders(
    _modelDir,
    contextWindow: _context,
    providers: const [],
  );
  // ignore: avoid_print
  print('[format smoke] loaded $_modelDir on ${c.deviceType}');
  expect(c.deviceType, 'CPU');
  _loadedModel = OnnxInferenceModel(
    client: c,
    maxTokens: _context,
    modelType: ModelType.phi,
    activeBackend: null,
    onClose: () {},
  );
}();
GenAiFfiClient get client => _loadedClient!;
OnnxInferenceModel get model => _loadedModel!;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  tearDownAll(() async {
    final m = _loadedModel;
    if (m != null) {
      await m.close();
    } else {
      // Loaded or failed before the model was built: free the client.
      await _loadedClient?.shutdown();
    }
  });

  test('guided replies are values of the schema, turn after turn, where the '
      'same prompt unguided is not one', () async {
    await ensureModel();
    expect(
      model.structuredOutputSupport.isSupported,
      isTrue,
      reason: model.structuredOutputSupport.reason,
    );

    final plain = await model.openSession(topK: 1, maxOutputTokens: 80);
    final String unguided;
    try {
      unguided = await _reply(plain, _ask);
    } finally {
      await plain.close();
    }
    // The control: Phi answers this in prose, so the schema is what makes
    // the guided reply JSON.
    expect(() => jsonDecode(unguided.trim()), throwsFormatException);

    final guided = await model.openSession(
      topK: 1,
      maxOutputTokens: 120,
      responseFormat: _poem,
    );
    try {
      for (final prompt in [_ask, 'Now one about a storm.']) {
        final value = jsonDecode(await _reply(guided, prompt)) as Map;
        expect(
          value.keys,
          unorderedEquals(['title', 'lines', 'mood', 'syllables']),
        );
        expect(value['lines'], hasLength(2));
        expect(['calm', 'stormy'], contains(value['mood']));
      }
    } finally {
      await guided.close();
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  /// One turn on [session]'s generator, through the client: per-turn caps,
  /// greedy. [stopAfterFirstChunk] stops it at its first chunk.
  Future<(String, TurnEnd)> turn(
    int session,
    String text, {
    bool fresh = false,
    int? cap,
    String? guidance,
    bool stopAfterFirstChunk = false,
    List<Map<String, String>>? seedHistory,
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
      await ensureModel();
      try {
        const fact = 'My secret word is PINEAPPLE. Reply with OK only.';
        const story = 'Write a long story about the sea.';
        const question = 'What is my secret word? Answer with that word only.';
        List<Map<String, String>> seed(List<String> turns) => [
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
      } finally {
        for (final id in [100, 101, 102, 103, 104, 105, 106, 107]) {
          await client.resetSession(sessionId: id);
        }
      }
    },
    timeout: const Timeout(Duration(minutes: 15)),
  );

  test(
    'a context window filled during decode ends contextLimit and keeps the '
    'turn; the next prompt does not fit and is refused, keeping nothing',
    () async {
      await ensureModel();
      try {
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
              userContent:
                  'What is my secret word? Answer with that word only.',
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
      } finally {
        await client.resetSession(sessionId: 110);
      }
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test('a turn stopped before any text keeps nothing, its prompt included: the '
      'next reply is the same as without it', () async {
    await ensureModel();
    try {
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
    } finally {
      for (final id in [130, 131]) {
        await client.resetSession(sessionId: id);
      }
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  test(
    'a generator rebuilt from history whose prompt does not fit is not kept: '
    'the next turn replays the history',
    () async {
      await ensureModel();
      try {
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
      } finally {
        await client.resetSession(sessionId: 120);
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'a guided session cut at its cap is incomplete; its next turn is a value',
    () async {
      await ensureModel();
      final session = await model.openSession(
        topK: 1,
        maxOutputTokens: 6,
        responseFormat: _poem,
      );
      try {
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
      } finally {
        await session.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test('every dialect keyword compiles and is held', () async {
    await ensureModel();
    final session = await model.openSession(
      topK: 1,
      maxOutputTokens: 160,
      responseFormat: _dialect,
    );
    try {
      final value =
          jsonDecode(await _reply(session, 'Describe a small sample record.'))
              as Map;
      expect(value['kind'], 'record');
      expect([1, 2, 3], contains(value['level']));
      expect(value['note'], isNull);
      expect((value['origin'] as Map)['x'], inInclusiveRange(-5, 5));
    } finally {
      await session.close();
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  test(
    'a prompt longer than the context window is refused, with an error, on a '
    'structured and a plain session; both keep the conversation',
    () async {
      await ensureModel();
      final long = List.filled(400, 'ocean wave').join(' ');
      final guided = await model.openSession(
        topK: 1,
        maxOutputTokens: 120,
        responseFormat: _poem,
      );
      try {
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
      } finally {
        await guided.close();
      }

      final plain = await model.openSession(topK: 1, maxOutputTokens: 12);
      try {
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
      } finally {
        await plain.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
