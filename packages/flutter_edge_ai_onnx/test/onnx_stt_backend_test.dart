import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart' as pkg_ffi;
import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_stt_ffi.dart'
    show whisperTextAt;
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_stt_worker.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/load_probe_steps.dart';
import 'package:flutter_edge_ai_onnx/src/runtime/onnx_execution_providers.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_stt_backend.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_stt_debug.dart';
import 'package:flutter_edge_ai_onnx/src/runtime/runtime_log.dart';
import 'package:flutter_edge_ai_onnx/src/runtime/whisper_policy.dart';
import 'package:flutter_test/flutter_test.dart';

/// A main-side client with no worker: records each load and answers as told.
class _FakeClient extends GenAiSttClient {
  _FakeClient(this.log, {this.failLoad, this.device, this.ids = 4});

  final List<String> log;
  final Object? failLoad;
  final String? device;
  int ids;
  final transcripts = <Completer<WhisperTranscript>>[];
  final heard = <Uint8List>[];
  final prompts = <String>[];
  var shutdowns = 0;

  @override
  String? get deviceType => device;

  @override
  Future<void> load(
    String modelDir, {
    required List<String> providers,
    required bool probe,
    String? libsDir,
  }) async {
    log.add('load $providers probe=$probe');
    if (failLoad case final error?) throw error;
  }

  @override
  Future<int> promptIds(String prompt) async {
    prompts.add(prompt);
    return ids;
  }

  @override
  Future<WhisperTranscript> transcribe(Uint8List wav, String prompt) {
    heard.add(wav);
    final completer = Completer<WhisperTranscript>();
    transcripts.add(completer);
    return completer.future;
  }

  @override
  Future<void> shutdown() async => shutdowns++;
}

const _cpuSession = {'log_id': 'onnxruntime-genai', 'provider_options': []};
const _gpuSession = {
  'log_id': 'onnxruntime-genai',
  'provider_options': [
    {'webgpu': <String, String>{}},
  ],
};

/// A Whisper folder in a temp directory with [encoder] and [decoder] session
/// options, of [type], holding every file but [missing].
String _folder({
  Map<String, Object> encoder = _cpuSession,
  Map<String, Object> decoder = _cpuSession,
  String type = 'whisper',
  String? missing,
}) {
  final dir = Directory.systemTemp.createTempSync('onnx_stt_');
  addTearDown(() => dir.deleteSync(recursive: true));
  File('${dir.path}/genai_config.json').writeAsStringSync(
    jsonEncode({
      'model': {
        'type': type,
        'encoder': {'filename': 'encoder.onnx', 'session_options': encoder},
        'decoder': {'filename': 'decoder.onnx', 'session_options': decoder},
      },
    }),
  );
  for (final name in [
    'encoder.onnx',
    'decoder.onnx',
    'audio_processor_config.json',
    'tokenizer.json',
  ]) {
    if (name != missing) File('${dir.path}/$name').writeAsStringSync('{}');
  }
  return dir.path;
}

SttModelSpec _spec(
  String dir, {
  SttModelType type = SttModelType.whisper,
  String file = 'genai_config.json',
}) => SttModelSpec(
  name: 'w',
  modelSource: FileSource('$dir/$file'),
  tokenizerSource: FileSource('$dir/tokenizer.json'),
  sttModelType: type,
);

RuntimeConfig _config(
  String dir, {
  PreferredBackend? backend,
  String? tokenizer,
  String? language,
}) => RuntimeConfig(
  maxTokens: 1024,
  modelPath: '$dir/genai_config.json',
  tokenizerPath: tokenizer ?? '$dir/tokenizer.json',
  preferredBackend: backend,
  language: language,
);

Future<(SpeechRecognizer, List<String>, _FakeClient)> _create(
  String dir, {
  PreferredBackend? backend,
  bool fallback = true,
  String? device = 'CPU',
  Object? failLoad,
  int ids = 4,
}) async {
  final log = <String>[];
  late _FakeClient client;
  debugOnnxSttClientFactory = () =>
      client = _FakeClient(log, failLoad: failLoad, device: device, ids: ids);
  final recognizer = await OnnxSttBackend(
    backendFallback: fallback,
  ).createModel(_spec(dir), _config(dir, backend: backend));
  return (recognizer, log, client);
}

void main() {
  setUp(() {
    debugOnnxSttHost = (Abi.macosArm64, 'macos');
  });
  tearDown(() {
    debugOnnxSttHost = null;
    debugOnnxSttVerifiedHosts = null;
    debugOnnxSttClientFactory = null;
  });

  group('Whisper policy', () {
    test('the prompt names the language in its second slot', () {
      expect(
        whisperPrompt('de'),
        '<|startoftranscript|><|de|><|transcribe|><|notimestamps|>',
      );
      expect(whisperPromptTokens[whisperLanguagePromptIndex], '<|{language}|>');
      expect(whisperMaxTokens, 128);
      expect(whisperWindowSamples, 480000);
    });

    test('a language code must be bare lowercase', () {
      for (final good in ['en', 'de', 'yue']) {
        checkWhisperLanguageShape(good);
      }
      for (final bad in ['', 'e', 'de-DE', 'DE', 'german', 'abcd']) {
        expect(() => checkWhisperLanguageShape(bad), throwsArgumentError);
      }
    });

    test('a prompt must encode to one id per token', () {
      checkWhisperPromptIds('de', 4);
      for (final count in [3, 5]) {
        expect(
          () => checkWhisperPromptIds('qq', count),
          throwsA(
            isA<ArgumentError>().having(
              (e) => '${e.message}',
              'message',
              contains('<|qq|>'),
            ),
          ),
        );
      }
    });

    Float32List scores(Map<int, double> at, {int vocab = 12}) {
      final v = Float32List(vocab)..fillRange(0, vocab, -5);
      at.forEach((id, score) => v[id] = score);
      return v;
    }

    test('only a multilingual start token passes', () {
      checkWhisperMultilingual(whisperMultilingualStartId, '/m');
      expect(
        () => checkWhisperMultilingual(50257, '/m'),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            allOf(contains('English-only'), contains('50257')),
          ),
        ),
      );
    });

    test(
      'a NaN or infinity the decoder could pick, or -infinity on all, is refused',
      () {
        for (final bad in [double.nan, double.infinity]) {
          final v = Float32List(12)..[3] = bad;
          expect(
            () => pickWhisperToken(v, endId: 8, spaceId: 2, first: false),
            throwsStateError,
            reason: '$bad',
          );
        }
        // -infinity on every candidate would pick id 0 the same way.
        final allNegative = Float32List(12)
          ..fillRange(0, 9, double.negativeInfinity);
        expect(
          () =>
              pickWhisperToken(allNegative, endId: 8, spaceId: 2, first: false),
          throwsStateError,
        );
        // One finite candidate is enough.
        allNegative[5] = -3;
        expect(
          pickWhisperToken(allNegative, endId: 8, spaceId: 2, first: false),
          5,
        );
        // Above the end token it is never read.
        final above = Float32List(12)..[11] = double.nan;
        expect(pickWhisperToken(above, endId: 8, spaceId: 2, first: false), 0);
      },
    );

    test('no id above the end token, at any step', () {
      final v = scores({11: 9, 3: 1});
      expect(pickWhisperToken(v, endId: 8, spaceId: 2, first: false), 3);
      expect(pickWhisperToken(v, endId: 8, spaceId: 2, first: true), 3);
    });

    test('neither a space nor the end at the first step', () {
      final v = scores({2: 9, 8: 8, 5: 1});
      expect(pickWhisperToken(v, endId: 8, spaceId: 2, first: true), 5);
      expect(pickWhisperToken(v, endId: 8, spaceId: 2, first: false), 2);
      expect(
        pickWhisperToken(scores({8: 9}), endId: 8, spaceId: 2, first: false),
        8,
      );
    });

    List<int> decode(List<int> tokens, {int? maxSteps, bool done = false}) {
      var at = 0;
      final appended = <int>[];
      final (:ids, capped: _) = whisperGreedyDecode(
        logits: () => scores({tokens[at++]: 9}, vocab: 200),
        append: appended.add,
        isDone: () => done,
        endId: 150,
        spaceId: 2,
        maxSteps: maxSteps,
      );
      // Every pick but the last is appended before the next is read.
      expect(appended, ids.sublist(0, appended.length));
      return ids;
    }

    test('the loop stops at the end token without it', () {
      expect(decode([5, 6, 150, 7]), [5, 6]);
    });

    test('the loop stops at 128 tokens with the prompt', () {
      final ids = decode(List.filled(300, 9));
      expect(ids.length, whisperMaxTokens - 4);
    });

    test('the result says whether the cap ended it', () {
      WhisperDecoded run(List<int> tokens) {
        var at = 0;
        return whisperGreedyDecode(
          logits: () => scores({tokens[at++]: 9}, vocab: 200),
          append: (_) {},
          isDone: () => false,
          endId: 150,
          spaceId: 2,
        );
      }

      expect(run(List.filled(300, 9)).capped, isTrue);
      expect(run([5, 150]).capped, isFalse);
    });

    test('the loop stops when the runtime is done or at maxSteps', () {
      expect(decode(List.filled(10, 9), done: true), [9]);
      expect(decode(List.filled(10, 9), maxSteps: 2), [9, 9]);
    });

    test(
      'a character the token cap cut keeps the transcript, as on LiteRT',
      () {
        // ' café' with the last byte of 'é' (C3 A9) cut, then NUL.
        final bytes = [0x20, 0x63, 0x61, 0x66, 0xC3, 0x00];
        final text = pkg_ffi.calloc<ffi.Uint8>(bytes.length);
        addTearDown(() => pkg_ffi.calloc.free(text));
        text.asTypedList(bytes.length).setAll(0, bytes);
        expect(whisperTextAt(text.cast()), ' caf\uFFFD');
      },
    );

    test('a clip is cut at 30 s and never padded', () {
      final long = Uint8List(whisperWindowSamples * 2 + 10);
      expect(whisperWindow(long).length, whisperWindowSamples * 2);
      final short = Uint8List(32000);
      expect(whisperWindow(short), same(short));
    });

    test('the WAV wrap is 16 kHz mono PCM16 with a 44-byte header', () {
      final pcm = Uint8List.fromList([1, 2, 3, 4, 5]);
      final wav = pcm16MonoWav(pcm);
      final h = ByteData.sublistView(wav);
      expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
      expect(h.getUint32(4, Endian.little), 36 + 4);
      expect(String.fromCharCodes(wav.sublist(8, 16)), 'WAVEfmt ');
      expect(h.getUint32(16, Endian.little), 16);
      expect(h.getUint16(20, Endian.little), 1);
      expect(h.getUint16(22, Endian.little), 1);
      expect(h.getUint32(24, Endian.little), 16000);
      expect(h.getUint32(28, Endian.little), 32000);
      expect(h.getUint16(32, Endian.little), 2);
      expect(h.getUint16(34, Endian.little), 16);
      expect(String.fromCharCodes(wav.sublist(36, 40)), 'data');
      expect(h.getUint32(40, Endian.little), 4);
      expect(wav.sublist(44), [1, 2, 3, 4]);
    });
  });

  group('claim and folder checks', () {
    test('claims a Whisper spec whose model file is genai_config.json', () {
      const stt = OnnxSttBackend();
      expect(stt.priority, 10);
      expect(stt.canHandle(_spec('/m')), isTrue);
      expect(stt.canHandle(_spec('/m', type: SttModelType.moonshine)), isFalse);
      expect(stt.canHandle(_spec('/m', file: 'whisper.tflite')), isFalse);
    });

    test('createModel repeats the claim', () async {
      final dir = _folder();
      await expectLater(
        const OnnxSttBackend().createModel(
          _spec(dir, type: SttModelType.moonshine),
          _config(dir),
        ),
        throwsArgumentError,
      );
    });

    test('a host its runs have not passed on is refused by name', () async {
      debugOnnxSttHost = (Abi.windowsX64, 'windows');
      final dir = _folder();
      await expectLater(
        _create(dir),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('windows'),
              contains('macOS arm64, Linux x64 and Android arm64'),
            ),
          ),
        ),
      );
    });

    for (final (abi, platform) in [
      (Abi.linuxX64, 'linux'),
      (Abi.androidArm64, 'android'),
    ]) {
      test('$platform loads a CPU folder on the CPU', () async {
        debugOnnxSttHost = (abi, platform);
        final (recognizer, log, _) = await _create(
          _folder(),
          backend: PreferredBackend.cpu,
        );
        addTearDown(recognizer.close);
        expect(log, ['load [] probe=false']);
      });
    }

    test(
      'a folder missing a file is refused with the install advice',
      () async {
        for (final missing in [
          'encoder.onnx',
          'decoder.onnx',
          'audio_processor_config.json',
          'tokenizer.json',
        ]) {
          await expectLater(
            _create(_folder(missing: missing)),
            throwsA(
              isA<ArgumentError>().having(
                (e) => '${e.message}',
                'message',
                allOf(contains(missing), contains('modelFromFile')),
              ),
            ),
            reason: missing,
          );
        }
      },
    );

    test('a tokenizer outside the folder is refused', () async {
      final dir = _folder();
      final other = _folder();
      await expectLater(
        const OnnxSttBackend().createModel(
          _spec(dir),
          _config(dir, tokenizer: '$other/tokenizer.json'),
        ),
        throwsA(
          isA<ArgumentError>().having((e) => e.name, 'name', 'tokenizerPath'),
        ),
      );
    });

    test('a folder of another type is refused', () async {
      await expectLater(
        _create(_folder(type: 'qwen2')),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            contains('"qwen2"'),
          ),
        ),
      );
    });

    test(
      'an encoder and a decoder on different providers are refused',
      () async {
        await expectLater(
          _create(_folder(encoder: _cpuSession, decoder: _gpuSession)),
          throwsA(
            isA<UnsupportedError>().having(
              (e) => e.message,
              'message',
              allOf(contains('decoder declares gpu'), contains('encoder cpu')),
            ),
          ),
        );
      },
    );

    test('a malformed language is refused before any load', () async {
      final dir = _folder();
      final log = <String>[];
      debugOnnxSttClientFactory = () => _FakeClient(log);
      await expectLater(
        const OnnxSttBackend().createModel(
          _spec(dir),
          _config(dir, language: 'de-DE'),
        ),
        throwsArgumentError,
      );
      expect(log, isEmpty);
    });

    test("the backend points the runtime's log at core's level", () async {
      final level = edgeAiLogLevel;
      addTearDown(() => edgeAiLogLevel = level);
      // Unbound, as in an app whose first ONNX model is a recognizer.
      runtimeLogLevelSource = null;
      edgeAiLogLevel = EdgeAiLogLevel.none;
      await _create(_folder());
      expect(currentRuntimeLogLevel(), RuntimeLogLevel.none);
    });

    test('a load no backend can fix ends the fallback at once', () async {
      // The worker's English-only refusal (an UnsupportedError) on a WebGPU
      // folder with fallback: one attempt, no next backend.
      final log = <String>[];
      debugOnnxSttClientFactory = () =>
          _FakeClient(log, failLoad: UnsupportedError('English-only'));
      final dir = _folder(encoder: _gpuSession, decoder: _gpuSession);
      await expectLater(
        const OnnxSttBackend().createModel(_spec(dir), _config(dir)),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            'English-only',
          ),
        ),
      );
      expect(log, hasLength(1));
    });
  });

  group('backends', () {
    test(
      'a CPU folder loads on the CPU, unset or asked, with no probe',
      () async {
        for (final backend in [null, PreferredBackend.cpu]) {
          final (recognizer, log, _) = await _create(
            _folder(),
            backend: backend,
          );
          expect(log, ['load [] probe=false'], reason: '$backend');
          await recognizer.close();
        }
      },
    );

    test('gpu on a CPU folder runs the CPU, or is refused strictly', () async {
      final (recognizer, log, _) = await _create(
        _folder(),
        backend: PreferredBackend.gpu,
      );
      expect(log, ['load [] probe=false']);
      await recognizer.close();
      await expectLater(
        _create(_folder(), backend: PreferredBackend.gpu, fallback: false),
        throwsA(isA<BackendInitException>()),
      );
    });

    test('a WebGPU folder loads on WebGPU with the probe', () async {
      final (recognizer, log, _) = await _create(
        _folder(encoder: _gpuSession, decoder: _gpuSession),
        device: 'WebGPU',
      );
      expect(log, ['load [$onnxWebGpuProvider] probe=true']);
      await recognizer.close();
    });

    test('the CPU is refused for a WebGPU folder', () async {
      final log = <String>[];
      debugOnnxSttClientFactory = () => _FakeClient(log);
      await expectLater(
        const OnnxSttBackend().createModel(
          _spec(_folder(encoder: _gpuSession, decoder: _gpuSession)),
          _config(
            _folder(encoder: _gpuSession, decoder: _gpuSession),
            backend: PreferredBackend.cpu,
          ),
        ),
        throwsA(isA<BackendInitException>()),
      );
      expect(log, isEmpty);
    });

    test(
      'a failed GPU probe fails the load, the CPU not being an option',
      () async {
        await expectLater(
          _create(
            _folder(encoder: _gpuSession, decoder: _gpuSession),
            failLoad: StateError('probe failed'),
          ),
          throwsA(
            isA<BackendInitException>().having(
              (e) => e.attempts.map((a) => a.backend),
              'attempts',
              contains(PreferredBackend.gpu),
            ),
          ),
        );
      },
    );

    test('a backend its runs have not passed on is skipped', () async {
      debugOnnxSttVerifiedHosts = {
        Abi.macosArm64: {PreferredBackend.cpu},
      };
      await expectLater(
        _create(
          _folder(encoder: _gpuSession, decoder: _gpuSession),
          device: 'WebGPU',
        ),
        throwsA(isA<BackendInitException>()),
      );
    });

    test(
      "Whisper's encoder section keeps a CPU attempt off a WebGPU folder",
      () {
        final config = {
          'model': {
            'type': 'whisper',
            'encoder': {'session_options': _gpuSession},
            'decoder': {'session_options': _gpuSession},
          },
        };
        expect(onnxCpuOffReason(config), contains('model.encoder'));
      },
    );
  });

  group('recognizer', () {
    test(
      'transcribes one at a time, in call order, with each prompt',
      () async {
        final (recognizer, _, client) = await _create(_folder());
        final first = recognizer.transcribe(Uint8List(4));
        final second = recognizer.transcribe(Uint8List(4), language: 'de');
        await pumpEventQueue();
        expect(client.transcripts, hasLength(1));
        client.transcripts[0].complete((text: ' one', capped: false));
        expect(await first, ' one');
        await pumpEventQueue();
        expect(client.transcripts, hasLength(2));
        client.transcripts[1].complete((text: ' zwei', capped: false));
        expect(await second, ' zwei');
        expect(client.prompts.last, whisperPrompt('de'));
        await recognizer.close();
      },
    );

    test('the default language is en, the setter checks the shape', () async {
      final (recognizer, _, client) = await _create(_folder());
      expect(recognizer.language, isNull);
      expect(() => recognizer.language = 'DE', throwsArgumentError);
      recognizer.language = 'fr';
      final done = recognizer.transcribe(Uint8List(4));
      await pumpEventQueue();
      client.transcripts.single.complete((text: '', capped: false));
      await done;
      expect(client.prompts.last, whisperPrompt('fr'));
      recognizer.language = null;
      final again = recognizer.transcribe(Uint8List(4));
      await pumpEventQueue();
      client.transcripts.last.complete((text: '', capped: false));
      await again;
      expect(client.prompts.last, whisperPrompt('en'));
      await recognizer.close();
    });

    test('a code the tokenizer lacks fails that call', () async {
      final (recognizer, _, client) = await _create(_folder());
      client.ids = 6;
      await expectLater(
        recognizer.transcribe(Uint8List(4), language: 'qq'),
        throwsArgumentError,
      );
      expect(client.heard, isEmpty);
      await recognizer.close();
    });

    test(
      'a transcript the token cap cut is said once per recognizer',
      () async {
        final said = <String>[];
        await runZoned(
          () async {
            final (recognizer, _, client) = await _create(_folder());
            for (var i = 0; i < 2; i++) {
              final done = recognizer.transcribe(Uint8List(4));
              await pumpEventQueue();
              client.transcripts.last.complete((text: ' cut', capped: true));
              expect(await done, ' cut');
            }
            final whole = recognizer.transcribe(Uint8List(4));
            await pumpEventQueue();
            client.transcripts.last.complete((text: ' whole', capped: false));
            await whole;
            await recognizer.close();
          },
          zoneSpecification: ZoneSpecification(
            print: (_, _, _, line) => said.add(line),
          ),
        );
        expect(
          said.where(
            (l) => l.contains("the recognizer's 128-token decode limit"),
          ),
          hasLength(1),
        );
      },
    );

    test('the clip goes over as a WAV of its first 30 s', () async {
      final (recognizer, _, client) = await _create(_folder());
      final done = recognizer.transcribe(Uint8List(whisperWindowSamples * 3));
      await pumpEventQueue();
      expect(client.heard.single.length, 44 + whisperWindowSamples * 2);
      client.transcripts.single.complete((text: '', capped: false));
      await done;
      expect(await recognizer.transcribe(Uint8List(1)), '');
      await recognizer.close();
    });

    test('close lets the running one finish and fails the queued', () async {
      final (recognizer, _, client) = await _create(_folder());
      final running = recognizer.transcribe(Uint8List(4));
      final queued = recognizer.transcribe(Uint8List(4));
      await pumpEventQueue();
      final closing = recognizer.close();
      await pumpEventQueue();
      expect(client.shutdowns, 0);
      client.transcripts.single.complete((text: ' done', capped: false));
      expect(await running, ' done');
      await expectLater(queued, throwsStateError);
      await closing;
      expect(client.shutdowns, 1);
      expect(client.transcripts, hasLength(1));
      await expectLater(recognizer.transcribe(Uint8List(4)), throwsStateError);
    });
  });

  group('worker', () {
    test(
      'a load error a device may cause is a StateError, others not',
      () async {
        await expectLater(
          GenAiSttClient(
            workerEntry: _failingStateEntry,
          ).load('/m', providers: const [], probe: false),
          throwsStateError,
        );
        // The worker's own message, wrapped once: never "Unsupported
        // operation: Unsupported operation: no processor".
        await expectLater(
          GenAiSttClient(
            workerEntry: _failingErrorEntry,
          ).load('/m', providers: const [], probe: false),
          throwsA(
            isA<UnsupportedError>().having(
              (e) => e.message,
              'message',
              'no processor',
            ),
          ),
        );
        await expectLater(
          GenAiSttClient(
            workerEntry: _failingStateEntry,
          ).load('/m', providers: const [], probe: false),
          throwsA(
            isA<StateError>().having((e) => e.message, 'message', 'no adapter'),
          ),
        );
      },
    );

    test(
      'an English-only tokenizer is refused at load, before the probe',
      () async {
        // The scripted probe throws a StateError: a check that ran after it,
        // or not at all, would not give this UnsupportedError.
        await expectLater(
          GenAiSttClient(
            workerEntry: _englishOnlyEntry,
          ).load('/m', providers: const [], probe: true),
          throwsA(
            isA<UnsupportedError>().having(
              (e) => e.message,
              'message',
              allOf(
                startsWith('The Whisper folder /m is English-only'),
                contains('50257'),
              ),
            ),
          ),
        );
        // A CPU attempt runs no probe, and is refused the same.
        await expectLater(
          GenAiSttClient(
            workerEntry: _englishOnlyEntry,
          ).load('/m', providers: const [], probe: false),
          throwsA(
            isA<UnsupportedError>().having(
              (e) => e.message,
              'message',
              startsWith('The Whisper folder /m is English-only'),
            ),
          ),
        );
        // A multilingual one loads, probe included.
        final client = GenAiSttClient(workerEntry: _scriptedEntry);
        await client.load('/m', providers: const [], probe: true);
        await client.shutdown();
      },
    );

    test("the worker logs at the spawner's level", () async {
      final source = runtimeLogLevelSource;
      addTearDown(() => runtimeLogLevelSource = source);
      runtimeLogLevelSource = () => RuntimeLogLevel.verbose;
      final client = GenAiSttClient(workerEntry: _scriptedEntry);
      addTearDown(client.shutdown);
      await client.load('/m', providers: const [], probe: false);
      final heard = await client.transcribe(Uint8List(0), 'logLevel');
      expect(heard.text, 'verbose');
    });

    test(
      'a worker that cannot start fails the load, and shutdown returns',
      () async {
        // A ReceivePort cannot be sent to another isolate: the spawn throws.
        final unsendable = ReceivePort();
        addTearDown(unsendable.close);
        final client = GenAiSttClient(
          workerEntry: (init) async => unsendable.sendPort.send(init.modelDir),
        );
        await expectLater(
          client.load('/m', providers: const [], probe: false),
          throwsStateError,
        );
        await client.shutdown().timeout(const Duration(seconds: 5));
      },
    );

    test('requests run in order and their errors keep their kind', () async {
      final client = GenAiSttClient(workerEntry: _scriptedEntry);
      await client.load('/m', providers: const ['WebGPU'], probe: true);
      expect(client.deviceType, 'WebGPU');
      expect(await client.promptIds('abcd'), 4);
      expect(await client.transcribe(Uint8List(3), 'p'), (
        text: 'probe=true providers=[WebGPU] wav=3 prompt=p',
        capped: false,
      ));
      expect((await client.transcribe(Uint8List(0), 'capped')).capped, isTrue);
      await expectLater(
        client.transcribe(Uint8List(0), 'argument'),
        throwsA(
          isA<ArgumentError>().having((e) => e.message, 'message', 'bad'),
        ),
      );
      // What a RangeError or ArgumentError.value says beyond its message
      // crosses the isolate with it.
      await expectLater(
        client.transcribe(Uint8List(0), 'range'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '${e.message}',
            'message',
            allOf(contains('index'), contains('0..3'), contains('5')),
          ),
        ),
      );
      await expectLater(
        client.transcribe(Uint8List(0), 'value'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '${e.message}',
            'message',
            allOf(contains('language'), contains('xx'), contains('unknown')),
          ),
        ),
      );
      await expectLater(
        client.transcribe(Uint8List(0), 'state'),
        throwsStateError,
      );
      await client.shutdown();
      await expectLater(client.promptIds('x'), throwsStateError);
    });

    test(
      'a worker that ends on its own fails what waits and says so',
      () async {
        final client = GenAiSttClient(workerEntry: _scriptedEntry);
        final ended = Completer<String>();
        client.onUnexpectedExit = ended.complete;
        await client.load('/m', providers: const [], probe: false);
        await expectLater(
          client.transcribe(Uint8List(0), 'exit'),
          throwsStateError,
        );
        expect(await ended.future, contains('exited'));
      },
    );
  });
}

final class _ScriptedEngine implements GenAiSttEngine {
  _ScriptedEngine(
    this.init, {
    this.loadError,
    this.startId = whisperMultilingualStartId,
  });

  final GenAiSttWorkerInit init;
  final Object? loadError;
  @override
  final int startId;
  var _probed = false;

  @override
  String? get deviceType => init.providers.isEmpty ? 'CPU' : 'WebGPU';

  @override
  void load() {
    if (loadError case final error?) throw error;
  }

  @override
  void probe() {
    if (startId != whisperMultilingualStartId) {
      throw StateError('probed an English-only model');
    }
    _probed = true;
  }

  @override
  int promptIds(String prompt) => prompt.length;

  @override
  WhisperTranscript transcribe(Uint8List wav, String prompt) =>
      (text: _transcribe(wav, prompt), capped: prompt == 'capped');

  String _transcribe(Uint8List wav, String prompt) => switch (prompt) {
    'argument' => throw ArgumentError('bad'),
    'range' => throw RangeError.range(5, 0, 3, 'index'),
    'value' => throw ArgumentError.value('xx', 'language', 'unknown'),
    'state' => throw StateError('bad'),
    'exit' => Isolate.exit(),
    'logLevel' => runtimeLogLevel.name,
    _ =>
      'probe=$_probed providers=${init.providers} wav=${wav.length} '
          'prompt=$prompt',
  };

  @override
  void close() {}
}

Future<void> _scriptedEntry(GenAiSttWorkerInit init) =>
    serveGenAiSttWorker(init, _ScriptedEngine(init));

Future<void> _failingStateEntry(GenAiSttWorkerInit init) => serveGenAiSttWorker(
  init,
  _ScriptedEngine(init, loadError: StateError('no adapter')),
);

Future<void> _englishOnlyEntry(GenAiSttWorkerInit init) =>
    serveGenAiSttWorker(init, _ScriptedEngine(init, startId: 50257));

Future<void> _failingErrorEntry(GenAiSttWorkerInit init) => serveGenAiSttWorker(
  init,
  _ScriptedEngine(init, loadError: UnsupportedError('no processor')),
);
