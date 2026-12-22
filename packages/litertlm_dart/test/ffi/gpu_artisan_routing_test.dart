// Every call a client makes into LiteRT-LM runs on a spawned isolate that
// opens the library by itself (litert_lm_library.dart). A client whose engine
// was created in Google's GPU_ARTISAN library must have each of those
// isolates open that library: a handle of one library passed to the other is
// a crash, not an error. These tests run the spawned calls inline and record
// the library each opens.
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_bindings.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_client.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_library.dart';
import 'package:litertlm_dart/src/ffi/session_ffi.dart';
import 'package:litertlm_dart/src/runtime/runtime_log.dart';
import 'package:litertlm_dart/src/runtime/types.dart' show Sampler;
import 'package:test/test.dart';

/// Thrown by the fake opener once it has recorded the library: nothing past
/// the open runs, there being no native library behind it.
class _Opened implements Exception {
  const _Opened(this.library);
  final LiteRtLmLibrary library;
}

const _settings = (
  sampler: Sampler(temperature: 0, topK: 1, topP: 1, randomSeed: 0),
  loraPath: null,
  audioLoraPath: null,
  speculativeMode: null,
  speculativeLenience: null,
  maxOutputTokens: null,
  applyPromptTemplate: null,
);

Future<LiteRtLmLibrary> _openedBy(Future<Object?> Function() call) async {
  try {
    await call();
  } on _Opened catch (e) {
    return e.library;
  }
  fail('the call opened no library');
}

void main() {
  setUp(() {
    debugLiteRtLmLibraryOpener = (library) => throw _Opened(library);
    debugLibraryCallOffMainIsolate = <R>(work) async => await work();
  });
  tearDown(() {
    debugLiteRtLmLibraryOpener = null;
    debugLibraryCallOffMainIsolate = null;
  });

  for (final library in LiteRtLmLibrary.values) {
    test(
      'every spawned call opens the library it is given: ${library.name}',
      () async {
        final port = ReceivePort();
        addTearDown(port.close);
        final saved = sendOffMainIsolate;
        addTearDown(() => sendOffMainIsolate = saved);
        sendOffMainIsolate = (work) async => work();
        final calls = <String, Future<Object?> Function()>{
          'engine create': () => createEngineOffMainIsolate(
            EngineCreateRequest(
              modelPath: '/m/model-gpu.litertlm',
              backend: 'gpu',
              maxTokens: null,
              logLevel: currentRuntimeLogLevel(),
              library: library,
            ),
          ),
          'conversation create': () => createConversationOffMainIsolateForTest(
            engineAddr: 0x10,
            configAddr: 0x20,
            library: library,
          ),
          'send': () => sendMessageStreamOffMainIsolateForTest(
            conversationAddr: 0x10,
            messageAddr: 0x20,
            extraAddr: 0,
            optionalArgsAddr: 0,
            callbackAddr: 0x30,
            proxyDataAddr: 0x40,
            nativeEntryPort: port.sendPort,
            library: library,
          ),
          'rewind': () => rewindOffMainIsolate(
            conversationAddr: 0x10,
            exchange: (json: null, extraContext: null, visualTokenBudget: null),
            library: library,
          ),
          'session create': () => createSessionOffMainIsolate(
            engineAddr: 0x10,
            settings: _settings,
            library: library,
          ),
          'session prefill': () => sessionPrefillOffMainIsolate(
            sessionAddr: 0x10,
            inputs: [sessionText('hi')],
            library: library,
          ),
          'session decode': () =>
              sessionDecodeOffMainIsolate(sessionAddr: 0x10, library: library),
          'session clone': () =>
              sessionCloneOff(sessionAddr: 0x10, library: library),
          'session stream': () => sessionStreamOff(
            sessionAddr: 0x10,
            inputs: [sessionText('hi')],
            callbackAddr: 0x30,
            callbackDataAddr: 0x40,
            library: library,
          ),
        };
        for (final MapEntry(key: name, value: call) in calls.entries) {
          expect(await _openedBy(call), library, reason: name);
        }
      },
    );
  }

  test('a client initialized on Google\'s library sends every call there: '
      'engine create, send, rewind, render, score, session create', () async {
    final requests = <EngineCreateRequest>[];
    final savedCreate = createEngineOffMainIsolate;
    addTearDown(() => createEngineOffMainIsolate = savedCreate);
    createEngineOffMainIsolate = (request) async {
      requests.add(request);
      return (address: 0x10, code: 0, message: null, banks: null);
    };
    final savedSend = sendOffMainIsolate;
    addTearDown(() => sendOffMainIsolate = savedSend);
    sendOffMainIsolate = (work) async => work();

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
    };
    final client = LiteRtLmFfiClient()
      ..bindingsForTest = LiteRtLmBindings.fromLookup(
        <T extends NativeType>(String name) =>
            (symbols[name] ?? (throw ArgumentError('no fake for $name')))
                .cast<T>(),
      )
      ..libraryForTest = LiteRtLmLibrary.gpuArtisan;
    await client.initialize(
      modelPath: '/m/missing-gpu.litertlm',
      backend: 'gpu',
      library: LiteRtLmLibrary.gpuArtisan,
    );
    expect(requests.single.library, LiteRtLmLibrary.gpuArtisan);
    expect(client.library, LiteRtLmLibrary.gpuArtisan);

    final conv = Pointer<LiteRtLmConversation>.fromAddress(0x40);
    client
      ..streamForTest(
        createProxy: (dartCallback, _, _, _, _, _, _, outProxyFn) {
          outProxyFn.value = dartCallback.cast();
          return Pointer.fromAddress(0x20);
        },
        freeString: calloc.free,
        destroyProxy: (_) {},
      )
      ..hasTurnRewindForTest = true
      ..registerLiveForTest(conv);
    // streamForTest marks the client initialized on a fake engine; the
    // library it runs on stays the one initialize() recorded.
    expect(client.library, LiteRtLmLibrary.gpuArtisan);

    final opened = <String, LiteRtLmLibrary>{};
    Future<void> record(String name, Future<Object?> Function() call) async {
      try {
        await call();
      } on _Opened catch (e) {
        opened[name] = e.library;
      } catch (e) {
        // A wrapper may report the open's failure in its own words.
        final match = RegExp(r'_Opened|Instance of').hasMatch('$e');
        if (!match) rethrow;
      }
    }

    LiteRtLmLibrary? last;
    debugLiteRtLmLibraryOpener = (library) {
      last = library;
      throw _Opened(library);
    };
    await record('send', () => client.sendForTest(conv, '{}').toList());
    opened['send'] ??= last!;
    last = null;
    await record('rewind', () => client.rewindForTest(conv));
    opened['rewind'] ??= last!;
    last = null;
    await record('render', () => client.renderUserMessage('hi'));
    opened['render'] ??= last!;
    last = null;
    await record('score', () => client.scoreTargets('prompt', ['a', 'b']));
    opened['score'] ??= last!;
    last = null;
    await record('session create', () => client.createSession(_settings));
    opened['session create'] ??= last!;

    expect(opened, {
      'send': LiteRtLmLibrary.gpuArtisan,
      'rewind': LiteRtLmLibrary.gpuArtisan,
      'render': LiteRtLmLibrary.gpuArtisan,
      'score': LiteRtLmLibrary.gpuArtisan,
      'session create': LiteRtLmLibrary.gpuArtisan,
    });
  });

  test('a client asked for another library than the one it is bound to is '
      'refused', () async {
    final client = LiteRtLmFfiClient()
      ..bindingsForTest = LiteRtLmBindings.fromLookup(
        <T extends NativeType>(String name) => throw ArgumentError(name),
      );
    await expectLater(
      client.initialize(
        modelPath: '/m/x-gpu.litertlm',
        backend: 'gpu',
        library: LiteRtLmLibrary.gpuArtisan,
      ),
      throwsA(isA<StateError>()),
    );
  });

  // Keeps Uint8List in use for sessionText's type.
  test('sessionText carries its bytes', () {
    expect(sessionText('a').bytes, Uint8List.fromList([97]));
  });
}
