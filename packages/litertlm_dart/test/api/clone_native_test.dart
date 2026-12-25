// A cloned conversation and its source answer independently of each other
// (opt-in, a real model).
//
//   LITERTLM_CLONE_MODEL    a .litertlm chat model
//   LITERTLM_CLONE_BACKEND  cpu (default) or gpu
//   LITERTLM_CLONE_CACHE    the engine's cache directory
//
// One turn, then a clone; the copy answers a question about the turn, then
// the source answers the same question. Greedy, so each reply must equal
// the reply a conversation that was never cloned gives to the same history.
// On a model with linear attention state (Qwen3.5, LFM2) LiteRT-LM's native
// clone left the source answering nothing or a control token after the
// copy's turn; there a clone replays the history into a new conversation.
// Prints each reply, for the record.
@TestOn('vm')
library;

import 'dart:io';

import 'package:litertlm_dart/internal_io.dart';
import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:test/test.dart';

String? _file(String name) {
  final value = Platform.environment[name];
  return value != null && value.isNotEmpty && File(value).existsSync()
      ? value
      : null;
}

const _remember = 'Remember the number 851. Reply with OK.';
const _recall =
    'What number did I ask you to remember? Answer with the number only.';

void main() {
  final model = _file('LITERTLM_CLONE_MODEL');
  final gpu = Platform.environment['LITERTLM_CLONE_BACKEND'] == 'gpu';
  final tag =
      '${model?.split(Platform.pathSeparator).last} ${gpu ? 'gpu' : 'cpu'}';
  final skip = model == null ? 'LITERTLM_CLONE_MODEL' : null;

  Engine? opened;
  setUpAll(() async {
    if (model == null) return;
    opened = await Engine.create(
      EngineConfig(
        modelPath: model,
        backend: gpu ? const Backend.gpu() : const Backend.cpu(),
        maxNumTokens: 2048,
        cacheDir: Platform.environment['LITERTLM_CLONE_CACHE'],
      ),
    );
  });
  tearDownAll(() async => opened?.close());

  Future<Conversation> conversation() async {
    final c = await opened!.createConversation(
      ConversationConfig(
        samplerConfig: SamplerConfig(topK: 1, topP: 1, temperature: 0),
        maxOutputTokens: 48,
      ),
    );
    addTearDown(c.close);
    return c;
  }

  Future<Conversation> cloneOf(Conversation c) async {
    final copy = await c.clone();
    addTearDown(copy.close);
    return copy;
  }

  Future<String> say(Conversation c, String text) async =>
      (await c.sendMessage(Message.user(text))).text;

  void check(String what, String reply, String expected) {
    print('[clone $tag] $what: ${reply.replaceAll('\n', r'\n')}');
    expect(reply.replaceAll(',', ''), contains('851'), reason: what);
    expect(reply, isNot(contains('<|')), reason: what);
    expect(reply, isNot(contains('</think>')), reason: what);
    expect(reply, expected, reason: '$what: as a conversation never cloned');
  }

  test('the copy, then the original', skip: skip, () async {
    print('[clone $tag] backing ${engineConversationBacking(opened!).name}');
    final control = await conversation();
    await say(control, _remember);
    final expected = await say(control, _recall);
    await control.close();

    final original = await conversation();
    await say(original, _remember);
    final copy = await cloneOf(original);
    final fromCopy = await say(copy, _recall);
    final fromOriginal = await say(original, _recall);
    check('copy', fromCopy, expected);
    check('original', fromOriginal, expected);
  });

  test('the original, then the copy', skip: skip, () async {
    print('[clone $tag] backing ${engineConversationBacking(opened!).name}');
    final control = await conversation();
    await say(control, _remember);
    final expected = await say(control, _recall);
    await control.close();

    final original = await conversation();
    await say(original, _remember);
    final copy = await cloneOf(original);
    final fromOriginal = await say(original, _recall);
    final fromCopy = await say(copy, _recall);
    check('original', fromOriginal, expected);
    check('copy', fromCopy, expected);
  });
}
