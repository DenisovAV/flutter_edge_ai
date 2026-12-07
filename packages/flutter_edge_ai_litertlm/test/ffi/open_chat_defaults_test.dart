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

  // createSession's conversations are fakes too.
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
    // The legacy lane reports what its session takes too.
    // ignore: deprecated_member_use
    final legacy = await model.createChat(supportImage: true);
    addTearDown(legacy.close);
    expect(legacy.supportImage, isTrue);
    expect(legacy.supportAudio, isTrue);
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
      addTearDown(chat.close);
      for (final message in [image, audio]) {
        await expectLater(chat.addQuery(message), throwsUnsupportedError);
      }
      expect(chat.fullHistory, isEmpty);
      // The chat reports what its session takes, not what it asked for.
      expect(chat.supportImage, isFalse);
      expect(chat.supportAudio, isFalse);
      expect(chat.supportsImages, isFalse);
    });

    test('and in a legacy createChat opened with supportImage and '
        'supportAudio', () async {
      // ignore: deprecated_member_use
      final chat = await textOnly().createChat(
        supportImage: true,
        supportAudio: true,
      );
      addTearDown(chat.close);
      for (final message in [image, audio]) {
        await expectLater(chat.addQuery(message), throwsUnsupportedError);
      }
      expect(chat.fullHistory, isEmpty);
      // The chat reports what its session takes, not what it asked for.
      expect(chat.supportImage, isFalse);
      expect(chat.supportAudio, isFalse);
      expect(chat.supportsImages, isFalse);
    });

    test('loaded with supportImage and supportAudio from a bundle without '
        'those encoders, refuses them in a chat that takes the model\'s '
        'flags', () async {
      final model = ffiModelForClient(
        ffiClient: _Client(),
        maxTokens: 1024,
        modelType: ModelType.gemma4,
        activeBackend: PreferredBackend.cpu,
        supportImage: true,
        supportAudio: true,
        visionLoaded: false,
        audioLoaded: false,
        onClose: () {},
      );
      final chat = await model.openChat();
      addTearDown(chat.close);
      // ignore: deprecated_member_use
      final legacy = await model.createChat();
      addTearDown(legacy.close);
      for (final c in [chat, legacy]) {
        for (final message in [image, audio]) {
          await expectLater(c.addQuery(message), throwsUnsupportedError);
        }
        expect(c.fullHistory, isEmpty);
        expect(c.supportImage, isFalse);
        expect(c.supportAudio, isFalse);
      }
    });

    test('refuses them in a session opened with enableVisionModality and '
        'enableAudioModality', () async {
      final session = await textOnly().openSession(
        enableVisionModality: true,
        enableAudioModality: true,
      );
      addTearDown(session.close);
      for (final message in [image, audio]) {
        await expectLater(
          session.addQueryChunk(message),
          throwsUnsupportedError,
        );
      }
    });
  });
}
