// ConversationHandle.chat, deprecated and kept on the 0.21 line because the
// published flutter_edge_ai_litertlm 1.25.x tests call it, with the media
// order its handles are created with: a user message of text, images and
// audio, built in that order, sent with the thinking switch, and answered as
// reply text rather than raw SDK JSON, on the native, recovering and virtual
// handles alike.
// ignore_for_file: deprecated_member_use_from_same_package
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:litertlm_dart/bindings.dart'
    show LiteRtLmConversation, LiteRtLmConversationConfig;
import 'package:litertlm_dart/internal.dart'
    show MediaOrder, MediaSide, Sampler;
import 'package:litertlm_dart/internal_io.dart'
    show
        ConversationHandle,
        NativeLastTurnEnd,
        RecoveringConversationHandle,
        SendOptions,
        StoppedTurnRewind,
        VirtualConversationHandle,
        nativeToolCalls;
import 'package:litertlm_dart/src/ffi/native_turns.dart' show NativeTurnStream;
import 'package:litertlm_dart/src/ffi/litert_lm_bindings.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_client.dart';
import 'package:test/test.dart';

import '../fake_bindings_fixture.dart';
import '../virtual_handle_fixture.dart';

const _sampling = Sampler(temperature: 0, topK: 1, topP: 1, randomSeed: 0);

/// Audio before the text, images after it.
const _audioFirst = MediaOrder(
  images: MediaSide.afterText,
  audio: MediaSide.beforeText,
);

final _image = Uint8List.fromList([1, 2]);
final _audio = Uint8List.fromList([3]);

String _reply(String text) => jsonEncode({
  'role': 'assistant',
  'content': [
    {'type': 'text', 'text': text},
  ],
});

/// The part types of a message's content, in order.
List<String> _parts(Object? message) => [
  for (final part in (message as Map)['content'] as List)
    (part as Map)['type'] as String,
];

void main() {
  group('buildMessageJson', () {
    test('puts images, then audio, then the text by default', () {
      final message = jsonDecode(
        LiteRtLmFfiClient.buildMessageJson(
          'hi',
          imagesBytes: [_image, _image],
          audioBytes: _audio,
        ),
      );
      expect(_parts(message), ['image', 'image', 'audio', 'text']);
    });

    test('puts each kind on the side its order names', () {
      List<String> parts(MediaOrder order) => _parts(
        jsonDecode(
          LiteRtLmFfiClient.buildMessageJson(
            'hi',
            imagesBytes: [_image],
            audioBytes: _audio,
            order: order,
          ),
        ),
      );
      expect(parts(_audioFirst), ['audio', 'text', 'image']);
      expect(
        parts(
          const MediaOrder(
            images: MediaSide.beforeText,
            audio: MediaSide.afterText,
          ),
        ),
        ['image', 'text', 'audio'],
      );
      expect(
        parts(
          const MediaOrder(
            images: MediaSide.afterText,
            audio: MediaSide.afterText,
          ),
        ),
        ['text', 'image', 'audio'],
      );
    });
  });

  group('the native handle', () {
    test('answers reply text, not raw SDK JSON', () async {
      final client = _NativeClient();
      final handle = await client.open(MediaOrder.imagesAudioText);
      final reply = handle.chat('hi').toList();
      await pumpEventQueue();
      client.sends.single
        ..chunk(_reply('Hel'))
        ..chunk(_reply('lo'))
        ..finished();
      expect(await reply, ['Hel', 'lo']);
    });

    test('sends its media in the order it was created with, and the thinking '
        'switch', () async {
      for (final (order, thinking, parts) in [
        (_audioFirst, true, ['audio', 'text', 'image']),
        (MediaOrder.imagesAudioText, false, ['image', 'audio', 'text']),
      ]) {
        final client = _NativeClient();
        final handle = await client.open(order);
        final (:message, :extraContext) = await client.sentBy(
          handle.chat(
            'hi',
            imageBytes: [_image],
            audioBytes: _audio,
            enableThinking: thinking,
          ),
          handle,
        );
        expect(_parts(message), parts);
        expect(jsonDecode(extraContext!), {'enable_thinking': thinking});
      }
    });

    test('a clone keeps the media order', () async {
      final client = _NativeClient();
      final source = await client.open(_audioFirst);
      final clone = await source.cloneHandle();
      final (:message, extraContext: _) = await client.sentBy(
        clone.chat('hi', imageBytes: [_image], audioBytes: _audio),
        clone,
      );
      expect(_parts(message), ['audio', 'text', 'image']);
    });
  });

  group('the recovering handle', () {
    test('sends through the live handle and records its media in its order '
        'and the reply text for the next rebuild', () async {
      final seeds = <String?>[];
      final lives = <_Live>[_Live()];
      final handle = RecoveringConversationHandle(
        lives.single,
        reopen: (messagesJson) async {
          seeds.add(messagesJson);
          return _Live()..also(lives.add);
        },
        toolCallsOf: nativeToolCalls,
        freshConversationEachTurn: true,
        mediaOrder: _audioFirst,
      );
      expect(
        await handle
            .chat(
              'one',
              imageBytes: [_image],
              audioBytes: _audio,
              enableThinking: true,
            )
            .toList(),
        ['Hel', 'lo', _jsonText],
      );
      expect(lives.first.chats, [
        (text: 'one', images: 1, audio: true, thinking: true),
      ]);

      await handle.chat('two').toList();
      final history = jsonDecode(seeds.last!) as List;
      expect(_parts(history.first), ['audio', 'text', 'image']);
      expect(history[1], {
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': 'Hello$_jsonText'},
        ],
      });
      expect(lives.last.chats.single.text, 'two');
    });

    test('a replayed clone keeps the media order', () async {
      final handle = RecoveringConversationHandle(
        _Live(),
        reopen: (_) async => _Live(),
        toolCallsOf: nativeToolCalls,
        cloneByReplay: true,
        mediaOrder: _audioFirst,
      );
      final clone = await handle.cloneHandle() as RecoveringConversationHandle;
      expect(clone.mediaOrder, _audioFirst);
    });
  });

  group('the virtual handle', () {
    VirtualConversationHandle virtualHandle(LiteRtLmFfiClient client) =>
        VirtualConversationHandle(
          client: client,
          systemMessage: null,
          toolsJson: null,
          sampling: _sampling,
          samplingExplicit: false,
          multimodalOrder: _audioFirst,
          filterChannelContent: false,
          toolCallsOf: nativeToolCalls,
          freshConversationEachTurn: true,
        );

    test(
      'answers reply text and replays the message in its media order',
      () async {
        final client = LiteRtLmFfiClient();
        final (:seeds, :sends) = playNativeConversations(client);
        final handle = virtualHandle(client);

        final first = handle
            .chat('one', imageBytes: [_image], audioBytes: _audio)
            .toList();
        await _until(() => sends.length == 1);
        sends.single
          ..chunk(_reply('Hel'))
          ..chunk(_reply('lo'))
          ..finished();
        expect(await first, ['Hel', 'lo']);

        final second = handle.sendText('two').join();
        await _until(() => sends.length == 2);
        sends.last.finished();
        await second;
        final history = jsonDecode(seeds.last!) as List;
        expect(_parts(history.first), ['audio', 'text', 'image']);
      },
    );

    test('a clone keeps the media order', () async {
      final client = LiteRtLmFfiClient();
      playNativeConversations(client);
      final clone =
          await virtualHandle(client).cloneHandle()
              as VirtualConversationHandle;
      expect(clone.multimodalOrder, _audioFirst);
    });
  });
}

Future<void> _until(bool Function() done) async {
  for (var i = 0; !done() && i < 200; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(done(), isTrue);
}

extension<T> on T {
  void also(void Function(T) f) => f(this);
}

/// A client whose conversation create, send, clone and rewind stop at test
/// seams; a rewind hands over the stopped exchange, which holds the message
/// a send was given and its `extra_context`.
class _NativeClient extends LiteRtLmFfiClient {
  _NativeClient() {
    bindingsForTest = fakeBindings({
      'litert_lm_get_last_error_message': keepCallable(
        NativeCallable<Pointer<Char> Function()>.isolateLocal(() => nullptr),
      ),
      'litert_lm_conversation_config_set_filter_channel_content_from_kv_cache':
          keepCallable(
            NativeCallable<
              UnsignedInt Function(Pointer<LiteRtLmConversationConfig>, Bool)
            >.isolateLocal(
              (Pointer<LiteRtLmConversationConfig> _, bool _) => 0,
              exceptionalReturn: 1,
            ),
          ),
      'litert_lm_clear_last_error': keepCallable(
        NativeCallable<Void Function()>.isolateLocal(() {}),
      ),
      'litert_lm_conversation_clone': keepCallable(
        NativeCallable<
          UnsignedInt Function(
            Pointer<LiteRtLmConversation>,
            Pointer<Pointer<LiteRtLmConversation>>,
          )
        >.isolateLocal((
          Pointer<LiteRtLmConversation> c,
          Pointer<Pointer<LiteRtLmConversation>> out,
        ) {
          out.value = Pointer.fromAddress(c.address + 0x100);
          return 0;
        }, exceptionalReturn: 1),
      ),
      'litert_lm_conversation_delete': keepCallable(
        NativeCallable<
          Void Function(Pointer<LiteRtLmConversation>)
        >.isolateLocal((Pointer<LiteRtLmConversation> _) {}),
      ),
      'litert_lm_conversation_cancel_process': keepCallable(
        NativeCallable<
          UnsignedInt Function(Pointer<LiteRtLmConversation>)
        >.isolateLocal(
          (Pointer<LiteRtLmConversation> _) => 0,
          exceptionalReturn: 1,
        ),
      ),
    });
    streamForTest(freeString: (_) {}, destroyProxy: (_) {});
    loadedModelForTest(backend: 'cpu');
    hasTurnRewindForTest = true;
    structuredCreateForTest = (_, _) async {
      final conv = Pointer<LiteRtLmConversation>.fromAddress(
        0x7000 + _created++ * 0x10,
      );
      registerLiveForTest(conv);
      return conv;
    };
    structuredSendForTest = (conv, _) {
      final send = newTurnForTest(conv);
      sends.add(send);
      return send;
    };
    virtualRewindForTest = (_, exchange) async {
      exchanges.add(exchange);
      return StoppedTurnRewind.rewound;
    };
  }

  final sends = <NativeTurnStream<Pointer<LiteRtLmConversation>>>[];
  final exchanges = <StoppedExchange>[];
  int _created = 0;

  Future<LiteRtLmConversationHandle> open(MediaOrder order) =>
      createConversationHandle(
        sampling: _sampling,
        samplingExplicit: false,
        multimodalOrder: order,
        filterChannelContent: false,
      );

  /// The message [reply] sent and its `extra_context`: the turn is stopped
  /// and rewound, which hands both to the rewind seam.
  Future<({Object? message, String? extraContext})> sentBy(
    Stream<String> reply,
    ConversationHandle handle,
  ) async {
    final done = reply.toList();
    await _until(() => sends.isNotEmpty);
    sends.last.chunk(_reply('x'));
    handle.cancelGeneration();
    sends.last.cancelled();
    await done;
    expect(
      await handle.rewindStoppedTurn({'role': 'assistant', 'content': []}),
      StoppedTurnRewind.rewound,
    );
    final exchange = exchanges.last;
    return (
      message: (jsonDecode(exchange.json!) as List).first,
      extraContext: exchange.extraContext,
    );
  }
}

const _jsonText = '{"content":"x"}';

/// A live conversation that answers "Hel", "lo" and [_jsonText] to every
/// [chat] and records what it was asked.
class _Live implements ConversationHandle {
  final chats = <({String text, int images, bool audio, bool thinking})>[];

  @override
  Stream<String> chat(
    String text, {
    List<Uint8List>? imageBytes,
    Uint8List? audioBytes,
    bool enableThinking = false,
  }) async* {
    chats.add((
      text: text,
      images: imageBytes?.length ?? 0,
      audio: audioBytes != null,
      thinking: enableThinking,
    ));
    yield 'Hel';
    yield 'lo';
    // Reply text that reads as SDK JSON (a model answering in JSON): plain
    // text here, never unwrapped.
    yield _jsonText;
  }

  @override
  Stream<String> chatRawMessage(
    String messageJson, {
    bool enableThinking = false,
    SendOptions options = SendOptions.none,
  }) => throw UnimplementedError('chat is under test');

  @override
  Future<int?> tokenCount(String text) async => null;

  @override
  void cancelGeneration() {}

  @override
  Future<StoppedTurnRewind> rewindStoppedTurn(
    Map<String, Object?>? partialReply,
  ) async => StoppedTurnRewind.unsupported;

  @override
  Future<void> close() async {}

  @override
  NativeLastTurnEnd? get lastTurnEnd => null;

  @override
  int? get lastTurnCode => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
