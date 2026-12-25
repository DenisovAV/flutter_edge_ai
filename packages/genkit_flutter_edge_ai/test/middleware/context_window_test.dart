import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:genkit/genkit.dart';
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';
import 'package:genkit_flutter_edge_ai/src/converters/request_converter.dart';

import '../src/fake_runtime.dart';

/// Builds a single-text-part message with the given role.
Message _msg(Role role, String text) => Message(
  role: role,
  content: [TextPart(text: text)],
);

/// A minimal model-call context; the trimmer ignores it and forwards to `next`.
ActionFnArg<ModelResponseChunk, ModelRequest, void> _ctx() => ActionFnArg();

void main() {
  group('ContextWindowMiddleware.model', () {
    // Captures the request the middleware forwards, so tests can assert on the
    // trimmed message list. Returns a trivial response (unused by assertions).
    late ModelRequest forwarded;
    Future<ModelResponse> capture(
      ModelRequest request,
      ActionFnArg<ModelResponseChunk, ModelRequest, void> ctx,
    ) async {
      forwarded = request;
      return ModelResponse(finishReason: FinishReason.stop);
    }

    test('passes messages through unchanged when under budget', () async {
      final messages = [_msg(Role.user, 'hi'), _msg(Role.model, 'hello')];
      final request = ModelRequest(messages: messages);

      await ContextWindowMiddleware(maxInputTokens: 1000)
          .model(request, _ctx(), capture);

      expect(forwarded.messages.map((m) => m.content.first.text).toList(), [
        'hi',
        'hello',
      ]);
    });

    test('drops the oldest non-system messages when over budget', () async {
      // Each 40-char text ≈ 10 tokens (chars/4). system ≈ 1 token.
      final request = ModelRequest(
        messages: [
          _msg(Role.system, 'sys.'), // 1 tok, must survive
          _msg(Role.user, 'a' * 40), // m1 oldest → dropped
          _msg(Role.model, 'b' * 40), // m2 → dropped (contiguous suffix)
          _msg(Role.user, 'c' * 40), // m3 newest → kept
        ],
      );

      await ContextWindowMiddleware(maxInputTokens: 15)
          .model(request, _ctx(), capture);

      final texts = forwarded.messages.map((m) => m.content.first.text);
      expect(texts, ['sys.', 'c' * 40]);
    });

    test('keeps every system message AND actually trims the user turns', () async {
      // Two systems (~2 tok each) + two 80-char users (~20 tok each). Budget 5
      // forces the older user out. Assert the FULL result — a loose "2 systems
      // survived" check would also pass if the trimmer trimmed nothing.
      final request = ModelRequest(
        messages: [
          _msg(Role.system, 'rule one'),
          _msg(Role.user, 'x' * 80), // dropped
          _msg(Role.system, 'rule two'),
          _msg(Role.user, 'y' * 80), // most-recent → kept
        ],
      );

      await ContextWindowMiddleware(maxInputTokens: 5)
          .model(request, _ctx(), capture);

      final texts = forwarded.messages
          .map((m) => m.content.first.text)
          .toList();
      // Both systems (moved to front) + only the most-recent user; the older
      // user 'x'*80 is gone.
      expect(texts, ['rule one', 'rule two', 'y' * 80]);
    });

    test(
      'over-budget history of only system messages is left untouched',
      () async {
        final request = ModelRequest(
          messages: [
            _msg(Role.system, 'a' * 400),
            _msg(Role.system, 'b' * 400),
          ],
        );

        await ContextWindowMiddleware(maxInputTokens: 5)
            .model(request, _ctx(), capture);

        final texts = forwarded.messages.map((m) => m.content.first.text);
        expect(texts, [
          'a' * 400,
          'b' * 400,
        ], reason: 'system messages are never dropped, even over budget');
      },
    );

    test(
      'drops an orphaned leading model turn (never splits a turn pair)',
      () async {
        // Budget keeps [model1, user2] as the raw suffix, but model1 is an
        // orphan (its user1 was trimmed). The retained history must begin on a
        // user turn, so model1 is dropped too.
        final request = ModelRequest(
          messages: [
            _msg(Role.user, 'u' * 40), // user1 — trimmed (oldest)
            _msg(Role.model, 'm' * 40), // model1 — orphaned → also dropped
            _msg(Role.user, 'u2' * 20), // user2 — most recent, kept
          ],
        );

        await ContextWindowMiddleware(maxInputTokens: 20)
            .model(request, _ctx(), capture);

        final roles = forwarded.messages.map((m) => m.role.value).toList();
        expect(
          roles.first,
          'user',
          reason: 'retained history must start on a user turn',
        );
        expect(roles, ['user']);
      },
    );

    test('a media part is estimated as heavy (256 tokens), forcing a drop', () async {
      // An image turn (~256 tok) then a tiny text turn, under a budget of 10.
      // If the media term were ~0 the total (~1) would fit and BOTH would pass
      // through; counting it at 256 forces the image out, leaving the text.
      final imageTurn = Message(
        role: Role.user,
        content: [MediaPart(media: Media(url: 'data:image/png;base64,AAAA'))],
      );
      final request = ModelRequest(
        messages: [
          imageTurn, // ~256 tok, oldest → dropped
          _msg(Role.user, 'and now?'), // most recent → kept
        ],
      );

      await ContextWindowMiddleware(maxInputTokens: 10)
          .model(request, _ctx(), capture);

      expect(
        forwarded.messages,
        hasLength(1),
        reason: 'the 256-token image turn must be dropped under a budget of 10',
      );
      expect(forwarded.messages.single.content.first.isMedia, isFalse);
    });

    test(
      'keeps the most recent message even if it alone exceeds budget',
      () async {
        final request = ModelRequest(
          messages: [
            _msg(Role.user, 'old'),
            _msg(Role.user, 'z' * 400), // ~100 tokens, far over budget
          ],
        );

        await ContextWindowMiddleware(maxInputTokens: 10)
            .model(request, _ctx(), capture);

        expect(forwarded.messages, hasLength(1));
        expect(forwarded.messages.single.content.first.text, 'z' * 400);
      },
    );
  });

  group(
    'tool calls, tool results and reasoning count what the model reads',
    () {
      Message call(Object? input) => Message(
        role: Role.model,
        content: [
          ToolRequestPart(
            toolRequest: ToolRequest(name: 'read', input: input),
          ),
        ],
      );
      Message result(Object? output, {List<dynamic>? content}) => Message(
        role: Role.tool,
        content: [
          ToolResponsePart(
            toolResponse: ToolResponse(
              name: 'read',
              output: output,
              content: content,
            ),
          ),
        ],
      );
      final long = 'x' * 4000; // ~1000 tokens

      Future<List<Message>> trim(List<Message> messages, int budget) async {
        late List<Message> kept;
        await ContextWindowMiddleware(maxInputTokens: budget).model(
          ModelRequest(messages: messages),
          _ctx(),
          (request, ctx) async {
            kept = request.messages;
            return ModelResponse(finishReason: FinishReason.stop);
          },
        );
        return kept;
      }

      for (final (name, size) in [
        ('result alone exceeds the budget', 4400),
        ('call and result fit without the question', 3600),
      ]) {
        test('keeps the question and call when the $name', () async {
          final messages = [
            _msg(Role.user, 'q' * 400),
            call({'page': 1}),
            result('x' * size),
          ];
          await expectLater(() async {
            final kept = await trim(messages, 1000);
            expect(
              kept.map((message) => message.toJson()),
              messages.map((message) => message.toJson()),
            );
          }, prints(contains('[genkit_flutter_edge_ai] WARNING:')));
        });
      }

      test(
        'keeps fitting current rounds and drops older rounds whole',
        () async {
          final question = _msg(Role.user, 'Current question');
          final middle = [
            call({'page': 2}),
            result('middle result'),
          ];
          final latest = [
            call({'page': 3}),
            result('latest result'),
          ];
          final kept = await trim([
            _msg(Role.user, 'Previous question'),
            _msg(Role.model, 'Previous answer'),
            question,
            call({'page': 1, 'query': long}),
            result('oldest result'),
            ...middle,
            ...latest,
          ], 100);
          expect(
            kept.map((message) => message.toJson()),
            [question, ...middle, ...latest].map((message) => message.toJson()),
          );
        },
      );

      test(
        'keeps the latest message when no user starts the history',
        () async {
          final latest = result('last');
          final kept = await trim([call(null), result(long), latest], 100);
          expect(kept.single.toJson(), latest.toJson());
        },
      );

      test('only converts unsupported tool values when retained', () async {
        final date = DateTime.utc(2026, 1, 1);
        final question = _msg(Role.user, 'q' * 80);
        for (final round in [
          [
            call({'date': date}),
            result('ok'),
          ],
          [
            call(null),
            result({'date': date}),
          ],
        ]) {
          final history = [_msg(Role.user, 'Previous question'), ...round];
          final kept = await trim([...history, question], 20);
          expect(kept.single.toJson(), question.toJson());

          final retained = await trim(history, 1000);
          await expectLater(
            convertMessages(retained),
            throwsA(isA<JsonUnsupportedObjectError>()),
          );
        }
      });

      final longTurns = {
        'a tool result': [
          call({'page': 1}),
          result({'text': long}),
        ],
        'a tool result that is not a map': [
          call({'page': 1}),
          result(long),
        ],
        'the content of a tool result': [
          call({'page': 1}),
          result(null, content: [TextPart(text: long)]),
        ],
        'the content of a tool result, as JSON,': [
          call({'page': 1}),
          result(
            null,
            content: [
              {'text': long},
            ],
          ),
        ],
        'the input of a tool call': [
          call({'text': long}),
          result('ok'),
        ],
      };
      longTurns.forEach((name, turn) {
        test('$name counts by its length', () async {
          final messages = [
            _msg(Role.user, 'Read it.'),
            ...turn,
            _msg(Role.model, 'Done.'),
            _msg(Role.user, 'What is 2+2?'),
          ];
          expect((await trim(messages, 900)).map((m) => m.role), [
            Role.user,
          ], reason: 'about 1000 tokens do not fit 900');
          expect(await trim(messages, 1100), hasLength(5));
        });
      });

      test('small tool rounds are not dropped', () async {
        final messages = [
          for (var i = 0; i < 3; i++) ...[
            _msg(Role.user, 'Weather in city $i?'),
            call({'city': i}),
            result({'temp': 20 + i}),
            _msg(Role.model, 'It is ${20 + i}.'),
          ],
          _msg(Role.user, 'Which is warmest?'),
        ];
        expect(await trim(messages, 200), hasLength(messages.length));
      });

      test('reasoning costs nothing: it is not sent to the model', () async {
        final messages = [
          _msg(Role.user, 'hi'),
          Message(
            role: Role.model,
            content: [
              ReasoningPart(reasoning: long),
              TextPart(text: 'hello'),
            ],
          ),
          _msg(Role.user, 'bye'),
        ];
        expect(await trim(messages, 20), hasLength(3));
        final sent = await convertMessages(messages);
        expect(sent.map((m) => m.text), ['hi', 'hello', 'bye']);
      });

      test(
        'content that is no part is left for the converter to refuse',
        () async {
          final messages = [
            _msg(Role.user, 'Look.'),
            result(null, content: ['text']),
          ];
          final kept = await trim(messages, 200);
          expect(kept, hasLength(2));
          await expectLater(
            convertMessages(kept),
            throwsA(
              isA<GenkitException>().having(
                (e) => e.status,
                'status',
                StatusCode.invalidArgument,
              ),
            ),
          );
        },
      );

      test('media in the content of a tool result counts as media', () async {
        final messages = [
          _msg(Role.user, 'Look.'),
          call(null),
          result(
            null,
            content: [
              MediaPart(media: Media(url: 'data:image/png;base64,AAAA')),
            ],
          ),
          _msg(Role.user, 'and now?'),
        ];
        expect(await trim(messages, 200), hasLength(1));
        expect(await trim(messages, 300), hasLength(4));
      });
    },
  );

  group('ContextWindowMiddleware construction validation', () {
    test('rejects a non-positive maxInputTokens', () {
      expect(
        () => ContextWindowMiddleware(maxInputTokens: 0),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => ContextWindowMiddleware(maxInputTokens: -1),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('trimContext ref + plugin registration', () {
    test(
      'trimContext() config is a serializable Map (survives _configToMap)',
      () {
        final ref = trimContext(maxInputTokens: 800);

        expect(ref.name, kContextWindowMiddlewareName);
        // MUST be a Map, not a plain value class: Genkit's `_configToMap` nulls
        // out a config it cannot `toJson()`, which would drop every argument on
        // the reflection/Dev-UI path.
        expect(ref.config, isA<Map<String, dynamic>>());
        expect(ref.config?['maxInputTokens'], 800);
      },
    );

    test('plugin.middleware() registers the context-window def', () {
      final plugin = flutterEdgeAi();

      final defs = plugin.middleware();

      expect(defs.map((d) => d.name), contains(kContextWindowMiddlewareName));
    });
  });

  group('trimContext through ai.generate(use:) — real pipeline', () {
    // This is the test that catches the config-drop bug: Genkit round-trips a
    // middleware ref's config through `_configToMap` (which calls `toJson()`),
    // so a config that does not serialize to a Map is nulled out before it
    // reaches the middleware factory — and `trimContext(maxInputTokens:)` would
    // silently behave like `trimContext()`.
    late FakeInferenceChat fakeChat;
    late Genkit ai;

    setUp(() {
      fakeChat = FakeInferenceChat();
      final fakeModel = FakeInferenceModel()..chatToReturn = fakeChat;
      ai = Genkit(plugins: [FakeRuntime(model: fakeModel).plugin()]);
    });

    // 9 alternating turns (last is a user turn), each ~14 estimated tokens.
    List<Message> longHistory() => [
      for (var i = 0; i < 9; i++)
        _msg(i.isEven ? Role.user : Role.model, 'turn $i ${'x' * 40}'),
    ];

    test('explicit maxInputTokens actually trims the forwarded history', () async {
      final response = await ai.generate(
        model: flutterEdgeAi.model(),
        messages: longHistory(),
        use: [trimContext(maxInputTokens: 20)], // tiny → must drop most turns
      );

      // A failed generation returns a result rather than throwing, and sends
      // the chat nothing, which would satisfy the bound below on its own.
      expect(response.finishReason, FinishReason.stop);
      expect(fakeChat.receivedMessages, isNotEmpty);
      // With the config-drop bug the budget silently derives from the default
      // 1024 window, so all 9 turns reach the chat untrimmed. The tiny explicit
      // budget must leave only the most recent turn(s).
      expect(
        fakeChat.receivedMessages.length,
        lessThan(9),
        reason: 'trimContext(maxInputTokens: 20) must trim the history',
      );
    });

    test('no middleware leaves the full history intact (control)', () async {
      await ai.generate(model: flutterEdgeAi.model(), messages: longHistory());

      expect(fakeChat.receivedMessages.length, 9);
    });

    test('a middleware config that is not a whole number fails instead of '
        'being truncated', () async {
      for (final value in [20.5, '20']) {
        Object? outcome;
        try {
          final response = await ai.generate(
            model: flutterEdgeAi.model(),
            messages: longHistory(),
            use: [
              middlewareRef<Map<String, dynamic>>(
                name: kContextWindowMiddlewareName,
                config: {'maxInputTokens': value},
              ),
            ],
          );
          outcome = response.finishReason;
        } catch (e) {
          outcome = e;
        }
        expect(outcome, isNot(FinishReason.stop), reason: '$value');
      }
    });
  });

  // Decision 2: the budget is the caller's maxInputTokens alone.
  group('the budget is maxInputTokens alone', () {
    Future<ModelResponse> pass(
      ModelRequest request,
      ActionFnArg<ModelResponseChunk, ModelRequest, void> ctx,
    ) async => ModelResponse(
      finishReason: FinishReason.stop,
      message: Message(
        role: Role.model,
        content: [TextPart(text: '${request.messages.length}')],
      ),
    );

    test('the request config is not read (maxTokens, maxOutputTokens, or a '
        'value of no number type)', () async {
      for (final config in <Map<String, dynamic>>[
        {'maxTokens': 99999, 'maxOutputTokens': 5000},
        {'maxTokens': 'big'},
      ]) {
        final response = await ContextWindowMiddleware(maxInputTokens: 25)
            .model(
              ModelRequest(
                messages: [
                  _msg(Role.user, 'a' * 40),
                  _msg(Role.user, 'b' * 40),
                  _msg(Role.user, 'c' * 40),
                ],
                config: config,
              ),
              _ctx(),
              pass,
            );
        expect(response.text, '2', reason: '$config');
      }
    });

    test('an output schema larger than maxInputTokens is INVALID_ARGUMENT', () {
      final schema = {
        'type': 'object',
        'properties': {
          for (var i = 0; i < 20; i++) 'field$i': {'type': 'string'},
        },
      };
      expect(
        () => ContextWindowMiddleware(maxInputTokens: 10).model(
          ModelRequest(
            messages: [_msg(Role.user, 'x')],
            output: OutputConfig(constrained: true, schema: schema),
          ),
          _ctx(),
          pass,
        ),
        throwsA(
          isA<GenkitException>().having(
            (e) => e.status,
            'status',
            StatusCode.invalidArgument,
          ),
        ),
      );
    });

    test('a registered config without maxInputTokens is an ArgumentError', () {
      final def = contextWindowMiddlewareDef();
      final ctx = GenerateMiddlewareContext(
        ai: Genkit(isDevEnv: false, promptDir: null),
      );
      for (final config in <Map<String, dynamic>>[
        {},
        {'reserveOutputTokens': 128},
      ]) {
        expect(
          () => def.create(config, ctx),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.name,
              'name',
              'maxInputTokens',
            ),
          ),
          reason: '$config',
        );
      }
    });

    test(
      'trimContext(maxInputTokens: n) writes exactly {maxInputTokens: n}',
      () {
        expect(trimContext(maxInputTokens: 500).config, {
          'maxInputTokens': 500,
        });
      },
    );
  });
}
