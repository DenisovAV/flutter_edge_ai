// The turn after a reply with a thought, on a model whose template drops
// earlier thoughts unless `preserve_thinking` is set (opt-in, a real model).
//
//   LITERTLM_PRESERVE_MODEL    litert-community's LFM2.5-230M .litertlm
//   LITERTLM_PRESERVE_BACKEND  cpu (default) or gpu
//
// LFM2.5-230M seldom thinks on its own, so a regex response format makes each
// reply open with a thought. Without the conversation's default
// `preserve_thinking: true` the second send failed with LiteRT-LM's INTERNAL
// "The new rendered template string does not start with the previous
// rendered template string" (preserve_thinking.dart). Prints each reply, for
// the record.
@TestOn('vm')
library;

import 'dart:io';

import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:test/test.dart';

String? _file(String name) {
  final value = Platform.environment[name];
  return value != null && value.isNotEmpty && File(value).existsSync()
      ? value
      : null;
}

const _thought = r'<think>[a-z]{3,30}</think>[A-Za-z0-9 .]{1,40}';
const _questions = [
  'What is the capital of France?',
  'And of Italy?',
  'And of Spain?',
];

void main() {
  final model = _file('LITERTLM_PRESERVE_MODEL');
  final gpu = Platform.environment['LITERTLM_PRESERVE_BACKEND'] == 'gpu';
  final tag =
      '${model?.split(Platform.pathSeparator).last} ${gpu ? 'gpu' : 'cpu'}';
  final skip = model == null ? 'LITERTLM_PRESERVE_MODEL' : null;

  Engine? opened;
  setUpAll(() async {
    if (model == null) return;
    opened = await Engine.create(
      EngineConfig(
        modelPath: model,
        backend: gpu ? const Backend.gpu() : const Backend.cpu(),
      ),
    );
  });
  tearDownAll(() async => opened?.close());

  Future<Conversation> open({Map<String, Object?> extraContext = const {}}) =>
      opened!.createConversation(
        ConversationConfig(
          samplerConfig: SamplerConfig(topK: 1, topP: 1, temperature: 0),
          maxOutputTokens: 64,
          responseFormat: ResponseFormat.regex(_thought),
          extraContext: extraContext,
        ),
      );

  Future<({String thought, String text})> send(
    Conversation c,
    String question, {
    Map<String, Object?>? extraContext,
  }) async {
    final thought = StringBuffer();
    final text = StringBuffer();
    await for (final m in c.sendMessageStream(
      Message.user(question),
      extraContext: extraContext,
    )) {
      thought.write(m.channels['thought'] ?? '');
      text.write(m.text);
    }
    print('[$tag] "$question" thought="$thought" reply="$text"');
    return (thought: '$thought', text: '$text');
  }

  test('every turn after a thought is answered', () async {
    final c = await open();
    try {
      for (final q in _questions) {
        final reply = await send(c, q);
        expect(reply.thought, isNotEmpty, reason: q);
        expect(reply.text, isNotEmpty, reason: q);
      }
    } finally {
      await c.close();
    }
  }, skip: skip);

  test('a render after a thought works', () async {
    final c = await open();
    try {
      expect((await send(c, _questions[0])).thought, isNotEmpty);
      final rendered = await c.renderMessageIntoString(
        Message.user(_questions[1]),
      );
      print('[$tag] render: ${rendered.replaceAll('\n', r'\n')}');
      expect(rendered, contains(_questions[1]));
    } finally {
      await c.close();
    }
  }, skip: skip);

  test('a clone after a thought answers, and so does its source', () async {
    final source = await open();
    Conversation? copy;
    try {
      expect((await send(source, _questions[0])).thought, isNotEmpty);
      // On LFM2 (linear attention state) a clone replays the visible
      // history, which holds no thought: the copy's send passes either way,
      // the source's is the one the default decides.
      copy = await source.clone();
      expect((await send(copy, _questions[1])).thought, isNotEmpty);
      expect((await send(source, _questions[2])).thought, isNotEmpty);
    } finally {
      await copy?.close();
      await source.close();
    }
  }, skip: skip);

  test('the first render is the same with the default as without', () async {
    final withDefault = await open();
    final without = await open(
      extraContext: const {'preserve_thinking': false},
    );
    try {
      final message = Message.user(_questions[0]);
      expect(
        await withDefault.renderMessageIntoString(message),
        await without.renderMessageIntoString(message),
      );
    } finally {
      await withDefault.close();
      await without.close();
    }
  }, skip: skip);

  test("a send's own false still fails the turn after a thought", () async {
    final c = await open();
    try {
      await send(c, _questions[0]);
      await expectLater(
        send(
          c,
          _questions[1],
          extraContext: const {'preserve_thinking': false},
        ),
        throwsA(
          isA<TurnFailedException>().having(
            (e) => '$e',
            'message',
            contains('does not start with the previous rendered template'),
          ),
        ),
      );
    } finally {
      await c.close();
    }
  }, skip: skip);
}
