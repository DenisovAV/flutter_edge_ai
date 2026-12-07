import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_litertlm/src/adapter/ffi_inference_model.dart';
import 'package:litertlm_dart/internal_io.dart' hide ActivationDataType;
import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/internal.dart' hide ActivationDataType;
import 'ffi_test_support.dart';

/// No native layer: openSession on the FFI engine makes no native call.
class _Client extends LiteRtLmFfiClient {
  @override
  BundleSampler get bundleSampler => const BundleSampler();
}

FfiInferenceModel _model() => ffiModelForClient(
  ffiClient: _Client(),
  maxTokens: 1024,
  modelType: ModelType.qwen3,
  activeBackend: PreferredBackend.cpu,
  supportImage: true,
  supportAudio: true,
  onClose: () {},
);

void main() {
  test('openChat takes the model\'s own type and media, as createChat does '
      '(D8)', () async {
    final model = _model();
    final chat = await model.openChat();
    expect(chat.modelType, ModelType.qwen3);
    expect(chat.supportImage, isTrue);
    expect(chat.supportAudio, isTrue);
    expect(model.sessions, [same(chat.session)]);
    await chat.close();
    expect(model.sessions, isEmpty);
  });

  test('openChat keeps what the caller set', () async {
    final chat = await _model().openChat(
      modelType: ModelType.gemmaIt,
      supportImage: false,
      supportAudio: false,
    );
    expect(chat.modelType, ModelType.gemmaIt);
    expect(chat.supportImage, isFalse);
    expect(chat.supportAudio, isFalse);
  });

  test('openSession still counts against maxConcurrentSessions', () async {
    final model = ffiModelForClient(
      ffiClient: _Client(),
      maxTokens: 1024,
      modelType: ModelType.qwen3,
      activeBackend: PreferredBackend.cpu,
      maxConcurrentSessions: 1,
      onClose: () {},
    );
    await model.openSession();
    await expectLater(model.openSession(), throwsStateError);
  });

  group('a model loaded without an encoder', () {
    FfiInferenceModel textOnly() => ffiModelForClient(
      ffiClient: _Client(),
      maxTokens: 1024,
      modelType: ModelType.gemma4,
      activeBackend: PreferredBackend.cpu,
      onClose: () {},
    );
    final image = Message.withImage(
      text: 'look',
      imageBytes: Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]),
      isUser: true,
    );
    final audio = Message.withAudio(
      text: 'listen',
      audioBytes: Uint8List.fromList('RIFF'.codeUnits),
      isUser: true,
    );

    test('refuses its media in a chat opened with supportImage and '
        'supportAudio, before the chat changes', () async {
      final chat = await textOnly().openChat(
        supportImage: true,
        supportAudio: true,
      );
      for (final message in [image, audio]) {
        await expectLater(chat.addQuery(message), throwsUnsupportedError);
      }
      expect(chat.fullHistory, isEmpty);
      await chat.close();
    });

    test('refuses them in a session opened with enableVisionModality and '
        'enableAudioModality', () async {
      final session = await textOnly().openSession(
        enableVisionModality: true,
        enableAudioModality: true,
      );
      for (final message in [image, audio]) {
        await expectLater(
          session.addQueryChunk(message),
          throwsUnsupportedError,
        );
      }
      await session.close();
    });
  });
}
