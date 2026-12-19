@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:test/test.dart';

import 'web_runtime_stub.dart';

void main() {
  setUp(installRuntime);
  tearDown(removeRuntime);

  test(
    'ModelSync throws UnsupportedError for every method on the web',
    () async {
      Future<void> noop(int o, int l, RangeWriter w) async {}
      await expectLater(
        ModelSync.planFromFile(null, noop),
        throwsUnsupportedError,
      );
      await expectLater(
        ModelSync.update(null, 'out.litertlm', noop),
        throwsUnsupportedError,
      );
      await expectLater(
        ModelSync.cacheSync('cache', 'id', noop),
        throwsUnsupportedError,
      );
      expect(
        () => ModelSync.httpRangeFetcher(Uri.parse('https://example.com/m')),
        throwsUnsupportedError,
      );
      expect(
        () => ModelSync.fileRangeFetcher('/m.litertlm'),
        throwsUnsupportedError,
      );
    },
  );

  test('EngineConfig defaults backend to GPU, forwards kvCacheType and '
      'cacheDir :nocache as modelCache: false', () async {
    setOnPage('resolvedBackend', backendId('GPU'));
    final engine = await Engine.create(
      EngineConfig(
        modelPath: 'https://example.com/m.litertlm',
        kvCacheType: KvCacheType.int8,
        cacheDir: ':nocache',
      ),
    );
    final settings = asMap(list('createSettings').single);
    expect(settings['backend'], backendId('GPU'));
    expect(settings['kvCacheType'], 1);
    expect(settings['modelCache'], isFalse);
    expect(engine.backend, const Backend.gpu());
    await engine.close();
  });

  test(
    'SessionConfig forwards maxOutputTokens and applyPromptTemplateInSession',
    () async {
      setOnPage('resolvedBackend', backendId('GPU'));
      final engine = await Engine.create(EngineConfig(modelPath: 'blob:x'));
      final session = await engine.createSession(
        SessionConfig(maxOutputTokens: 32, applyPromptTemplate: true),
      );
      final cfg = asMap(list('sessionConfigs').single);
      expect(cfg['maxOutputTokens'], 32);
      expect(cfg['applyPromptTemplateInSession'], isTrue);
      await session.close();
      await engine.close();
    },
  );

  test('Conversation refuses VideoFramesContent, forwards end-of-turn chunk, '
      'and reports WebGpuDeviceLostError clearly', () async {
    setOnPage('resolvedBackend', backendId('GPU'));
    final engine = await Engine.create(EngineConfig(modelPath: 'blob:x'));
    await expectLater(
      engine.createConversation(
        ConversationConfig(
          initialMessages: [
            Message(
              role: Role.user,
              contents: [
                Content.videoFrames([VideoFrame.imageFile('/f.png')]),
              ],
            ),
          ],
        ),
      ),
      throwsUnsupportedError,
    );

    final conv = await engine.createConversation();
    final turn = conv.sendMessageStream(Message.user('hi')).toList();
    await settle();
    js('__step', 'hello');
    js(
      '__chunk',
      '{"role":"assistant","finish_reason":"stop","executor_stats":{"module_name":"web"}}',
    );
    js('__end');
    final chunks = await turn;
    expect(chunks.map((m) => m.text).join(), 'hello');
    expect(chunks.last.isEndOfTurn, isTrue);
    expect(chunks.last.finishReason, 'stop');
    expect(chunks.last.executorStats?.moduleName, 'web');

    final lostTurn = conv.sendMessageStream(Message.user('again')).toList();
    await settle();
    js('__fail', 'WebGpuDeviceLostError: WEBGPU_DEVICE_LOST');
    await expectLater(
      lostTurn,
      throwsA(
        isA<TurnFailedException>().having(
          (e) => e.message,
          'message',
          contains('WebGPU device was lost'),
        ),
      ),
    );
    await conv.close();
    await engine.close();
  });

  test('EmbeddingEngine defaults backend to GPU when omitted', () async {
    // Verify the module's EmbeddingEngine receives GPU backend id when null.
    JSObject? captured;
    final ctor = globalContext.callMethod<JSObject>(
      'eval'.toJS,
      '''(() => {
        function EmbeddingEngine() {}
        EmbeddingEngine.prototype.computeEmbedding = function () {};
        EmbeddingEngine.prototype.close = function () {};
        return EmbeddingEngine;
      })()'''
          .toJS,
    );
    ctor['create'] = ((JSObject settings) {
      captured = settings;
      return Future<JSObject>.error(StateError('stop-after-capture')).toJS;
    }).toJS;
    (globalContext['litertLm']! as JSObject)['EmbeddingEngine'] = ctor;
    globalContext.callMethod<JSAny?>(
      'eval'.toJS,
      "Object.defineProperty(navigator, 'gpu', {configurable: true, value: {requestAdapter: async () => ({})}});"
          .toJS,
    );

    await expectLater(
      EmbeddingEngine.create(
        EmbeddingEngineConfig(
          modelPath: 'https://example.com/eg2.litertlm',
          minVisionTokensPerImage: 70,
        ),
      ),
      throwsA(anything),
    );
    expect(captured?['backend']?.dartify(), backendId('GPU'));
  });
}
