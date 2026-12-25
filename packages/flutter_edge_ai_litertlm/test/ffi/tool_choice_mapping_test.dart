// Core's tool choice on a model whose tools LiteRT-LM renders (Gemma 4,
// FunctionGemma): none opens the conversation without the tools; required
// goes with each user turn as litertlm_dart's per-message ToolChoice, never
// with the turn answering tool results.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_litertlm/src/adapter/ffi_inference_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/internal_io.dart' hide ActivationDataType;
import 'package:litertlm_dart/litertlm_dart.dart' as lm;

import 'ffi_test_support.dart';

const _tools = [
  Tool(
    name: 'get_weather',
    description: 'The weather',
    parameters: {
      'type': 'object',
      'properties': {
        'city': {'type': 'string'},
      },
    },
  ),
];

/// A client whose conversations are fakes.
class _Client extends LiteRtLmFfiClient {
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
    required bool filterChannelContent,
    ConversationExtras extras = ConversationExtras.none,
  }) async => LiteRtLmConversationHandle.forTest(this);
}

FfiInferenceModel _model(
  ModelType modelType, {
  String? toolChoiceRefusal,
  bool bundleNativeTools = false,
}) {
  final model = ffiModelForClient(
    ffiClient: _Client(),
    maxTokens: 1024,
    modelType: modelType,
    activeBackend: PreferredBackend.cpu,
    openSessionBacking: OpenSessionBacking.native,
    toolChoiceRefusal: toolChoiceRefusal,
    bundleNativeTools: bundleNativeTools,
    onClose: () {},
  );
  addTearDown(model.close);
  return model;
}

Future<FfiInferenceModelSession> _open(
  ModelType modelType,
  ToolChoice choice,
) async {
  final session =
      await _model(
            modelType,
          ).openEngineSession(SessionRequest(tools: _tools, toolChoice: choice))
          as FfiInferenceModelSession;
  addTearDown(session.close);
  return session;
}

/// Records the role and the tool choice of each send; no native code.
class _ChoiceRecordingHandle implements ConversationHandle {
  _ChoiceRecordingHandle({this.failWith});

  /// Every send fails with this, when set, before anything streams.
  final Object? failWith;

  final sends = <({String role, String? choice})>[];

  @override
  Future<int?> tokenCount(String text) async => null;

  @override
  Stream<String> chat(
    String text, {
    List<Uint8List>? imageBytes,
    Uint8List? audioBytes,
    bool enableThinking = false,
  }) => throw UnimplementedError();

  @override
  Stream<String> chatRaw(
    String text, {
    List<Uint8List>? imageBytes,
    Uint8List? audioBytes,
    bool enableThinking = false,
  }) => throw UnimplementedError();

  @override
  Stream<String> chatRawMessage(
    String messageJson, {
    bool enableThinking = false,
    SendOptions options = SendOptions.none,
  }) async* {
    sends.add((
      role: sentMessage(messageJson).role,
      choice: options.toolChoiceJson,
    ));
    if (failWith case final error?) throw error;
    yield '{"role":"assistant","content":[{"type":"text","text":"ok"}]}';
  }

  @override
  void cancelGeneration() {}

  @override
  Future<StoppedTurnRewind> rewindStoppedTurn(
    Map<String, Object?>? partialReply,
  ) async => StoppedTurnRewind.unsupported;

  @override
  BenchmarkInfo getSessionMetrics() => const BenchmarkInfo();

  @override
  NativeBenchmark? getNativeBenchmark() => null;

  @override
  NativeLastTurnEnd? get lastTurnEnd => null;

  @override
  int? get lastTurnCode => null;

  @override
  Future<void> close() async {}
}

// startTurnWith and supportsVideoFrames are core's to call.
// ignore_for_file: invalid_use_of_protected_member

void main() {
  test('auto: the tools, no choice on the turns', () async {
    final session = await _open(ModelType.gemma4, ToolChoice.auto);
    expect(conversationConfig(session.conversation).tools, hasLength(1));
    expect(session.declaresTools, isTrue);
    expect(session.userTurnToolChoice, isNull);
  });

  test(
    'required: the tools, and ToolChoice.required on each user turn',
    () async {
      final session = await _open(ModelType.gemma4, ToolChoice.required);
      expect(conversationConfig(session.conversation).tools, hasLength(1));
      expect(session.userTurnToolChoice, same(lm.ToolChoice.required));
    },
  );

  test('required on FunctionGemma: the same native choice', () async {
    final session = await _open(ModelType.functionGemma, ToolChoice.required);
    expect(session.userTurnToolChoice, same(lm.ToolChoice.required));
  });

  test('none: the conversation gets no tools at all, and a tool response '
      'goes as user text', () async {
    final opened = await _open(ModelType.gemma4, ToolChoice.none);
    final tools = conversationConfig(opened.conversation).tools;
    expect(tools, isEmpty);
    expect(opened.declaresTools, isFalse);
    expect(opened.userTurnToolChoice, isNull);
    // The same session over a handle that records what it sends.
    final handle = _ChoiceRecordingHandle();
    final session = ffiSessionForHandle(
      handle: handle,
      modelType: ModelType.gemma4,
      fileType: ModelFileType.litertlm,
      supportImage: false,
      supportAudio: false,
      tools: tools,
      userTurnToolChoice: opened.userTurnToolChoice,
      onClose: () {},
    );
    addTearDown(session.close);
    await session.addQueryChunk(
      Message.toolResponse(toolName: 'get_weather', response: {'sky': 'x'}),
    );
    await session.getResponse();
    expect(handle.sends.single.role, 'user');
    expect(handle.sends.single.choice, isNull);
  });

  test('a model whose tools core prompts for itself: no native tools, no '
      'native choice', () async {
    final session = await _open(ModelType.gemmaIt, ToolChoice.required);
    expect(conversationConfig(session.conversation).tools, isEmpty);
    expect(session.userTurnToolChoice, isNull);
  });

  test('the session sends required with a user turn, and no choice with the '
      'turn answering tool results', () async {
    final handle = _ChoiceRecordingHandle();
    final session = ffiSessionForHandle(
      handle: handle,
      modelType: ModelType.gemma4,
      fileType: ModelFileType.litertlm,
      supportImage: false,
      supportAudio: false,
      tools: [lm.Tool(name: 'get_weather', description: 'The weather')],
      userTurnToolChoice: lm.ToolChoice.required,
      onClose: () {},
    );
    addTearDown(session.close);
    await session.addQueryChunk(
      const Message(text: 'Weather in Paris?', isUser: true),
    );
    await session.getResponse();
    await session.addQueryChunk(
      Message.toolResponse(
        toolName: 'get_weather',
        response: const {'sky': 'clear'},
      ),
    );
    await session.getResponse();
    expect(handle.sends, hasLength(2));
    expect(handle.sends[0].role, 'user');
    expect(handle.sends[0].choice, isNotNull);
    expect(jsonDecode(handle.sends[0].choice!), 'required');
    expect(handle.sends[1].role, 'tool');
    expect(handle.sends[1].choice, isNull);
  });

  FfiInferenceModelSession recording(_ChoiceRecordingHandle handle) {
    final session = ffiSessionForHandle(
      handle: handle,
      modelType: ModelType.gemma4,
      fileType: ModelFileType.litertlm,
      supportImage: false,
      supportAudio: false,
      tools: [lm.Tool(name: 'get_weather', description: 'The weather')],
      userTurnToolChoice: lm.ToolChoice.required,
      onClose: () {},
    );
    addTearDown(session.close);
    return session;
  }

  test('a turn mixing user text with a tool response (a history replay) '
      'goes without the choice', () async {
    final handle = _ChoiceRecordingHandle();
    final session = recording(handle);
    await session.addQueryChunk(
      const Message(text: 'Weather in Paris?', isUser: true),
    );
    await session.addQueryChunk(
      Message.toolResponse(toolName: 'get_weather', response: {'sky': 'x'}),
    );
    await session.getResponse();
    expect(handle.sends.single.role, 'user');
    expect(handle.sends.single.choice, isNull);
  });

  test('a constraint refusal on a turn sent with a tool choice does not '
      'close the session', () async {
    final handle = _ChoiceRecordingHandle(
      failWith: const lm.ConstraintUnsupportedException('refused'),
    );
    final session = recording(handle);
    await session.addQueryChunk(const Message(text: 'Hi', isUser: true));
    await expectLater(session.getResponse(), throwsA(anything));
    await pumpEventQueue();
    await session.addQueryChunk(const Message(text: 'Again', isUser: true));
    await expectLater(session.getResponse(), throwsA(anything));
    expect(handle.sends, hasLength(2));
  });

  test('required where LiteRT-LM refuses constrained decoding is refused '
      'at open, naming the tool choice', () async {
    await expectLater(
      _model(
        ModelType.gemma4,
        toolChoiceRefusal: 'refused on linux_arm64 CPU',
      ).openEngineSession(
        SessionRequest(tools: _tools, toolChoice: ToolChoice.required),
      ),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          allOf(contains('ToolChoice.required'), contains('linux_arm64')),
        ),
      ),
    );
    // auto and none send no choice, so they open there.
    final model = _model(ModelType.gemma4, toolChoiceRefusal: 'refused');
    for (final choice in [ToolChoice.auto, ToolChoice.none]) {
      final s = await model.openEngineSession(
        SessionRequest(tools: _tools, toolChoice: choice),
      );
      await s.close();
    }
  });

  test('one message\'s choice is refused in a legacy session as in an open '
      'one, with the reason', () async {
    final model = _model(
      ModelType.gemma4,
      toolChoiceRefusal: 'refused on linux_arm64 CPU',
    );
    // ignore: deprecated_member_use
    final session = await model.createSession(tools: _tools);
    await session.addQueryChunk(const Message(text: 'Hi', isUser: true));
    expect(
      () => session.startTurnWith(
        const TurnOptions(toolChoice: ToolChoice.required),
      ),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('linux_arm64'),
        ),
      ),
    );
  });

  test('a legacy session keeps its thoughts in the context with tools given '
      'to LiteRT-LM, as an open one', () async {
    for (final (type, tools, filters) in [
      (ModelType.gemma4, _tools, false),
      (ModelType.gemma4, <Tool>[], true),
      (ModelType.qwen3, _tools, true),
    ]) {
      final legacy = await _model(type).createSession(tools: tools);
      expect((legacy as FfiInferenceModelSession).filtersThoughts, filters);
      await legacy.close();
    }
  });

  test('a legacy session takes video where an open one does', () async {
    for (final takesVideo in [true, false]) {
      final model = ffiModelForClient(
        ffiClient: _Client(),
        maxTokens: 1024,
        modelType: ModelType.qwen3,
        activeBackend: PreferredBackend.cpu,
        openSessionBacking: OpenSessionBacking.native,
        supportImage: true,
        supportVideo: takesVideo,
        onClose: () {},
      );
      addTearDown(model.close);
      final open = await model.openSession();
      // ignore: deprecated_member_use
      final legacy = await model.createSession();
      expect(open.supportsVideoFrames, takesVideo);
      expect(legacy.supportsVideoFrames, takesVideo);
      // ignore: deprecated_member_use
      final blind = await model.createSession(enableVisionModality: false);
      expect(blind.supportsVideoFrames, isFalse);
    }
  });

  test('required without tools is an ArgumentError', () async {
    await expectLater(
      _model(
        ModelType.gemma4,
      ).openEngineSession(SessionRequest(toolChoice: ToolChoice.required)),
      throwsA(isA<ArgumentError>()),
    );
  });

  test('the legacy createChat maps the choice too', () async {
    final model = _model(ModelType.gemma4);
    // ignore: deprecated_member_use
    await model.createChat(
      tools: _tools,
      modelType: ModelType.gemma4,
      toolChoice: ToolChoice.required,
    );
    // ignore: deprecated_member_use
    var session = model.session! as FfiInferenceModelSession;
    expect(session.userTurnToolChoice, same(lm.ToolChoice.required));
    // ignore: deprecated_member_use
    await model.createChat(
      tools: _tools,
      modelType: ModelType.gemma4,
      toolChoice: ToolChoice.none,
    );
    // ignore: deprecated_member_use
    session = model.session! as FfiInferenceModelSession;
    expect(conversationConfig(session.conversation).tools, isEmpty);
    expect(session.declaresTools, isFalse);
    expect(session.userTurnToolChoice, isNull);
  });

  group('a bundle whose tools LiteRT-LM runs (Qwen3.5, Qwen2.5, LFM2)', () {
    // Its family builds no constraint: LiteRT-LM drops a tool choice.
    const familyRefusal = 'drops the choice';
    FfiInferenceModel native() => _model(
      ModelType.qwen35,
      toolChoiceRefusal: familyRefusal,
      bundleNativeTools: true,
    );

    test(
      'auto: the tools go to the runtime, the chat skips its prompt',
      () async {
        final model = native();
        final session =
            await model.openEngineSession(SessionRequest(tools: _tools))
                as FfiInferenceModelSession;
        addTearDown(session.close);
        expect(conversationConfig(session.conversation).tools, hasLength(1));
        expect(session.nativeTools, isTrue);
        expect(
          model
              .resolveChatRequest(ChatRequest(tools: _tools))
              .runtimeInjectsToolDeclarations,
          isTrue,
        );
      },
    );

    test('required: core\'s prompt, no native tools and no refusal', () async {
      final model = native();
      final session =
          await model.openEngineSession(
                SessionRequest(tools: _tools, toolChoice: ToolChoice.required),
              )
              as FfiInferenceModelSession;
      addTearDown(session.close);
      expect(conversationConfig(session.conversation).tools, isEmpty);
      expect(session.nativeTools, isFalse);
      expect(session.userTurnToolChoice, isNull);
      expect(
        model
            .resolveChatRequest(
              ChatRequest(tools: _tools, toolChoice: ToolChoice.required),
            )
            .runtimeInjectsToolDeclarations,
        isFalse,
      );
    });

    test('one message\'s required is refused by the family', () async {
      final session =
          await native().openEngineSession(SessionRequest(tools: _tools))
              as FfiInferenceModelSession;
      addTearDown(session.close);
      expect(
        () => session.startTurnWith(
          const TurnOptions(toolChoice: ToolChoice.required),
        ),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            contains(familyRefusal),
          ),
        ),
      );
    });

    test('the legacy createChat follows the bundle', () async {
      final model = native();
      // ignore: deprecated_member_use
      final chat = await model.createChat(tools: _tools);
      expect(chat.runtimeInjectsToolDeclarations, isTrue);
      // ignore: deprecated_member_use
      final session = model.session! as FfiInferenceModelSession;
      expect(conversationConfig(session.conversation).tools, hasLength(1));
      // ignore: deprecated_member_use
      final required = await model.createChat(
        tools: _tools,
        toolChoice: ToolChoice.required,
      );
      expect(required.runtimeInjectsToolDeclarations, isFalse);
    });

    test(
      'without the bundle flag the same model type keeps core\'s prompt',
      () async {
        final model = _model(ModelType.qwen35);
        final session =
            await model.openEngineSession(SessionRequest(tools: _tools))
                as FfiInferenceModelSession;
        addTearDown(session.close);
        expect(conversationConfig(session.conversation).tools, isEmpty);
        expect(
          model
              .resolveChatRequest(ChatRequest(tools: _tools))
              .runtimeInjectsToolDeclarations,
          isFalse,
        );
      },
    );
  });
}
