import 'dart:async';
import 'dart:convert';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/internal_io.dart' hide ActivationDataType;

import '../ffi/ffi_test_support.dart';

class _EndOfTurnHandle implements ConversationHandle {
  final List<String> _chunks;

  _EndOfTurnHandle(this._chunks);

  @override
  Stream<String> chatRawMessage(
    String messageJson, {
    bool enableThinking = false,
    SendOptions options = SendOptions.none,
  }) => Stream.fromIterable(_chunks);

  @override
  void cancelGeneration() {}

  @override
  Future<void> close() async {}

  @override
  Future<int?> tokenCount(String text) async => text.length;

  @override
  BenchmarkInfo getSessionMetrics() => const BenchmarkInfo();

  @override
  NativeLastTurnEnd? get lastTurnEnd => NativeLastTurnEnd.completed;

  @override
  int? get lastTurnCode => 0;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test(
    'FfiInferenceModelSession skips content-less end-of-turn chunks',
    () async {
      final handle = _EndOfTurnHandle([
        jsonEncode({'role': 'assistant', 'content': 'Hello'}),
        jsonEncode({
          'role': 'assistant',
          'finish_reason': 'stop',
          'executor_stats': {
            'module_name': 'llm',
            'metrics': {'steps': 1},
          },
        }),
      ]);
      final session = ffiSessionForHandle(
        handle: handle,
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.litertlm,
        supportImage: false,
        supportAudio: false,
        onClose: () {},
      );
      await session.addQueryChunk(const Message(text: 'hi', isUser: true));
      final chunks = await session.getResponseAsync().toList();
      expect(chunks, ['Hello']);
      await session.close();
    },
  );
}
