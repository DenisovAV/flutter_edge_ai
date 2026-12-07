// A native session refuses an image or audio message when its model was
// loaded without that encoder (core's supportImage / supportAudio), as the
// web session does (test/web/litert_lm_web_session_media_test.dart): the
// same UnsupportedError and wording, before anything is staged. Dropping the
// bytes let the model answer about media it never received.
import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/internal.dart' hide ActivationDataType;
import 'package:litertlm_dart/internal_io.dart' hide ActivationDataType;

import 'ffi_test_support.dart';

/// Records what each turn hands the conversation; no native code.
class _RecordingHandle implements ConversationHandle {
  final List<({String text, List<Uint8List> images})> sent = [];

  @override
  Future<int?> tokenCount(String text) async => null;

  @override
  Stream<String> chat(
    String text, {
    List<Uint8List>? imageBytes,
    Uint8List? audioBytes,
    bool enableThinking = false,
  }) => throw UnimplementedError('the session sends message JSON');

  @override
  Stream<String> chatRaw(
    String text, {
    List<Uint8List>? imageBytes,
    Uint8List? audioBytes,
    bool enableThinking = false,
  }) => throw UnimplementedError('the session sends message JSON');

  @override
  Stream<String> chatRawMessage(
    String messageJson, {
    bool enableThinking = false,
    SendOptions options = SendOptions.none,
  }) async* {
    final message = sentMessage(messageJson);
    sent.add((text: message.text, images: message.images));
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

final _jpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]);
final _wav = Uint8List.fromList('RIFF'.codeUnits);

Matcher _refused(String flags) => throwsA(
  isA<UnsupportedError>().having(
    (e) => e.message,
    'message',
    allOf(contains('session takes no'), contains(flags)),
  ),
);

void main() {
  late _RecordingHandle handle;
  InferenceModelSession session({bool image = false, bool audio = false}) {
    handle = _RecordingHandle();
    return ffiSessionForHandle(
      handle: handle,
      modelType: ModelType.gemma4,
      fileType: ModelFileType.litertlm,
      supportImage: image,
      supportAudio: audio,
      onClose: () {},
    );
  }

  test('without supportImage an image message throws, in every Message '
      'shape', () async {
    final s = session();
    for (final message in [
      Message.withImage(text: 'What is this?', imageBytes: _jpeg, isUser: true),
      Message.withImages(
        text: 'And these?',
        imageBytes: [_jpeg, _jpeg],
        isUser: true,
      ),
      Message(text: 'Raw', imageBytes: _jpeg, isUser: true),
    ]) {
      await expectLater(s.addQueryChunk(message), _refused('supportImage'));
    }
    await s.close();
  });

  test('without supportAudio an audio message throws', () async {
    final s = session(image: true);
    await expectLater(
      s.addQueryChunk(
        Message.withAudio(text: 'Transcribe', audioBytes: _wav, isUser: true),
      ),
      _refused('supportAudio'),
    );
    await s.close();
  });

  test('the refusal names only the encoder that is missing', () async {
    final s = session(audio: true);
    await expectLater(
      s.addQueryChunk(
        Message(
          text: 'Both',
          imageBytes: _jpeg,
          audioBytes: _wav,
          isUser: true,
        ),
      ),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('takes no image input'),
            contains('supportImage: true'),
            isNot(contains('supportAudio')),
          ),
        ),
      ),
    );
    await s.close();
  });

  test('a refused message leaves the next turn unchanged', () async {
    final s = session();
    await expectLater(
      s.addQueryChunk(
        Message.withImage(text: 'Hidden', imageBytes: _jpeg, isUser: true),
      ),
      _refused('supportImage'),
    );
    await s.addQueryChunk(const Message(text: 'Hello', isUser: true));
    await s.getResponse();
    final sent = handle.sent.single;
    expect(sent.images, isEmpty);
    expect(sent.text, isNot(contains('Hidden')));
    expect(sent.text, contains('Hello'));
    await s.close();
  });

  test('with the encoders the media are sent', () async {
    final s = session(image: true, audio: true);
    await s.addQueryChunk(
      Message.withImage(text: 'What is this?', imageBytes: _jpeg, isUser: true),
    );
    await s.getResponse();
    expect(handle.sent.single.images, [_jpeg]);
    await s.close();
  });

  test('a chat asks the session first: a refused image leaves no tools '
      'prompt behind it', () async {
    const tool = Tool(name: 'get_time', description: 'Tells the time');
    final chat = InferenceChat(
      sessionCreator: () async => session(),
      maxTokens: 4096,
      supportsFunctionCalls: true,
      tools: const [tool],
      // Core writes the tools prompt for this model.
      modelType: ModelType.gemmaIt,
      fileType: ModelFileType.litertlm,
    );
    await chat.initSession();
    final prompt = chat.createToolsPrompt();
    await expectLater(
      chat.addQuery(
        Message.withImage(text: 'Hidden', imageBytes: _jpeg, isUser: true),
      ),
      _refused('supportImage'),
    );
    expect(chat.currentTokens, 0);
    await chat.addQuery(const Message(text: 'Hello', isUser: true));
    await chat.generateChatResponse();
    final sent = handle.sent.single.text;
    expect(prompt.allMatches(sent), hasLength(1));
    expect(sent, isNot(contains('Hidden')));
    await chat.close();
  });
}
