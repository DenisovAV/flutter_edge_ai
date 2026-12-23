// The notes read when a streamed turn ends (the MediaTek prompt length, the
// NPU context window) read LiteRT-LM's benchmark record, which a reply with a
// thought still changes after its final chunk: native puts the reply back
// into the KV cache without the thought in the background. So the record is
// read once native has ended that (B155).
@TestOn('vm')
library;

import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_bindings.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_client.dart';
import 'package:test/test.dart';

void main() {
  test('the turn-end notes read the record after native has ended what runs '
      'on the conversation', () async {
    final conv = Pointer<LiteRtLmConversation>.fromAddress(0x9000);
    final calls = <String>[];
    final optionalArgs = calloc<Int64>();
    addTearDown(() => calloc.free(optionalArgs));
    final callables = <NativeCallable<Function>>[];
    Pointer<NativeFunction<T>> keep<T extends Function>(NativeCallable<T> c) {
      callables.add(c);
      return c.nativeFunction;
    }

    addTearDown(() {
      for (final c in callables) {
        c.close();
      }
    });
    final symbols = <String, Pointer<NativeType>>{
      'litert_lm_conversation_optional_args_create': keep(
        NativeCallable<
          UnsignedInt Function(
            Pointer<Pointer<LiteRtLmConversationOptionalArgs>>,
          )
        >.isolateLocal((
          Pointer<Pointer<LiteRtLmConversationOptionalArgs>> out,
        ) {
          out.value = optionalArgs.cast();
          return 0;
        }, exceptionalReturn: 1),
      ),
      'litert_lm_conversation_optional_args_delete': keep(
        NativeCallable<
          Void Function(Pointer<LiteRtLmConversationOptionalArgs>)
        >.isolateLocal((Pointer<LiteRtLmConversationOptionalArgs> _) {}),
      ),
      'litert_lm_conversation_wait_until_done': keep(
        NativeCallable<
          UnsignedInt Function(Pointer<LiteRtLmConversation>)
        >.isolateLocal((Pointer<LiteRtLmConversation> c) {
          calls.add('wait');
          return 0;
        }, exceptionalReturn: 1),
      ),
      'litert_lm_conversation_get_benchmark_info': keep(
        NativeCallable<
          UnsignedInt Function(
            Pointer<LiteRtLmConversation>,
            Pointer<Pointer<LiteRtLmBenchmarkInfo>>,
          )
        >.isolateLocal((
          Pointer<LiteRtLmConversation> _,
          Pointer<Pointer<LiteRtLmBenchmarkInfo>> out,
        ) {
          calls.add('benchmark');
          out.value = nullptr;
          return 1;
        }, exceptionalReturn: 1),
      ),
      'litert_lm_clear_last_error': keep(
        NativeCallable<Void Function()>.isolateLocal(() {}),
      ),
      'litert_lm_get_last_error_message': keep(
        NativeCallable<Pointer<Char> Function()>.isolateLocal(() => nullptr),
      ),
    };
    final client = LiteRtLmFfiClient()
      ..bindingsForTest = LiteRtLmBindings.fromLookup(
        <T extends NativeType>(String name) =>
            (symbols[name] ?? (throw ArgumentError('no fake for $name')))
                .cast<T>(),
      )
      // An engine whose turns run in fresh conversations: its first turn's
      // end reads the prompt length from the record.
      ..setFreshConversationChunk(128);
    Pointer<NativeFunction<StreamCallbackV2Native>>? callback;
    client.streamForTest(
      createProxy: (dartCallback, _, _, _, _, _, _, outProxyFn) {
        callback = dartCallback;
        outProxyFn.value = dartCallback.cast();
        return Pointer.fromAddress(0x20);
      },
      freeString: calloc.free,
      destroyProxy: (_) {},
    );
    client.registerLiveForTest(conv);

    final saved = sendOffMainIsolate;
    addTearDown(() => sendOffMainIsolate = saved);
    sendOffMainIsolate = (_) async {
      calls.add('send');
      // The whole reply, final chunk included, before the call returns.
      callback!
          .asFunction<
            void Function(
              Pointer<Void>,
              Pointer<Char>,
              int,
              Pointer<Char>,
              Pointer<Char>,
              Pointer<Char>,
            )
          >()(
        nullptr,
        'Hi'.toNativeUtf8().cast(),
        1,
        nullptr,
        nullptr,
        nullptr,
      );
      return (code: 0, message: null, micros: 0);
    };

    expect(await client.sendForTest(conv, '{}').toList(), ['Hi']);
    expect(calls, ['send', 'wait', 'benchmark']);
  });
}
