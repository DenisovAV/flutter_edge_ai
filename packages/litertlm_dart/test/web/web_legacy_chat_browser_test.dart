// WebConversationHandle.chat, deprecated and kept on the 0.21 line because the
// published flutter_edge_ai_litertlm 1.25.x tests implement and call
// ConversationHandle.chat: a user message of its images, audio and text, in
// that order, sent through chatRawMessage and answered as the reply's
// non-empty text. A Dart-driven stub stands in for the `@litert-lm/core`
// Conversation, as in page_lock_browser_test.dart.
//
// Run: dart test -p chrome test/web/web_legacy_chat_browser_test.dart
//      dart test -p chrome -c dart2wasm test/web/web_legacy_chat_browser_test.dart
// ignore_for_file: deprecated_member_use_from_same_package
@TestOn('browser')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:litertlm_dart/internal_web.dart';
import 'package:test/test.dart';

/// A Conversation that records the messages it is sent and streams the
/// chunks the test queued, then ends.
final class _Stub {
  _Stub(List<Object?> chunks) {
    final queue = [...chunks];
    final iterator = JSObject()
      ..['next'] = (() {
        final step = JSObject();
        if (queue.isEmpty) {
          step['done'] = true.toJS;
        } else {
          step
            ..['done'] = false.toJS
            ..['value'] = queue.removeAt(0).jsify();
        }
        return Future.value(step).toJS;
      }).toJS;
    conversation =
        (JSObject()
              ..['sendMessageStream'] = ((JSAny? message) {
                sent.add(message.dartify());
                return iterator;
              }).toJS
              ..['cancel'] = (() {}).toJS
              ..['getTokenCount'] = (() => Future.value(0.toJS).toJS).toJS
              ..['close'] = (() => Future<void>.value().toJS).toJS)
            as JsLiteRtLmConversation;
  }

  late final JsLiteRtLmConversation conversation;
  final sent = <Object?>[];
}

Map<String, Object?> _text(String text) => {
  'role': 'assistant',
  'content': [
    {'type': 'text', 'text': text},
  ],
};

final _png = Uint8List.fromList([137, 80, 78, 71]);
final _wav = Uint8List.fromList([82, 73, 70, 70]);

void main() {
  test('sends images, audio, then the text, and answers the non-empty reply '
      'text', () async {
    final stub = _Stub([
      _text('Hel'),
      // A chunk with no text, like the content-less end-of-turn message.
      {'role': 'assistant', 'content': <Object?>[]},
      _text('lo'),
    ]);
    final handle = WebConversationHandle(
      stub.conversation,
      enableThinking: false,
      extraContext: const {},
      rebuild: (_) => throw StateError('no rebuild in this suite'),
      vision: true,
      audio: true,
    );

    final reply = await handle
        .chat('Describe.', imageBytes: [_png], audioBytes: _wav)
        .toList();

    expect(reply, ['Hel', 'lo']);
    expect(
      jsonEncode(stub.sent.single),
      jsonEncode({
        'role': 'user',
        'content': [
          {'type': 'image', 'blob': base64Encode(_png)},
          {'type': 'audio', 'blob': base64Encode(_wav)},
          {'type': 'text', 'text': 'Describe.'},
        ],
      }),
    );
    await handle.close();
  });
}
