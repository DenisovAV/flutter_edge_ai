// A web `.litertlm` model's chats take its own image, audio and model type
// when openChat or the legacy createChat leaves them unset, as natively: a
// model loaded with supportImage: true gives a chat that sends images without
// the flag repeated. A value the caller sets still wins.
//
// tool/test_all.sh runs it in Chrome (dart2js and dart2wasm). By hand:
//   flutter test --platform chrome test/web/litert_lm_web_chat_defaults_test.dart
@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/engine_web.dart';
import 'package:flutter_edge_ai_litertlm/src/adapter/web_inference_model.dart';
import 'package:flutter_edge_ai_litertlm/src/web/web_llm_engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// Resolves the active model to a blob URL; nothing is read from it.
class _Resolver implements WebModelSourceResolver {
  @override
  Future<({WebModelSource model, String? loraPath})>
  resolveActiveInferenceModel() async =>
      (model: const BlobUrlModelSource('blob:fake'), loraPath: null);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A stand-in for the module's `Engine`: a function (as the page's is) with
/// the prototype members the runtime check looks for, whose `create` returns
/// [engine].
JSObject _engineConstructor(JSObject engine) =>
    (globalContext.callMethod<JSObject>(
        'eval'.toJS,
        '''(() => {
          function Engine() {}
          Engine.prototype.createConversation = function () {};
          Engine.prototype.createSession = function () {};
          Engine.prototype.close = function () {};
          return Engine;
        })()'''
            .toJS,
      ))
      ..['create'] = ((JSAny? options) => Future<JSObject>.value(
        engine,
      ).toJS).toJS;

/// A runtime conversation with the members litertlm_dart calls on 0.20.0.
JSObject _conversation() => JSObject()
  ..['sendMessageStream'] = ((JSAny? message) => JSObject()).toJS
  ..['cancel'] = (() {}).toJS
  ..['getHistory'] = (() => Future.value(JSArray<JSObject>()).toJS).toJS
  ..['getTokenCount'] = (() => Future.value(0.toJS).toJS).toJS
  ..['clone'] = (() => Future.value(JSObject()).toJS).toJS
  ..['close'] = (() => Future<void>.value().toJS).toJS;

/// A model over a stub runtime, loaded with both encoders as 0.20.0 places
/// them (vision on the GPU, audio on the CPU), or with none without
/// [encoders]; [options] collects each conversation's create options.
LiteRtLmWebInferenceModel _model({
  List<Object?>? options,
  bool encoders = true,
  ModelType modelType = ModelType.gemma4,
}) {
  final engine = JSObject()
    ..['settings'] = {
      'backend': 3,
      if (encoders) 'visionBackend': 3,
      if (encoders) 'audioBackend': 2,
      'maxNumTokens': 4096,
    }.jsify()
    ..['createConversation'] = ((JSAny? o) {
      options?.add(o.dartify());
      return Future<JSObject>.value(_conversation()).toJS;
    }).toJS
    ..['close'] = (() => Future<void>.value().toJS).toJS;
  globalContext['litertLmReady'] = Future<void>.value().toJS;
  globalContext['litertLm'] = JSObject()
    ..['Engine'] = _engineConstructor(engine)
    ..['Backend'] = {'GPU_ARTISAN': 1, 'CPU': 2, 'GPU': 3}.jsify();
  final model = LiteRtLmWebInferenceModel(
    createEngine: () => createLiteRtLmWebEngine(
      _Resolver(),
      maxTokens: 1024,
      supportImage: encoders,
      supportAudio: encoders,
    ),
    maxTokens: 1024,
    modelType: modelType,
    supportImage: encoders,
    supportAudio: encoders,
    onClose: () {},
  );
  addTearDown(model.close);
  return model;
}

void main() {
  test('openChat takes the model\'s image, audio and model type', () async {
    final chat = await _model().openChat();
    addTearDown(chat.close);
    expect(chat.supportImage, isTrue);
    expect(chat.supportAudio, isTrue);
    expect(chat.modelType, ModelType.gemma4);
    final session = chat.session as LiteRtLmWebSession;
    expect(session.supportImage, isTrue);
    expect(session.supportAudio, isTrue);
  });

  test('a value openChat is given wins', () async {
    final chat = await _model().openChat(
      supportImage: false,
      supportAudio: false,
      modelType: ModelType.gemmaIt,
    );
    addTearDown(chat.close);
    expect(chat.supportImage, isFalse);
    expect(chat.supportAudio, isFalse);
    expect(chat.modelType, ModelType.gemmaIt);
    final session = chat.session as LiteRtLmWebSession;
    expect(session.supportImage, isFalse);
    expect(session.supportAudio, isFalse);
  });

  test('the legacy createChat takes them too', () async {
    final model = _model();
    // ignore: deprecated_member_use
    final chat = await model.createChat();
    addTearDown(chat.close);
    expect(chat.supportImage, isTrue);
    expect(chat.supportAudio, isTrue);
    expect(chat.modelType, ModelType.gemma4);
    final session = chat.session as LiteRtLmWebSession;
    expect(session.supportImage, isTrue);
    expect(session.supportAudio, isTrue);

    // ignore: deprecated_member_use
    final plain = await model.createChat(
      supportImage: false,
      supportAudio: false,
    );
    addTearDown(plain.close);
    expect(plain.supportImage, isFalse);
    expect((plain.session as LiteRtLmWebSession).supportAudio, isFalse);
  });

  test('a Gemma 4 openChat with tools leaves them to the runtime: the '
      'conversation declares them', () async {
    final options = <Object?>[];
    final chat = await _model(options: options).openChat(
      tools: const [Tool(name: 'get_weather', description: 'The weather')],
      supportsFunctionCalls: true,
    );
    addTearDown(chat.close);
    expect(chat.runtimeInjectsToolDeclarations, isTrue);
    final preface = (options.single! as Map)['preface'] as Map;
    expect(preface['tools'], hasLength(1));
  });

  test('a Qwen3.5 openChat with tools keeps core\'s tools prompt on the '
      'web: the runtime is not handed them', () async {
    final options = <Object?>[];
    final chat = await _model(options: options, modelType: ModelType.qwen35)
        .openChat(
          tools: const [Tool(name: 'get_weather', description: 'The weather')],
          supportsFunctionCalls: true,
        );
    addTearDown(chat.close);
    expect(chat.runtimeInjectsToolDeclarations, isFalse);
    final preface = (options.single! as Map)['preface'] as Map?;
    expect(preface?['tools'], isNull);
  });

  test('a model loaded without its encoders refuses their media in a chat '
      'opened with supportImage and supportAudio', () async {
    final model = _model(encoders: false);
    final chat = await model.openChat(supportImage: true, supportAudio: true);
    addTearDown(chat.close);
    for (final message in [
      Message.withImage(
        text: 'look',
        imageBytes: Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]),
        isUser: true,
      ),
      Message.withAudio(
        text: 'listen',
        audioBytes: Uint8List.fromList('RIFF'.codeUnits),
        isUser: true,
      ),
    ]) {
      await expectLater(chat.addQuery(message), throwsUnsupportedError);
    }
    expect(chat.fullHistory, isEmpty);
    // The chat reports what its session takes, not what it asked for.
    expect(chat.supportImage, isFalse);
    expect(chat.supportAudio, isFalse);
  });

  test('a model loaded without its vision encoder refuses an image in a '
      'legacy createChat opened with supportImage', () async {
    final model = _model(encoders: false);
    // ignore: deprecated_member_use
    final chat = await model.createChat(supportImage: true);
    addTearDown(chat.close);
    await expectLater(
      chat.addQuery(
        Message.withImage(
          text: 'look',
          imageBytes: Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]),
          isUser: true,
        ),
      ),
      throwsUnsupportedError,
    );
    expect(chat.supportsImages, isFalse);
    expect(chat.supportAudio, isFalse);
  });
}
