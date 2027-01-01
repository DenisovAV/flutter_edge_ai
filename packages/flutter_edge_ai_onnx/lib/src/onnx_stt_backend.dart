import 'dart:async';
import 'dart:convert' show jsonDecode;
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';

import 'core_types.dart';
import 'ffi/gen_ai_stt_worker.dart';
import 'ffi/load_probe_steps.dart' show pcm16MonoWav;
import 'runtime/onnx_execution_providers.dart';
import 'onnx_stt_debug.dart';
import 'stt/onnx_stt_spec.dart';
import 'runtime/runtime_types.dart';
import 'runtime/whisper_policy.dart';
import 'runtime_log_binding.dart';

/// Speech-to-text for Whisper ORT-GenAI folders (litetune's `stt` export:
/// `genai_config.json` of type `whisper`, `encoder.onnx`, `decoder.onnx`,
/// `audio_processor_config.json`, `tokenizer.json`), through ORT-GenAI's
/// own audio processor and greedy decoding with Whisper's suppression, as
/// `flutter_edge_ai_speech` decodes a LiteRT Whisper: the prompt
/// `<|startoftranscript|><|lang|><|transcribe|><|notimestamps|>`, the first
/// 30 s of a clip, 128 tokens in all.
///
/// Register it with `FlutterEdgeAi.initialize(sttBackends: [OnnxSttBackend()])`
/// and install a local folder by its two files:
///
/// ```dart
/// await FlutterEdgeAi.installStt()
///     .modelFromFile('$dir/genai_config.json')
///     .tokenizerFromFile('$dir/tokenizer.json')
///     .ofType(SttModelType.whisper)
///     .install();
/// ```
///
/// It claims a Whisper spec whose model file is `genai_config.json`, at
/// priority 10, ahead of `flutter_edge_ai_speech`'s LiteRT backend. Batch
/// only: [SpeechRecognizer.streaming] is null.
///
/// Backends: a `cpu-*` folder runs on the CPU; a `webgpu-*` folder on
/// WebGPU (macOS). ORT-GenAI 0.20.0 sets the decoder's execution providers
/// only, and Whisper's encoder keeps its own, so a `gpu` request on a CPU
/// folder whose encoder declares the CPU (an empty provider list, as
/// litetune writes) runs the CPU (with a warning; [backendFallback] false
/// refuses it) and a CPU attempt on a WebGPU folder is refused. An encoder
/// with no `session_options` follows the decoder, so on macOS a CPU folder
/// whose encoder declares none is tried on WebGPU first for `gpu`, and for an
/// unset backend when its decoder names no provider either, and the load
/// probe decides. Hosts: macOS arm64 (CPU and
/// WebGPU), Linux x64 and Android arm64 (CPU only: unset runs the CPU, `gpu`
/// too, with a warning, or is refused with [backendFallback] false), the
/// hosts its runs have passed on; any other is refused naming that.
/// The web has no ORT-GenAI: there `createModel` throws [UnsupportedError].
class OnnxSttBackend implements SttBackendProvider {
  const OnnxSttBackend({this.backendFallback = true});

  /// Whether a folder that cannot load on a backend is tried on the next,
  /// as `OnnxEngine(backendFallback:)`: gpu → cpu, cpu alone; unset, the
  /// backend the folder's `genai_config.json` declares, then the CPU. With
  /// false, one attempt, and a failure throws a [BackendInitException].
  final bool backendFallback;

  @override
  String get name => 'ONNX STT';

  @override
  int get priority => 10;

  @override
  bool canHandle(SttModelSpec spec) => isOnnxWhisperSpec(spec);

  /// The hosts and backends speech-to-text has passed its runs on
  /// (`onnx_stt_host_test.dart`, the example's `onnx_stt_test.dart`). A host
  /// joins after both pass there on every backend it lists; Android, where
  /// the host test has no VM to run in, after the app test.
  static const _verifiedHosts = <Abi, Set<PreferredBackend>>{
    Abi.macosArm64: {PreferredBackend.cpu, PreferredBackend.gpu},
    Abi.linuxX64: {PreferredBackend.cpu},
    Abi.androidArm64: {PreferredBackend.cpu},
  };

  static Abi get _abi => debugOnnxSttHost?.$1 ?? Abi.current();
  static String get _platform =>
      debugOnnxSttHost?.$2 ?? Platform.operatingSystem;

  @override
  Future<SpeechRecognizer> createModel(
    SttModelSpec spec,
    RuntimeConfig config,
  ) async {
    // Core may hand the first backend a spec it synthesized: the claim is
    // checked again here.
    if (!canHandle(spec)) {
      throw ArgumentError.value(
        spec.name,
        'spec',
        'is not an ORT-GenAI Whisper folder (a Whisper spec whose model file '
            'is $onnxSttMarkerFile); OnnxSttBackend runs nothing else',
      );
    }
    final verified = (debugOnnxSttVerifiedHosts ?? _verifiedHosts)[_abi];
    if (verified == null) {
      throw UnsupportedError(
        'ONNX speech-to-text has not been run on $_platform ($_abi): '
        'OnnxSttBackend loads a Whisper folder on macOS arm64, Linux x64 and '
        'Android arm64 only, the hosts its device runs have passed on',
      );
    }
    final modelDir = File(config.modelPath).parent.path;
    final genAiConfig = _readFolder(modelDir, config.tokenizerPath);
    final language = config.language;
    if (language != null) checkWhisperLanguageShape(language);

    bindRuntimeLogToCore();
    final plan = planOnnxLoad(
      config.preferredBackend?.runtime,
      platform: _platform,
      fallback: backendFallback,
      declared: config.preferredBackend == null
          ? onnxDeclaredBackend(genAiConfig)
          : null,
      cpuOff: onnxCpuOffReason(genAiConfig),
      gpuOff: _encoderGpuOff(genAiConfig),
    );
    final providers = {
      for (final attempt in plan.attempts)
        attempt.backend.core: attempt.providers,
    };
    final (
      :client,
      :activeBackend,
    ) = await initializeWithBackendFallback<GenAiSttClient>(
      backends: [for (final backend in plan.backends) backend.core],
      logTag: _logTag,
      createClient: debugOnnxSttClientFactory ?? GenAiSttClient.new,
      initializeClient: (client, backend) async {
        final reason =
            plan.skipped[backend.runtime] ??
            (verified.contains(backend)
                ? null
                : 'speech-to-text on ${backend.name} has not been run on '
                      '$_platform');
        if (reason != null) throw _Skipped(reason);
        await client.load(
          modelDir,
          providers: providers[backend]!,
          // A GPU that creates the model but cannot run it fails here,
          // so the fallback moves on; the CPU runs no probe.
          probe: backend != PreferredBackend.cpu,
        );
      },
      shutdownClient: (client) => client.shutdown(),
      isAttemptFailure: (_) => true,
      isFatal: (error) =>
          error is Error && error is! StateError && error is! _Skipped,
      skipAttempt: (_, error) => error is _Skipped,
      skipNotice: (backend, error, rest) {
        final reason = (error as _Skipped).message;
        final next = rest.map((b) => b.name).join(' -> ');
        return backend == config.preferredBackend
            ? '${backend.name} was requested, but $reason — trying $next '
                  'instead.'
            : '${backend.name}, the next backend of the fallback, is not '
                  'available either: $reason — trying $next instead.';
      },
    );
    try {
      _checkDevice(client, activeBackend);
    } on Object {
      await client.shutdown();
      rethrow;
    }
    return OnnxSpeechRecognizer._(client, language);
  }

  /// [modelDir]'s decoded `genai_config.json`, after every check no backend
  /// can fix: a Whisper config, every file it names in the folder, the
  /// folder's own tokenizer, one provider for both sections.
  static Object? _readFolder(String modelDir, String? tokenizerPath) {
    final configFile = File('$modelDir/$onnxSttMarkerFile');
    final Object? config;
    try {
      config = jsonDecode(configFile.readAsStringSync());
    } on FileSystemException catch (e) {
      throw ArgumentError.value(
        configFile.path,
        'modelPath',
        'cannot be read (${e.message})',
      );
    } on FormatException catch (e) {
      throw ArgumentError.value(
        configFile.path,
        'modelPath',
        'is not JSON (at offset ${e.offset})',
      );
    }
    final model = config is Map ? config['model'] : null;
    final type = model is Map ? model['type'] : null;
    if (type != 'whisper') {
      throw UnsupportedError(
        '$modelDir is an ORT-GenAI folder of type "$type", not "whisper": '
        'OnnxSttBackend transcribes Whisper folders only',
      );
    }
    String? fileOf(String section) {
      final entry = model is Map ? model[section] : null;
      final name = entry is Map ? entry['filename'] : null;
      return name is String ? name : null;
    }

    final members = [
      ?fileOf('encoder'),
      ?fileOf('decoder'),
      'audio_processor_config.json',
      'tokenizer.json',
    ];
    for (final member in members) {
      if (!File('$modelDir/$member').existsSync()) {
        throw ArgumentError.value(
          modelDir,
          'modelPath',
          'has no $member beside $onnxSttMarkerFile: an ORT-GenAI folder '
              'loads whole. Install a local folder with '
              "installStt().modelFromFile('<dir>/$onnxSttMarkerFile')"
              ".tokenizerFromFile('<dir>/tokenizer.json'), which reads it in "
              'place (an asset or bundled install copies one file)',
        );
      }
    }
    final ownTokenizer = File('$modelDir/tokenizer.json');
    if (tokenizerPath == null ||
        !File(tokenizerPath).existsSync() ||
        !FileSystemEntity.identicalSync(tokenizerPath, ownTokenizer.path)) {
      throw ArgumentError.value(
        tokenizerPath,
        'tokenizerPath',
        'must be the folder\'s own ${ownTokenizer.path}: ORT-GenAI loads the '
            "folder's tokenizer, and another one would be silently unused",
      );
    }
    final decoder = onnxDeclaredBackend(config) ?? RuntimeBackend.cpu;
    final encoder = onnxSectionBackend(config, 'encoder', decoder);
    if (encoder != decoder) {
      throw UnsupportedError(
        '$modelDir: its decoder declares ${decoder.name} and its encoder '
        '${encoder?.name ?? 'an execution provider this package does not '
                'place'} (genai_config.json): ORT-GenAI 0.20.0 sets the '
        "decoder's providers only, so the two would run apart. Export the "
        'folder for one backend',
      );
    }
    return config;
  }

  /// Why a GPU attempt cannot run [config]'s Whisper encoder, or null: an
  /// encoder that keeps the CPU (its own `session_options` name none).
  static String? _encoderGpuOff(Object? config) =>
      onnxSectionBackend(config, 'encoder', RuntimeBackend.gpu) ==
          RuntimeBackend.gpu
      ? null
      : "the folder's audio encoder (genai_config.json model.encoder) keeps "
            "the CPU, and ORT-GenAI 0.20.0 sets only the decoder's execution "
            'providers; load its webgpu export for the GPU';

  /// A loaded model whose device is not [backend]'s: a warning, or without
  /// fallback a [BackendInitException].
  void _checkDevice(GenAiSttClient client, PreferredBackend backend) {
    final got = onnxBackendOfDeviceType(client.deviceType)?.core;
    if (got == backend) return;
    final what =
        'the model runs on ${got?.name ?? 'an unknown device'} (ORT-GenAI '
        'device type "${client.deviceType}")';
    if (!backendFallback) {
      throw BackendInitException(
        attempts: [
          BackendInitAttemptFailure(
            backend: backend,
            error: StateError('${backend.name} was requested, but $what'),
            stackTrace: StackTrace.current,
          ),
        ],
      );
    }
    // ignore: avoid_print
    print(
      '[flutter_edge_ai] WARNING: $_logTag ${backend.name} was loaded, but '
      '$what.',
    );
  }

  static const _logTag = '[OnnxSttBackend]';
}

final class _Skipped extends UnsupportedError {
  _Skipped(super.message);
}

/// A Whisper ORT-GenAI folder's [SpeechRecognizer]: one transcription at a
/// time, queued in call order, on a worker isolate.
final class OnnxSpeechRecognizer extends SpeechRecognizer {
  OnnxSpeechRecognizer._(this._client, String? language) {
    this.language = language;
    _client.onUnexpectedExit = (reason) {
      _deathReason = reason;
      unawaited(
        close().catchError((Object e) {
          // ignore: avoid_print
          print(
            '[flutter_edge_ai] WARNING: closing an ONNX speech recognizer '
            'whose worker ended failed: $e',
          );
        }),
      );
    };
  }

  final GenAiSttClient _client;
  String? _language;

  /// Whether a cut transcript was reported (once per recognizer).
  var _saidCapped = false;
  String? _deathReason;

  /// The end of the last transcription queued.
  Future<void> _tail = Future.value();

  @override
  String? get language => _language;

  /// Checks the code's shape; a well-formed code the checkpoint lacks is
  /// refused by the transcription that uses it, as on LiteRT.
  @override
  set language(String? value) {
    if (value != null) checkWhisperLanguageShape(value);
    _language = value;
  }

  @override
  Future<String> transcribe(Uint8List pcm16kMono, {String? language}) async {
    _checkOpen();
    final code = language ?? _language ?? whisperDefaultLanguage;
    checkWhisperLanguageShape(code);
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    try {
      await previous;
      // Queued behind a transcription that was running when the close
      // started: refused, the running one finishes.
      _checkOpen();
      final prompt = whisperPrompt(code);
      checkWhisperPromptIds(code, await _client.promptIds(prompt));
      final window = whisperWindow(pcm16kMono);
      if (window.length < 2) return '';
      final (:text, :capped) = await _client.transcribe(
        pcm16MonoWav(window),
        prompt,
      );
      if (capped && !_saidCapped) {
        _saidCapped = true;
        // ignore: avoid_print
        print(
          '[flutter_edge_ai] WARNING: [OnnxSttBackend] a transcript reached '
          "the recognizer's $whisperMaxTokens-token decode limit (the prompt "
          "included; LiteRT's Whisper uses the same) and was cut there; the "
          'clip may say more. Said once per recognizer.',
        );
      }
      return text;
    } finally {
      done.complete();
    }
  }

  void _checkOpen() {
    if (isClosing) {
      throw StateError(
        _deathReason == null
            ? 'The ONNX speech recognizer is closed'
            : 'The ONNX speech recognizer is closed: $_deathReason',
      );
    }
  }

  /// The transcription in flight finishes, the queued ones fail with a
  /// [StateError], then the worker frees the model.
  @override
  Future<void> closeModel() async {
    await _tail;
    await _client.shutdown();
  }
}
