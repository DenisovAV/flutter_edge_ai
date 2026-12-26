// A LoRA adapter that LiteRT-LM loads but cannot activate, on a real model
// (opt-in):
//
//   LORA_BASE_LITERTLM        a model exported with LoRA input signatures
//   LORA_BAD_ADAPTER          an adapter for it whose tensors do not fit the
//                             model's LoRA inputs (LoRA::Init fails its size
//                             check)
//   LORA_GOOD_ADAPTER         an adapter that fits
//   LORA_AUDIO_BASE_LITERTLM  optional: a model with an audio encoder
//   LORA_BAD_AUDIO_ADAPTER    optional: a file that is no audio adapter for it
//   LORA_BACKEND              optional: `gpu` runs the engine on the GPU,
//                             else CPU
//
// LiteRT-LM's LoraManager::UseLoRA moves the adapter's data into LoRA::Create
// and leaves an empty entry behind when Init fails; the ResourceManager
// already recorded the file under its id, so the next conversation or session
// on the same file activates the empty entry and dereferences a null pointer.
// The engine activates an adapter once before its first use and refuses a
// file that failed. Each case runs on a fresh engine; a crash kills the test
// process. A variable set to a missing file fails the first test, naming it,
// and skips the cases that need it. The engine runs at 1024 tokens; replies
// are greedy where two are compared.
@TestOn('vm')
library;

import 'dart:io';

import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:test/test.dart';

/// The variable's value, or null when it is not set.
String? _env(String name) {
  final value = Platform.environment[name];
  return value != null && value.isNotEmpty ? value : null;
}

void main() {
  final model = _env('LORA_BASE_LITERTLM');
  final bad = _env('LORA_BAD_ADAPTER');
  final good = _env('LORA_GOOD_ADAPTER');
  final audioModel = _env('LORA_AUDIO_BASE_LITERTLM');
  final badAudio = _env('LORA_BAD_AUDIO_ADAPTER');
  List<String> missingOf(List<(String, String?)> files) => [
    for (final (name, path) in files)
      if (path != null && !File(path).existsSync()) '$name=$path',
  ];
  final missingText = missingOf([
    ('LORA_BASE_LITERTLM', model),
    ('LORA_BAD_ADAPTER', bad),
    ('LORA_GOOD_ADAPTER', good),
  ]);
  final missingAudio = missingOf([
    ('LORA_AUDIO_BASE_LITERTLM', audioModel),
    ('LORA_BAD_AUDIO_ADAPTER', badAudio),
  ]);
  final missing = [...missingText, ...missingAudio];
  final skip = model == null || bad == null || good == null
      ? 'LORA_BASE_LITERTLM, LORA_BAD_ADAPTER and LORA_GOOD_ADAPTER are not '
            'set'
      : missingText.isNotEmpty
      ? 'missing: ${missingText.join(', ')}'
      : null;
  final audioSkip = audioModel == null || badAudio == null
      ? 'LORA_AUDIO_BASE_LITERTLM and LORA_BAD_AUDIO_ADAPTER are not set'
      : missingAudio.isNotEmpty
      ? 'missing: ${missingAudio.join(', ')}'
      : null;
  final backend = Platform.environment['LORA_BACKEND'] == 'gpu'
      ? const Backend.gpu()
      : const Backend.cpu();
  final greedy = SamplerConfig(topK: 1, topP: 1, temperature: 0);

  test('every file a variable names exists', () {
    expect(missing, isEmpty, reason: 'no such file: ${missing.join(', ')}');
  });

  Future<Engine> engine() async {
    final e = await Engine.create(
      EngineConfig(modelPath: model!, backend: backend, maxNumTokens: 1024),
    );
    addTearDown(e.close);
    return e;
  }

  Future<Conversation> open(Engine e, String adapter) => e.createConversation(
    ConversationConfig(
      maxOutputTokens: 8,
      loraConfig: LoraConfig(loraPath: adapter),
    ),
  );

  Future<Session> session(Engine e, String adapter) => e.createSession(
    SessionConfig(
      maxOutputTokens: 8,
      loraConfig: LoraConfig(loraPath: adapter),
    ),
  );

  Future<String> ask(Conversation c) async =>
      (await c.sendMessage(Message.user('Say hi'))).text;

  /// The refusal of [path], naming LiteRT-LM's failure to activate the
  /// adapter (LoRA::Init's size check, lora.cc).
  Matcher refused(String path) => throwsA(
    isA<ArgumentError>()
        .having((e) => e.name, 'name', 'loraPath')
        .having((e) => e.invalidValue, 'invalidValue', path)
        .having(
          (e) => '${e.message}',
          'message',
          allOf(contains('activation failed'), contains('lora.cc')),
        ),
  );

  test('a bad adapter is refused at the first conversation and at every '
      'later one, not a crash', () async {
    final e = await engine();
    await expectLater(open(e, bad!), refused(bad));
    await expectLater(open(e, bad), refused(bad));
    await expectLater(session(e, bad), refused(bad));
  }, skip: skip);

  test(
    'a bad adapter refused at a session is refused at a conversation',
    () async {
      final e = await engine();
      await expectLater(session(e, bad!), refused(bad));
      await expectLater(session(e, bad), refused(bad));
      await expectLater(open(e, bad), refused(bad));
    },
    skip: skip,
  );

  test('concurrent first uses of a bad adapter are all refused', () async {
    final e = await engine();
    await Future.wait([
      expectLater(open(e, bad!), refused(bad)),
      expectLater(open(e, bad), refused(bad)),
      expectLater(session(e, bad), refused(bad)),
    ]);
  }, skip: skip);

  test(
    'a bad adapter renamed is refused: LiteRT-LM tells it by its inode',
    () async {
      final e = await engine();
      final dir = Directory.systemTemp.createTempSync('lora_alias');
      addTearDown(() => dir.deleteSync(recursive: true));
      final first = '${dir.path}/first.tflite';
      File(bad!).copySync(first);
      await expectLater(open(e, first), refused(first));
      final renamed = File(first).renameSync('${dir.path}/renamed.tflite').path;
      await expectLater(open(e, renamed), refused(renamed));
    },
    skip: skip,
  );

  test('a good adapter runs after a bad one failed, in conversations and '
      'sessions', () async {
    final e = await engine();
    await expectLater(open(e, bad!), refused(bad));
    for (var i = 0; i < 2; i++) {
      final c = await open(e, good!);
      expect(await ask(c), isNotEmpty);
      await c.close();
    }
    final s = await session(e, good!);
    expect(await s.generateContent([InputData.text('Say hi')]), isNotEmpty);
    await s.close();
  }, skip: skip);

  /// Two greedy turns of a conversation without an adapter on [e]; [between]
  /// runs after the first.
  Future<List<String>> twoTurns(
    Engine e, [
    Future<void> Function()? between,
  ]) async {
    final c = await e.createConversation(
      ConversationConfig(maxOutputTokens: 32, samplerConfig: greedy),
    );
    final first = (await c.sendMessage(Message.user('Name a color'))).text;
    await between?.call();
    final second = (await c.sendMessage(Message.user('Name a fruit'))).text;
    await c.close();
    return [first, second];
  }

  test('an open conversation without an adapter answers the same after a bad '
      'adapter was refused', () async {
    // On an engine of its own, closed before the next is created.
    final first = await Engine.create(
      EngineConfig(modelPath: model!, backend: backend, maxNumTokens: 1024),
    );
    final List<String> reference;
    try {
      reference = await twoTurns(first);
    } finally {
      await first.close();
    }
    final e = await engine();
    final turns = await twoTurns(
      e,
      () => expectLater(open(e, bad!), refused(bad)),
    );
    expect(reference.first, isNotEmpty);
    expect(turns, reference);
  }, skip: skip);

  test('the good adapter changes the reply', () async {
    final e = await engine();
    Future<String> reply(LoraConfig? lora) async {
      final c = await e.createConversation(
        ConversationConfig(
          maxOutputTokens: 32,
          samplerConfig: greedy,
          loraConfig: lora,
        ),
      );
      final text = (await c.sendMessage(Message.user('Say hi'))).text;
      await c.close();
      return text;
    }

    final base = await reply(null);
    final adapted = await reply(LoraConfig(loraPath: good!));
    expect(adapted, isNotEmpty);
    expect(adapted, isNot(base));
    // The adapter belongs to its conversation: the base weights answer after.
    expect(await reply(null), base);
  }, skip: skip);

  test('an audio adapter that fails to activate is refused at the first '
      'conversation and at every later one, not a crash', () async {
    final e = await Engine.create(
      EngineConfig(
        modelPath: audioModel!,
        backend: backend,
        audioBackend: const Backend.cpu(),
        maxNumTokens: 1024,
      ),
    );
    addTearDown(e.close);
    final config = ConversationConfig(
      maxOutputTokens: 8,
      loraConfig: LoraConfig(audioLoraPath: badAudio),
    );
    final refusedAudio = throwsA(
      isA<ArgumentError>()
          .having((e) => e.name, 'name', 'audioLoraPath')
          .having((e) => e.invalidValue, 'invalidValue', badAudio)
          .having(
            (e) => '${e.message}',
            'message',
            allOf(
              contains('activation failed'),
              contains('Failed to create conversation'),
              contains('lora.cc'),
            ),
          ),
    );
    await expectLater(e.createConversation(config), refusedAudio);
    await expectLater(e.createConversation(config), refusedAudio);
    await expectLater(
      e.createSession(
        SessionConfig(loraConfig: LoraConfig(audioLoraPath: badAudio)),
      ),
      refusedAudio,
    );
  }, skip: audioSkip);
}
