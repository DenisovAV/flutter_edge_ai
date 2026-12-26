// LiteRtLmFfiClient.activateLora itself, with no native library: the
// conversation create stops at its test seam and the token count at
// conversationTokenCountOff. What it reports as an activation failure (the
// engine refuses that file for good) and what it throws (refused nothing),
// and that its throwaway conversation is deleted on every path.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:ffi';

import 'package:litertlm_dart/bindings.dart'
    show LiteRtLmBindings, LiteRtLmConversation, LiteRtLmConversationConfig;
import 'package:litertlm_dart/internal.dart' show Sampler;
import 'package:litertlm_dart/litertlm_dart.dart' show LiteRtLmNativeException;
import 'package:litertlm_dart/src/ffi/litert_lm_client.dart';
import 'package:test/test.dart';

const _sampling = Sampler(temperature: 0, topK: 1, topP: 1, randomSeed: 0);

void main() {
  late List<int> deleted;
  late List<int> counted;
  late List<NativeCallable> callables;

  setUp(() {
    deleted = [];
    counted = [];
    callables = [];
    final previous = conversationTokenCountOff;
    addTearDown(() => conversationTokenCountOff = previous);
    addTearDown(() {
      for (final c in callables) {
        c.close();
      }
    });
  });

  Pointer<Void> keep(NativeCallable callable) {
    callables.add(callable);
    return callable.nativeFunction.cast();
  }

  /// A client whose conversation create returns [create]'s conversation.
  LiteRtLmFfiClient client(
    Future<Pointer<LiteRtLmConversation>> Function() create,
  ) {
    final symbols = <String, Pointer<Void>>{
      'litert_lm_get_last_error_message': keep(
        NativeCallable<Pointer<Char> Function()>.isolateLocal(() => nullptr),
      ),
      'litert_lm_conversation_config_set_filter_channel_content_from_kv_cache':
          keep(
            NativeCallable<
              UnsignedInt Function(Pointer<LiteRtLmConversationConfig>, Bool)
            >.isolateLocal(
              (Pointer<LiteRtLmConversationConfig> _, bool _) => 0,
              exceptionalReturn: 1,
            ),
          ),
      'litert_lm_conversation_delete': keep(
        NativeCallable<
          Void Function(Pointer<LiteRtLmConversation>)
        >.isolateLocal(
          (Pointer<LiteRtLmConversation> c) => deleted.add(c.address),
        ),
      ),
      'litert_lm_conversation_cancel_process': keep(
        NativeCallable<
          UnsignedInt Function(Pointer<LiteRtLmConversation>)
        >.isolateLocal(
          (Pointer<LiteRtLmConversation> _) => 0,
          exceptionalReturn: 1,
        ),
      ),
    };
    final c = LiteRtLmFfiClient()
      ..streamForTest(freeString: (_) {}, destroyProxy: (_) {})
      ..bindingsForTest = LiteRtLmBindings.fromLookup(
        <T extends NativeType>(String name) =>
            (symbols[name] ?? (throw ArgumentError(name))).cast<T>(),
      );
    c.structuredCreateForTest = (_, _) async {
      final conv = await create();
      c.registerLiveForTest(conv);
      return conv;
    };
    return c;
  }

  Future<Pointer<LiteRtLmConversation>> conversation() async =>
      Pointer.fromAddress(0x7000);

  void countFails(String? failure) => conversationTokenCountOff =
      ({required conversationAddr, required library}) async {
        counted.add(conversationAddr);
        return failure;
      };

  test('a text adapter whose token count fails is an activation failure, '
      'and its conversation is deleted', () async {
    countFails(
      'LiteRtLmCallException: litert_lm_conversation_get_token_count failed '
      'with UNKNOWN: lora.cc:135',
    );
    final failure = await client(
      conversation,
    ).activateLora(loraPath: '/a.tflite', sampling: _sampling);
    expect(
      failure?.error,
      isA<LiteRtLmNativeException>().having(
        (e) => '$e',
        'message',
        contains('lora.cc:135'),
      ),
    );
    expect(counted, [0x7000]);
    await pumpEventQueue();
    expect(deleted, [0x7000]);
  });

  test('a text adapter that counts activated, and its conversation is '
      'deleted', () async {
    countFails(null);
    final failure = await client(
      conversation,
    ).activateLora(loraPath: '/a.tflite', sampling: _sampling);
    expect(failure, isNull);
    expect(counted, [0x7000]);
    await pumpEventQueue();
    expect(deleted, [0x7000]);
  });

  test('a failed create of a text adapter\'s conversation is thrown, not an '
      'activation failure', () async {
    countFails(null);
    await expectLater(
      client(
        () async => throw LiteRtLmNativeException('Failed to create'),
      ).activateLora(loraPath: '/a.tflite', sampling: _sampling),
      throwsA(isA<LiteRtLmNativeException>()),
    );
    expect(counted, isEmpty);
    expect(deleted, isEmpty);
  });

  test('a failed create of an audio adapter\'s conversation is its '
      'activation failure', () async {
    countFails(null);
    final failure = await client(
      () async => throw LiteRtLmNativeException('Failed to create'),
    ).activateLora(audioLoraPath: '/a.tflite', sampling: _sampling);
    expect(failure?.error, isA<LiteRtLmNativeException>());
    expect(counted, isEmpty);
  });

  test('an audio adapter is activated by the create alone, and its '
      'conversation is deleted', () async {
    countFails('unexpected');
    final failure = await client(
      conversation,
    ).activateLora(audioLoraPath: '/a.tflite', sampling: _sampling);
    expect(failure, isNull);
    expect(counted, isEmpty);
    await pumpEventQueue();
    expect(deleted, [0x7000]);
  });
}
