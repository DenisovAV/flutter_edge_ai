// Google's GPU_ARTISAN library is LiteRT-LM's own C API build: it lacks this
// package's patched calls, among them the turn-end record (§23,
// `litert_lm_conversation_get_last_turn_end`) and the stopped-turn rewind
// (§16, `litert_lm_conversation_rewind_cancelled_turn`). A client on it finds
// both missing by name (`_ensureBindings`) and must neither look them up nor
// fail a turn for want of them.
import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_bindings.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_client.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_library.dart';
import 'package:test/test.dart';

void main() {
  test('a client on a library without the turn-end record and the rewind '
      'ends a turn without either, and reports a stopped turn as not '
      'rewindable', () async {
    final conv = Pointer<LiteRtLmConversation>.fromAddress(0x40);
    final optionalArgs = calloc<Int64>();
    addTearDown(() => calloc.free(optionalArgs));
    final callables = <NativeCallable<Function>>[];
    addTearDown(() {
      for (final c in callables) {
        c.close();
      }
    });
    Pointer<NativeFunction<T>> keep<T extends Function>(NativeCallable<T> c) {
      callables.add(c);
      return c.nativeFunction;
    }

    final asked = <String>{};
    // What Google's library exports of the calls a send makes; the two
    // patched ones are absent.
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
      'litert_lm_conversation_delete': keep(
        NativeCallable<
          Void Function(Pointer<LiteRtLmConversation>)
        >.isolateLocal((Pointer<LiteRtLmConversation> _) {}),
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
    final client = LiteRtLmFfiClient()
      ..bindingsForTest = LiteRtLmBindings.fromLookup(<T extends NativeType>(
        String name,
      ) {
        asked.add(name);
        return (symbols[name] ?? (throw ArgumentError('no export $name')))
            .cast<T>();
      });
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
    client
      ..hasTurnEndRecordForTest = false
      ..hasTurnRewindForTest = false
      ..registerLiveForTest(conv);
    expect(client.library, LiteRtLmLibrary.own, reason: 'set by initialize');

    final saved = sendOffMainIsolate;
    addTearDown(() => sendOffMainIsolate = saved);
    sendOffMainIsolate = (_) async {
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
        'Paris'.toNativeUtf8().cast(),
        1,
        nullptr,
        nullptr,
        nullptr,
      );
      return (code: 0, message: null, micros: 0);
    };

    expect(await client.sendForTest(conv, '{}').toList(), ['Paris']);
    expect(asked, isNot(contains('litert_lm_conversation_get_last_turn_end')));

    expect(await client.rewindForTest(conv), StoppedTurnRewind.unsupported);
    expect(
      asked,
      isNot(contains('litert_lm_conversation_rewind_cancelled_turn')),
    );
  });

  test('an initialize asking for GPU_ARTISAN off the GPU is refused before '
      'anything loads', () async {
    for (final backend in ['cpu', 'npu']) {
      await expectLater(
        LiteRtLmFfiClient().initialize(
          modelPath: '/m/model-gpu.litertlm',
          backend: backend,
          library: LiteRtLmLibrary.gpuArtisan,
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '${e.message}',
            'message',
            contains('GPU only'),
          ),
        ),
      );
    }
  });
}
