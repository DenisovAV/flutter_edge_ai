import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_stt_worker.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/load_probe_steps.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_execution_providers.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_stt_backend.dart';
import 'package:flutter_edge_ai_onnx/src/stt/whisper_policy.dart';
import 'package:flutter_test/flutter_test.dart';

/// A main-side client with no worker: records each load and answers as told.
class _FakeClient extends GenAiSttClient {
  _FakeClient(this.log, {this.failLoad, this.device, this.ids = 4});

  final List<String> log;
  final Object? failLoad;
  final String? device;
  int ids;
  final transcripts = <Completer<String>>[];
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
  Future<String> transcribe(Uint8List wav, String prompt) {
    heard.add(wav);
    final completer = Completer<String>();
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
  final recognizer = await OnnxSttBackend(
    backendFallback: fallback,
    clientFactory: () =>
        client = _FakeClient(log, failLoad: failLoad, device: device, ids: ids),
  ).createModel(_spec(dir), _config(dir, backend: backend));
  return (recognizer, log, client);
}

void main() {
  setUp(() {
    OnnxSttBackend.debugHost = (Abi.macosArm64, 'macos');
  });
  tearDown(() {
    OnnxSttBackend.debugHost = null;
    OnnxSttBackend.debugVerifiedHosts = null;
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
      final ids = whisperGreedyDecode(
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

    test('the loop stops when the runtime is done or at maxSteps', () {
      expect(decode(List.filled(10, 9), done: true), [9]);
      expect(decode(List.filled(10, 9), maxSteps: 2), [9, 9]);
    });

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
      OnnxSttBackend.debugHost = (Abi.linuxX64, 'linux');
      final dir = _folder();
      await expectLater(
        _create(dir),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            contains('linux'),
          ),
        ),
      );
    });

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
      await expectLater(
        OnnxSttBackend(
          clientFactory: () => _FakeClient(log),
        ).createModel(_spec(dir), _config(dir, language: 'de-DE')),
        throwsArgumentError,
      );
      expect(log, isEmpty);
    });

    test('a checkpoint without a language slot is refused', () async {
      await expectLater(
        _create(_folder(), ids: 2),
        throwsA(isA<UnsupportedError>()),
      );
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
      await expectLater(
        OnnxSttBackend(clientFactory: () => _FakeClient(log)).createModel(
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
      OnnxSttBackend.debugVerifiedHosts = {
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
        client.transcripts[0].complete(' one');
        expect(await first, ' one');
        await pumpEventQueue();
        expect(client.transcripts, hasLength(2));
        client.transcripts[1].complete(' zwei');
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
      client.transcripts.single.complete('');
      await done;
      expect(client.prompts.last, whisperPrompt('fr'));
      recognizer.language = null;
      final again = recognizer.transcribe(Uint8List(4));
      await pumpEventQueue();
      client.transcripts.last.complete('');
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

    test('the clip goes over as a WAV of its first 30 s', () async {
      final (recognizer, _, client) = await _create(_folder());
      final done = recognizer.transcribe(Uint8List(whisperWindowSamples * 3));
      await pumpEventQueue();
      expect(client.heard.single.length, 44 + whisperWindowSamples * 2);
      client.transcripts.single.complete('');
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
      client.transcripts.single.complete(' done');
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
        await expectLater(
          GenAiSttClient(
            workerEntry: _failingErrorEntry,
          ).load('/m', providers: const [], probe: false),
          throwsUnsupportedError,
        );
      },
    );

    test('requests run in order and their errors keep their kind', () async {
      final client = GenAiSttClient(workerEntry: _scriptedEntry);
      await client.load('/m', providers: const ['WebGPU'], probe: true);
      expect(client.deviceType, 'WebGPU');
      expect(await client.promptIds('abcd'), 4);
      expect(
        await client.transcribe(Uint8List(3), 'p'),
        'probe=true providers=[WebGPU] wav=3 prompt=p',
      );
      await expectLater(
        client.transcribe(Uint8List(0), 'argument'),
        throwsArgumentError,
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
  _ScriptedEngine(this.init, {this.loadError});

  final GenAiSttWorkerInit init;
  final Object? loadError;
  var _probed = false;

  @override
  String? get deviceType => init.providers.isEmpty ? 'CPU' : 'WebGPU';

  @override
  void load() {
    if (loadError case final error?) throw error;
  }

  @override
  void probe() => _probed = true;

  @override
  int promptIds(String prompt) => prompt.length;

  @override
  String transcribe(Uint8List wav, String prompt) => switch (prompt) {
    'argument' => throw ArgumentError('bad'),
    'state' => throw StateError('bad'),
    'exit' => Isolate.exit(),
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

Future<void> _failingErrorEntry(GenAiSttWorkerInit init) => serveGenAiSttWorker(
  init,
  _ScriptedEngine(init, loadError: UnsupportedError('no processor')),
);
