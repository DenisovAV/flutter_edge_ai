// A conversation's LoRA adapters (ConversationConfig.loraConfig, as Kotlin's
// LoraConfig): what is refused before any native call, what reaches the
// session config, and that a conversation with an adapter has its own native
// conversation where conversations otherwise share one by replay.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:litertlm_dart/internal_io.dart';
import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:litertlm_dart/src/ffi/session_ffi.dart' show SessionSettings;
import 'package:test/test.dart';

import '../litertlm_container_fixture.dart';

/// A client whose conversations are fakes; it keeps the extras each create
/// was given, and can fail the create as a libLiteRtLm without text LoRA
/// does. Its adapter activations fail for the files in [failing], as
/// LiteRT-LM fails an adapter whose tensors do not fit the model.
class _LoraClient extends LiteRtLmFfiClient {
  _LoraClient({this.createError});

  final Object? createError;
  final extras = <ConversationExtras>[];
  final failing = <String>{};

  /// Files whose activation throws a LiteRT-LM error, as a failed create of
  /// a text adapter's conversation does: not an activation failure.
  final throwing = <String>{};

  /// Whether activations throw as a libLiteRtLm without text LoRA does.
  var unsupported = false;

  /// The adapters of each activation, its delay, and what runs while it
  /// runs.
  final activations = <(String?, String?)>[];
  Future<void> activationDelay = Future.value();
  void Function(String path)? duringActivation;

  /// Sessions created, and those deleted.
  var sessions = 0;
  final deletedSessions = <int>[];

  /// What runs inside each create of a conversation or session (after its
  /// adapters activated), and a LiteRT-LM error the create then throws.
  void Function()? duringCreate;
  LiteRtLmNativeException? createFailure;

  /// Conversations created, and how many of them were closed.
  var conversations = 0;
  var closedConversations = 0;

  @override
  Future<({LiteRtLmNativeException error, StackTrace stack})?> activateLora({
    String? loraPath,
    String? audioLoraPath,
    required Sampler sampling,
  }) async {
    activations.add((loraPath, audioLoraPath));
    await activationDelay;
    if (createError case final error?) throw error;
    final path = (loraPath ?? audioLoraPath)!;
    duringActivation?.call(path);
    if (throwing.contains(path)) {
      throw LiteRtLmNativeException('Failed to create conversation for $path');
    }
    if (failing.contains(path)) return _activationFailure(path);
    if (unsupported) {
      // As LiteRT-LM without the text LoRA backport refuses it: the
      // conversation's create fails.
      throw LiteRtLmNativeException('INVALID_ARGUMENT: Lora is not supported.');
    }
    return null;
  }

  /// A failure as the token count reports it, with a stack that names this
  /// function.
  ({LiteRtLmNativeException error, StackTrace stack}) _activationFailure(
    String path,
  ) => (
    error: LiteRtLmNativeException(
      'litert_lm_conversation_get_token_count failed with UNKNOWN: '
      'lora.cc:135 for $path',
    ),
    stack: StackTrace.current,
  );

  @override
  Future<int> createSession(SessionSettings settings) async {
    duringCreate?.call();
    if (createFailure case final failure?) throw failure;
    return ++sessions;
  }

  @override
  Future<void> sessionDelete(int session) async {
    deletedSessions.add(session);
    if (sessionDeleteError case final error?) throw error;
  }

  /// What each session delete throws after it is recorded.
  Object? sessionDeleteError;

  @override
  BundleSampler get bundleSampler => const BundleSampler();

  @override
  Future<LiteRtLmConversationHandle> createConversationHandle({
    String? systemMessage,
    String? toolsJson,
    String? messagesJson,
    required Sampler sampling,
    required bool samplingExplicit,
    int? maxOutputTokens,
    required MediaOrder multimodalOrder,
    Constraint? constraint,
    ConversationExtras extras = ConversationExtras.none,
    required bool filterChannelContent,
  }) async {
    this.extras.add(extras);
    if (createError case final error?) throw error;
    duringCreate?.call();
    if (createFailure case final failure?) throw failure;
    conversations++;
    return _CountedHandle(this);
  }
}

/// A test handle whose close is counted.
final class _CountedHandle extends LiteRtLmConversationHandle {
  _CountedHandle(this.client) : super.forTest(client);

  final _LoraClient client;

  @override
  Future<void> close() async {
    client.closedConversations++;
    await super.close();
  }
}

/// A `.litertlm` whose main model's `decode` signature has the one input
/// [decodeInput].
Uint8List _bundle(String decodeInput) => litertlmContainer([
  (
    type: sectionTfliteModel,
    modelType: 'tf_lite_prefill_decode',
    bytes: buildFlatBuffer(
      FbTable({
        0: FbU32(3), // Model.version
        7: FbTables([
          // SignatureDef: inputs, signature_key, subgraph_index.
          FbTable({
            0: FbTables([
              FbTable({0: FbString(decodeInput), 1: FbU32(0)}),
            ]),
            2: FbString('decode'),
            4: FbU32(0),
          }),
        ]),
      }),
    ),
  ),
]);

void main() {
  late Directory dir;
  late String loraModel;
  late String plainModel;
  late String adapter;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('conversation_lora');
    loraModel = '${dir.path}/lora.litertlm';
    File(loraModel).writeAsBytesSync(_bundle('lora_atten_q_a_prime_weight_0'));
    plainModel = '${dir.path}/plain.litertlm';
    File(plainModel).writeAsBytesSync(_bundle('input_pos'));
    adapter = '${dir.path}/task_lora.tflite';
    File(adapter).writeAsBytesSync([0]);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('LoraConfig needs a path and refuses an empty one', () {
    expect(LoraConfig.new, throwsArgumentError);
    expect(() => LoraConfig(loraPath: ''), throwsArgumentError);
    expect(() => LoraConfig(audioLoraPath: ''), throwsArgumentError);
    expect(LoraConfig(loraPath: 'a'), LoraConfig(loraPath: 'a'));
    expect(
      LoraConfig(loraPath: 'a'),
      isNot(LoraConfig(loraPath: 'a', audioLoraPath: 'b')),
    );
  });

  test('a negative LoRA rank is refused; 0 and null are allowed', () {
    expect(
      () => EngineConfig(modelPath: 'm', loraRank: -1),
      throwsArgumentError,
    );
    expect(
      () => EngineConfig(modelPath: 'm', audioLoraRank: -4),
      throwsArgumentError,
    );
    expect(EngineConfig(modelPath: 'm', loraRank: 0).loraRank, 0);
    expect(EngineConfig(modelPath: 'm', audioLoraRank: 16).audioLoraRank, 16);
  });

  test('the adapters reach the session config, and the conversation has its '
      'own native conversation where conversations share one', () async {
    final client = _LoraClient();
    final engine = engineForTest(
      client,
      backing: OpenSessionBacking.virtual,
      modelPath: loraModel,
      audioBackend: const Backend.cpu(),
    );
    final audio = '${dir.path}/audio_lora.tflite';
    File(audio).writeAsBytesSync([0]);

    final plain = await engine.createConversation();
    expect(conversationHandle(plain), isA<VirtualConversationHandle>());
    final lora = await engine.createConversation(
      ConversationConfig(
        loraConfig: LoraConfig(loraPath: adapter, audioLoraPath: audio),
      ),
    );
    expect(conversationHandle(lora), isA<RecoveringConversationHandle>());
    expect(client.extras, hasLength(1));
    expect(client.extras.single.loraPath, adapter);
    expect(client.extras.single.audioLoraPath, audio);
    await plain.close();
    await lora.close();
  });

  test('a LoRA adapter on GPU_ARTISAN is refused by name before any native '
      'call, also on a model with LoRA inputs', () async {
    final client = _LoraClient()..libraryForTest = LiteRtLmLibrary.gpuArtisan;
    final engine = engineForTest(
      client,
      backing: OpenSessionBacking.virtual,
      modelPath: loraModel,
    );
    await expectLater(
      engine.createConversation(
        ConversationConfig(loraConfig: LoraConfig(loraPath: adapter)),
      ),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          gpuArtisanLoraRefusal,
        ),
      ),
    );
    await expectLater(
      engine.createSession(
        SessionConfig(loraConfig: LoraConfig(loraPath: adapter)),
      ),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          gpuArtisanLoraRefusal,
        ),
      ),
    );
    expect(client.extras, isEmpty);
    final plain = await engine.createConversation();
    await plain.close();
  });

  test('a file that is not there is refused before any native call', () async {
    final client = _LoraClient();
    final engine = engineForTest(
      client,
      modelPath: loraModel,
      audioBackend: const Backend.cpu(),
    );
    for (final config in [
      LoraConfig(loraPath: '${dir.path}/missing.tflite'),
      LoraConfig(loraPath: adapter, audioLoraPath: '${dir.path}/no.tflite'),
    ]) {
      await expectLater(
        engine.createConversation(ConversationConfig(loraConfig: config)),
        throwsA(isA<ArgumentError>()),
      );
    }
    expect(client.extras, isEmpty);
  });

  test('a model without LoRA inputs is refused, because LiteRT-LM would '
      'take the adapter and leave it without effect', () async {
    final client = _LoraClient();
    final engine = engineForTest(
      client,
      modelPath: plainModel,
      audioBackend: const Backend.cpu(),
    );
    await expectLater(
      engine.createConversation(
        ConversationConfig(loraConfig: LoraConfig(loraPath: adapter)),
      ),
      throwsA(
        isA<ArgumentError>().having(
          (e) => '${e.message}',
          'message',
          contains('no LoRA inputs'),
        ),
      ),
    );
    expect(client.extras, isEmpty);
    // The audio encoder's adapter is not checked against the text model.
    final audioOnly = await engine.createConversation(
      ConversationConfig(loraConfig: LoraConfig(audioLoraPath: adapter)),
    );
    expect(client.extras.single.audioLoraPath, adapter);
    await audioOnly.close();
  });

  test('the NPU is refused before any native call', () async {
    final client = _LoraClient();
    final engine = engineForTest(
      client,
      backend: const Backend.npu(),
      modelPath: loraModel,
    );
    await expectLater(
      engine.createConversation(
        ConversationConfig(loraConfig: LoraConfig(loraPath: adapter)),
      ),
      throwsA(isA<UnsupportedError>()),
    );
    expect(client.extras, isEmpty);
  });

  test("a libLiteRtLm without text LoRA (LiteRT-LM's public source) is an "
      'UnsupportedError that names the backport; other failures pass '
      'through', () async {
    final refusing = engineForTest(
      _LoraClient(
        createError: StateError(
          'litert_lm_conversation_create failed with status INVALID_ARGUMENT '
          '(3): INVALID_ARGUMENT: Lora is not supported.',
        ),
      ),
      modelPath: loraModel,
    );
    await expectLater(
      refusing.createConversation(
        ConversationConfig(loraConfig: LoraConfig(loraPath: adapter)),
      ),
      throwsA(
        isA<UnsupportedError>()
            .having(
              (e) => e.message,
              'message',
              allOf(
                contains('section 33'),
                // The native error itself, and where it was thrown.
                contains('INVALID_ARGUMENT (3)'),
              ),
            )
            .having(
              (e) => '${e.stackTrace}',
              'stackTrace',
              // The first native call with the adapter activates it.
              contains('activateLora'),
            ),
      ),
    );
    final failing = engineForTest(
      _LoraClient(createError: StateError('out of memory')),
      modelPath: loraModel,
    );
    await expectLater(
      failing.createConversation(
        ConversationConfig(loraConfig: LoraConfig(loraPath: adapter)),
      ),
      throwsA(isA<StateError>()),
    );
  });

  test('an audio adapter on an engine without an audio encoder is refused '
      'before any native call', () async {
    final client = _LoraClient();
    // No audio encoder loaded.
    final noEncoder = engineForTest(client, modelPath: loraModel);
    await expectLater(
      noEncoder.createConversation(
        ConversationConfig(loraConfig: LoraConfig(audioLoraPath: adapter)),
      ),
      throwsA(
        isA<ArgumentError>()
            .having((e) => e.name, 'name', 'audioLoraPath')
            .having((e) => '${e.message}', 'message', contains('audioBackend')),
      ),
    );
    // An audio backend, but a bundle with no audio encoder section.
    final noSection = engineForTest(
      client,
      modelPath: loraModel,
      audioBackend: const Backend.cpu(),
      bundleInfo: await readBundleInfo(loraModel),
    );
    await expectLater(
      noSection.createConversation(
        ConversationConfig(loraConfig: LoraConfig(audioLoraPath: adapter)),
      ),
      throwsA(
        isA<ArgumentError>().having(
          (e) => '${e.message}',
          'message',
          contains('no audio encoder'),
        ),
      ),
    );
    expect(client.extras, isEmpty);
    // A text adapter alone needs no audio encoder.
    final text = await noEncoder.createConversation(
      ConversationConfig(loraConfig: LoraConfig(loraPath: adapter)),
    );
    expect(client.extras.single.loraPath, adapter);
    await text.close();
  });

  test('a failed read of the LoRA inputs is not kept: the next conversation '
      'reads the file again', () async {
    final client = _LoraClient();
    final later = '${dir.path}/later.litertlm';
    final engine = engineForTest(client, modelPath: later);
    final config = ConversationConfig(
      loraConfig: LoraConfig(loraPath: adapter),
    );
    await expectLater(engine.createConversation(config), throwsA(anything));
    expect(client.extras, isEmpty);
    File(later).writeAsBytesSync(_bundle('lora_atten_q_a_prime_weight_0'));
    final conversation = await engine.createConversation(config);
    expect(client.extras.single.loraPath, adapter);
    await conversation.close();
  });

  /// The refusal of [path] as [name], naming the first failure.
  Matcher refused(String name, String path, String failed) =>
      isA<ArgumentError>()
          .having((e) => e.name, 'name', name)
          .having((e) => e.invalidValue, 'invalidValue', path)
          .having(
            (e) => '${e.message}',
            'message',
            allOf(contains('activation failed'), contains(failed)),
          );

  test('an adapter that fails to activate is refused by every later '
      'conversation and session on the engine, and never created', () async {
    final client = _LoraClient()..failing.add(adapter);
    final engine = engineForTest(client, modelPath: loraModel);
    final config = ConversationConfig(
      loraConfig: LoraConfig(loraPath: adapter),
    );
    await expectLater(
      engine.createConversation(config),
      throwsA(refused('loraPath', adapter, 'lora.cc:135 for $adapter')),
    );
    await expectLater(
      engine.createConversation(config),
      throwsA(refused('loraPath', adapter, 'lora.cc:135 for $adapter')),
    );
    await expectLater(
      engine.createSession(
        SessionConfig(loraConfig: LoraConfig(loraPath: adapter)),
      ),
      throwsA(refused('loraPath', adapter, 'lora.cc:135 for $adapter')),
    );
    // Activated once; no conversation or session with it was created.
    expect(client.activations, [(adapter, null)]);
    expect(client.extras, isEmpty);
    expect(client.sessions, 0);

    // Another spelling of the file is refused (a symbolic link needs a
    // privilege on Windows).
    if (!Platform.isWindows) {
      final link = '${dir.path}/link.tflite';
      Link(link).createSync(adapter);
      await expectLater(
        engine.createConversation(
          ConversationConfig(loraConfig: LoraConfig(loraPath: link)),
        ),
        throwsA(refused('loraPath', link, 'lora.cc:135 for $adapter')),
      );
    }
    // A copy written in the same second is refused where LiteRT-LM may take
    // it for the same file; on Windows a copy has its own creation time and
    // file index, so it is tried.
    final copy = '${dir.path}/copy.tflite';
    File(copy).writeAsBytesSync(File(adapter).readAsBytesSync());
    File(copy).setLastModifiedSync(File(adapter).lastModifiedSync());
    final copyConfig = ConversationConfig(
      loraConfig: LoraConfig(loraPath: copy),
    );
    if (Platform.isWindows) {
      await (await engine.createConversation(copyConfig)).close();
      client.extras.clear();
    } else {
      await expectLater(
        engine.createConversation(copyConfig),
        throwsA(refused('loraPath', copy, 'lora.cc:135 for $adapter')),
      );
    }

    // Another file is activated and created; so is this path once the file
    // is rewritten with another size.
    final other = '${dir.path}/other.tflite';
    File(other).writeAsBytesSync([1, 2]);
    final fine = await engine.createConversation(
      ConversationConfig(loraConfig: LoraConfig(loraPath: other)),
    );
    await fine.close();
    client.failing.remove(adapter);
    File(adapter).writeAsBytesSync([1, 2, 3]);
    final rewritten = await engine.createConversation(config);
    await rewritten.close();
    expect(client.extras.map((e) => e.loraPath), [other, adapter]);
    // A new engine tries the file again.
    client.failing.add(adapter);
    File(adapter).writeAsBytesSync([1, 2, 3, 4]);
    final fresh = engineForTest(client, modelPath: loraModel);
    await expectLater(
      fresh.createConversation(config),
      throwsA(refused('loraPath', adapter, 'lora.cc:135 for $adapter')),
    );
  });

  test('an activated adapter is activated once and stays usable', () async {
    final client = _LoraClient();
    final engine = engineForTest(client, modelPath: loraModel);
    final config = ConversationConfig(
      loraConfig: LoraConfig(loraPath: adapter),
    );
    final a = await engine.createConversation(config);
    final b = await engine.createConversation(config);
    final s = await engine.createSession(
      SessionConfig(loraConfig: LoraConfig(loraPath: adapter)),
    );
    expect(client.activations, [(adapter, null)]);
    expect(client.extras, hasLength(2));
    expect(client.sessions, 1);
    await a.close();
    await b.close();
    await s.close();
  });

  test('concurrent first uses wait for one activation: none is created '
      'before it failed', () async {
    final client = _LoraClient()..failing.add(adapter);
    final gate = Completer<void>();
    client.activationDelay = gate.future;
    final engine = engineForTest(client, modelPath: loraModel);
    final config = ConversationConfig(
      loraConfig: LoraConfig(loraPath: adapter),
    );
    final first = engine.createConversation(config);
    final second = engine.createConversation(config);
    final session = engine.createSession(
      SessionConfig(loraConfig: LoraConfig(loraPath: adapter)),
    );
    await pumpEventQueue();
    gate.complete();
    final matcher = throwsA(
      refused('loraPath', adapter, 'lora.cc:135 for $adapter'),
    );
    await Future.wait([
      expectLater(first, matcher),
      expectLater(second, matcher),
      expectLater(session, matcher),
    ]);
    expect(client.activations, [(adapter, null)]);
    expect(client.extras, isEmpty);
    expect(client.sessions, 0);
  });

  test('each adapter is activated alone: a bad audio adapter is refused by '
      'its own name and the text adapter beside it stays usable', () async {
    final audio = '${dir.path}/audio_lora.tflite';
    File(audio).writeAsBytesSync([0, 1]);
    final client = _LoraClient()..failing.add(audio);
    final engine = engineForTest(
      client,
      modelPath: loraModel,
      audioBackend: const Backend.cpu(),
    );
    await expectLater(
      engine.createConversation(
        ConversationConfig(
          loraConfig: LoraConfig(loraPath: adapter, audioLoraPath: audio),
        ),
      ),
      throwsA(refused('audioLoraPath', audio, 'lora.cc:135 for $audio')),
    );
    expect(client.activations, [(adapter, null), (null, audio)]);
    final text = await engine.createConversation(
      ConversationConfig(loraConfig: LoraConfig(loraPath: adapter)),
    );
    await text.close();
    expect(client.activations, hasLength(2));
    expect(client.extras.single.loraPath, adapter);
  });

  test('an error that is not LiteRT-LM\'s refuses nothing', () async {
    final client = _LoraClient(createError: StateError('engine closing'));
    final engine = engineForTest(client, modelPath: loraModel);
    final config = ConversationConfig(
      loraConfig: LoraConfig(loraPath: adapter),
    );
    await expectLater(engine.createConversation(config), throwsStateError);
    await expectLater(engine.createConversation(config), throwsStateError);
    expect(client.activations, hasLength(2));
  });

  test('a refusal keeps the failure\'s stack', () async {
    final client = _LoraClient()..failing.add(adapter);
    final engine = engineForTest(client, modelPath: loraModel);
    final config = ConversationConfig(
      loraConfig: LoraConfig(loraPath: adapter),
    );
    try {
      await engine.createConversation(config);
      fail('not refused');
    } on ArgumentError catch (_, stack) {
      expect('$stack', contains('_activationFailure'));
    }
  });

  test('a LiteRT-LM error thrown by the activation (a failed create of a '
      'text adapter\'s conversation) refuses nothing', () async {
    final client = _LoraClient()..throwing.add(adapter);
    final engine = engineForTest(client, modelPath: loraModel);
    final config = ConversationConfig(
      loraConfig: LoraConfig(loraPath: adapter),
    );
    final created = throwsA(
      isA<LiteRtLmNativeException>().having(
        (e) => '$e',
        'message',
        contains('Failed to create conversation for $adapter'),
      ),
    );
    await expectLater(engine.createConversation(config), created);
    await expectLater(engine.createConversation(config), created);
    expect(client.activations, hasLength(2));
    client.throwing.clear();
    await (await engine.createConversation(config)).close();
    expect(client.extras, hasLength(1));
  });

  test('a file refused as an audio adapter is still tried as a text '
      'adapter', () async {
    final client = _LoraClient()..failing.add(adapter);
    final engine = engineForTest(
      client,
      modelPath: loraModel,
      audioBackend: const Backend.cpu(),
    );
    await expectLater(
      engine.createConversation(
        ConversationConfig(loraConfig: LoraConfig(audioLoraPath: adapter)),
      ),
      throwsA(refused('audioLoraPath', adapter, 'lora.cc:135 for $adapter')),
    );
    client.failing.clear();
    await (await engine.createConversation(
      ConversationConfig(loraConfig: LoraConfig(loraPath: adapter)),
    )).close();
    expect(client.activations, [(null, adapter), (adapter, null)]);
  });

  test('a file that changes while it is activated is refused, and tried '
      'again once it is stable', () async {
    final client = _LoraClient();
    final engine = engineForTest(client, modelPath: loraModel);
    final config = ConversationConfig(
      loraConfig: LoraConfig(loraPath: adapter),
    );
    client.duringActivation = (path) =>
        File(path).writeAsBytesSync([...File(path).readAsBytesSync(), 9]);
    await expectLater(
      engine.createConversation(config),
      throwsA(
        isA<ArgumentError>()
            .having((e) => e.name, 'name', 'loraPath')
            .having((e) => '${e.message}', 'message', contains('changed')),
      ),
    );
    expect(client.extras, isEmpty);
    client.duringActivation = null;
    await (await engine.createConversation(config)).close();
    expect(client.activations, hasLength(2));
    expect(client.extras, hasLength(1));
  });

  test('an adapter that changes while the next one is activated is read '
      'again before the create and refused', () async {
    final audio = '${dir.path}/audio_lora.tflite';
    File(audio).writeAsBytesSync([0, 1]);
    final client = _LoraClient();
    final engine = engineForTest(
      client,
      modelPath: loraModel,
      audioBackend: const Backend.cpu(),
    );
    client.duringActivation = (path) {
      if (path == audio) {
        File(adapter).writeAsBytesSync([...File(adapter).readAsBytesSync(), 9]);
      }
    };
    await expectLater(
      engine.createConversation(
        ConversationConfig(
          loraConfig: LoraConfig(loraPath: adapter, audioLoraPath: audio),
        ),
      ),
      throwsA(
        isA<ArgumentError>()
            .having((e) => e.name, 'name', 'loraPath')
            .having((e) => '${e.message}', 'message', contains('changed')),
      ),
    );
    expect(client.extras, isEmpty);
  });

  test('a file that changes while it fails to activate is refused as it '
      'was and as it is', () async {
    final client = _LoraClient()..failing.add(adapter);
    final engine = engineForTest(client, modelPath: loraModel);
    final before = File(adapter).statSync();
    client.duringActivation = (path) {
      File(path).writeAsBytesSync([...File(path).readAsBytesSync(), 9]);
      File(
        path,
      ).setLastModifiedSync(before.modified.add(const Duration(seconds: 5)));
    };
    final config = ConversationConfig(
      loraConfig: LoraConfig(loraPath: adapter),
    );
    await expectLater(
      engine.createConversation(config),
      throwsA(refused('loraPath', adapter, 'lora.cc:135 for $adapter')),
    );
    client
      ..duringActivation = null
      ..failing.clear();
    // The file as it is now was refused too, without a second activation.
    await expectLater(
      engine.createConversation(config),
      throwsA(refused('loraPath', adapter, 'lora.cc:135 for $adapter')),
    );
    expect(client.activations, hasLength(1));
  });

  test('an activation that fails as a libLiteRtLm without text LoRA does is '
      'an UnsupportedError saying so, and refuses nothing', () async {
    final client = _LoraClient()..unsupported = true;
    final engine = engineForTest(client, modelPath: loraModel);
    final config = ConversationConfig(
      loraConfig: LoraConfig(loraPath: adapter),
    );
    final unsupported = throwsA(
      isA<UnsupportedError>().having(
        (e) => '${e.message}',
        'message',
        contains('without the text LoRA backport'),
      ),
    );
    await expectLater(engine.createConversation(config), unsupported);
    await expectLater(engine.createConversation(config), unsupported);
    expect(client.activations, hasLength(2));
  });

  group('the file read again after the create', () {
    Matcher createFailed(String name, String path) => isA<ArgumentError>()
        .having((e) => e.name, 'name', name)
        .having((e) => e.invalidValue, 'invalidValue', path)
        .having(
          (e) => '${e.message}',
          'message',
          allOf(
            contains('changed while this engine opened it'),
            contains('Failed to create session'),
          ),
        );
    Matcher changed(String name) => isA<ArgumentError>()
        .having((e) => e.name, 'name', name)
        .having((e) => '${e.message}', 'message', contains('changed'));
    void grow(String path) =>
        File(path).writeAsBytesSync([...File(path).readAsBytesSync(), 9]);

    test('a file that changes during the create is refused for this call, '
        'and what the create made is deleted before any use', () async {
      final client = _LoraClient();
      final engine = engineForTest(client, modelPath: loraModel);
      final lora = LoraConfig(loraPath: adapter);
      client.duringCreate = () => grow(adapter);
      await expectLater(
        engine.createConversation(ConversationConfig(loraConfig: lora)),
        throwsA(changed('loraPath')),
      );
      expect(client.conversations, 1);
      expect(client.closedConversations, 1);
      await expectLater(
        engine.createSession(SessionConfig(loraConfig: lora)),
        throwsA(changed('loraPath')),
      );
      expect(client.deletedSessions, [1]);
      // The next call activates the file as it is then.
      client.duringCreate = null;
      await (await engine.createConversation(
        ConversationConfig(loraConfig: lora),
      )).close();
      expect(client.activations, hasLength(3));
    });

    test('a create that fails with a LiteRT-LM error on a file that changed '
        'refuses the file as it is now; on an unchanged file it refuses '
        'nothing', () async {
      final client = _LoraClient()
        ..createFailure = LiteRtLmNativeException('Failed to create session');
      final engine = engineForTest(client, modelPath: loraModel);
      final lora = LoraConfig(loraPath: adapter);
      // Unchanged: LiteRT-LM's own error, and the next call creates.
      await expectLater(
        engine.createSession(SessionConfig(loraConfig: lora)),
        throwsA(
          isA<LiteRtLmNativeException>().having(
            (e) => '$e',
            'text',
            contains('Failed to create session'),
          ),
        ),
      );
      client.duringCreate = () => grow(adapter);
      await expectLater(
        engine.createSession(SessionConfig(loraConfig: lora)),
        throwsA(createFailed('loraPath', adapter)),
      );
      client
        ..duringCreate = null
        ..createFailure = null;
      final activations = client.activations.length;
      await expectLater(
        engine.createConversation(ConversationConfig(loraConfig: lora)),
        throwsA(refused('loraPath', adapter, 'Failed to create session')),
      );
      expect(client.activations, hasLength(activations));
      expect(client.sessions, 0);
    });

    test('a file rewritten with the same size in the same second after it '
        'activated is refused: LiteRT-LM would run the old weights', () async {
      final client = _LoraClient();
      final engine = engineForTest(client, modelPath: loraModel);
      final config = ConversationConfig(
        loraConfig: LoraConfig(loraPath: adapter),
      );
      final second = DateTime.fromMillisecondsSinceEpoch(
        DateTime.now().millisecondsSinceEpoch ~/ 1000 * 1000 - 60000,
      );
      File(adapter).setLastModifiedSync(second);
      await (await engine.createConversation(config)).close();
      File(adapter).writeAsBytesSync([7]);
      File(
        adapter,
      ).setLastModifiedSync(second.add(const Duration(milliseconds: 500)));
      await expectLater(
        engine.createConversation(config),
        throwsA(
          isA<ArgumentError>()
              .having((e) => e.name, 'name', 'loraPath')
              .having((e) => '${e.message}', 'message', contains('rewritten')),
        ),
      );
      expect(client.activations, hasLength(1));
    });

    test('a same-size rewrite in a later second is activated again, except '
        'on Windows, where LiteRT-LM tells the file by its index', () async {
      final client = _LoraClient();
      final engine = engineForTest(client, modelPath: loraModel);
      final config = ConversationConfig(
        loraConfig: LoraConfig(loraPath: adapter),
      );
      final second = DateTime.fromMillisecondsSinceEpoch(
        DateTime.now().millisecondsSinceEpoch ~/ 1000 * 1000 - 60000,
      );
      File(adapter).setLastModifiedSync(second);
      await (await engine.createConversation(config)).close();
      File(adapter).writeAsBytesSync([7]);
      File(adapter).setLastModifiedSync(second.add(const Duration(seconds: 1)));
      if (Platform.isWindows) {
        await expectLater(
          engine.createConversation(config),
          throwsA(
            isA<ArgumentError>()
                .having((e) => e.name, 'name', 'loraPath')
                .having(
                  (e) => '${e.message}',
                  'message',
                  contains('rewritten'),
                ),
          ),
        );
        expect(client.activations, hasLength(1));
      } else {
        await (await engine.createConversation(config)).close();
        expect(client.activations, hasLength(2));
      }
    });

    test('a create that fails with a LiteRT-LM error refuses every adapter '
        'that changed, audio and text', () async {
      final audio = '${dir.path}/audio_lora.tflite';
      File(audio).writeAsBytesSync([0, 1]);
      final client = _LoraClient()
        ..createFailure = LiteRtLmNativeException('Failed to create session');
      final engine = engineForTest(
        client,
        modelPath: loraModel,
        audioBackend: const Backend.cpu(),
      );
      client.duringCreate = () {
        grow(adapter);
        grow(audio);
      };
      await expectLater(
        engine.createSession(
          SessionConfig(
            loraConfig: LoraConfig(loraPath: adapter, audioLoraPath: audio),
          ),
        ),
        throwsA(createFailed('loraPath', adapter)),
      );
      client
        ..duringCreate = null
        ..createFailure = null;
      final activations = client.activations.length;
      await expectLater(
        engine.createSession(
          SessionConfig(loraConfig: LoraConfig(audioLoraPath: audio)),
        ),
        throwsA(refused('audioLoraPath', audio, 'Failed to create session')),
      );
      expect(client.activations, hasLength(activations));
    });

    test('a create that fails with an error that is not LiteRT-LM\'s on a '
        'changed file refuses nothing', () async {
      final client = _LoraClient();
      final engine = engineForTest(client, modelPath: loraModel);
      final lora = LoraConfig(loraPath: adapter);
      client.duringCreate = () {
        grow(adapter);
        throw StateError('closing');
      };
      await expectLater(
        engine.createSession(SessionConfig(loraConfig: lora)),
        throwsA(isA<StateError>()),
      );
      client.duringCreate = null;
      final s = await engine.createSession(SessionConfig(loraConfig: lora));
      await s.close();
      expect(client.activations, hasLength(2));
    });

    test('a file gone after the create is refused for this call and what the '
        'create made is deleted', () async {
      final client = _LoraClient();
      final engine = engineForTest(client, modelPath: loraModel);
      client.duringCreate = () => File(adapter).deleteSync();
      await expectLater(
        engine.createSession(
          SessionConfig(loraConfig: LoraConfig(loraPath: adapter)),
        ),
        throwsA(changed('loraPath')),
      );
      expect(client.deletedSessions, [1]);
    });

    test('a delete that fails after a change is printed and the change is '
        'still the error', () async {
      final client = _LoraClient()..sessionDeleteError = StateError('busy');
      final engine = engineForTest(client, modelPath: loraModel);
      client.duringCreate = () => grow(adapter);
      final printed = <String>[];
      await runZoned(
        () => expectLater(
          engine.createSession(
            SessionConfig(loraConfig: LoraConfig(loraPath: adapter)),
          ),
          throwsA(changed('loraPath')),
        ),
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) {
            if (line.contains('WARNING')) {
              printed.add(line);
            } else {
              parent.print(zone, line);
            }
          },
        ),
      );
      expect(printed, [allOf(contains(adapter), contains('busy'))]);
    });
  });
}
