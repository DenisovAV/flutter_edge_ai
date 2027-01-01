// ONNX speech-to-text in the app: Whisper ORT-GenAI folders (litetune's `stt`
// exports) through the public API — `FlutterEdgeAi.installStt()` from file
// and `getActiveStt()` — with `OnnxSttBackend` registered before
// `LiteRtSttBackend`, on the ORT-GenAI the app bundles. The app run of
// `flutter_edge_ai_onnx`'s `test/onnx_stt_host_test.dart`.
//
// Staged under `onnx_stt/` in the app's Documents (macOS:
// ~/Library/Containers/<bundle id>/Data/Documents/onnx_stt):
//   cpu/      a CPU export folder (litetune `cpu-*`)
//   webgpu/   a WebGPU export folder (litetune `webgpu-*`)
//   clips/    the clips the references name
//   cpu.json, webgpu.json
//             {row id: {"audio": "clips/<file>.wav", "text": <transcript>}}:
//             what the same folder gives in Python onnxruntime-genai with
//             litetune's decode; every row must come out equal
// ONNX_STT_DIR names another root (an app run with the sandbox off; Linux,
// or on Android a folder the app can read such as
// /data/local/tmp/flutter_gemma_test/onnx_stt, holding real folders, not
// symbolic links, which the app is not allowed to follow there).
// ONNX_STT_LANGUAGE (default en) is the references' language. A folder not
// staged fails its test; Linux and Android run the CPU test only (--plain-name).
//
//   flutter test integration_test/onnx_stt_test.dart -d macos \
//     --dart-define=ONNX_STT_LANGUAGE=sw
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_onnx/flutter_edge_ai_onnx.dart';
import 'package:flutter_edge_ai_speech/flutter_edge_ai_speech.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

const _language = String.fromEnvironment(
  'ONNX_STT_LANGUAGE',
  defaultValue: 'en',
);
const _dir = String.fromEnvironment('ONNX_STT_DIR');

void _say(String line) {
  // ignore: avoid_print
  print('[onnx stt] $line');
}

/// The PCM16 samples of a WAV file's `data` chunk.
Uint8List _pcmOf(Uint8List wav) {
  final view = ByteData.sublistView(wav);
  var at = 12;
  while (at + 8 <= wav.length) {
    final id = String.fromCharCodes(wav.sublist(at, at + 4));
    final size = view.getUint32(at + 4, Endian.little);
    if (id == 'data') return Uint8List.sublistView(wav, at + 8, at + 8 + size);
    at += 8 + size + (size & 1);
  }
  throw StateError('no data chunk');
}

/// The staged root; a missing folder or reference fails the test, so a run
/// with nothing staged never reads as passed.
Future<String> _staged(String name) async {
  final root = _dir.isNotEmpty
      ? _dir
      : '${(await getApplicationDocumentsDirectory()).path}/onnx_stt';
  final missing = [
    '$root/$name/genai_config.json',
    '$root/$name.json',
  ].where((path) => !File(path).existsSync()).toList();
  if (missing.isNotEmpty) fail('not staged: $missing; see the file header');
  return root;
}

Future<void> _run(
  String name,
  PreferredBackend backend, {
  required bool backendFallback,
}) async {
  final root = await _staged(name);
  await FlutterEdgeAi.initialize(
    sttBackends: [
      OnnxSttBackend(backendFallback: backendFallback),
      const LiteRtSttBackend(),
    ],
  );
  await FlutterEdgeAi.installStt()
      .modelFromFile('$root/$name/genai_config.json')
      .tokenizerFromFile('$root/$name/tokenizer.json')
      .ofType(SttModelType.whisper)
      .install();
  final load = Stopwatch()..start();
  final recognizer = await FlutterEdgeAi.getActiveStt(
    preferredBackend: backend,
    language: _language,
  );
  _say('$name: loaded on ${backend.name} in ${load.elapsedMilliseconds} ms');
  try {
    final rows =
        (jsonDecode(File('$root/$name.json').readAsStringSync())
                as Map<String, Object?>)
            .cast<String, Map<String, Object?>>();
    var equal = 0;
    final run = Stopwatch()..start();
    for (final MapEntry(key: id, value: row) in rows.entries) {
      final wav = File('$root/${row['audio']}').readAsBytesSync();
      final text = await recognizer.transcribe(_pcmOf(wav));
      if (text == row['text']) {
        equal++;
      } else {
        _say('$name $id: got <<<$text>>> want <<<${row['text']}>>>');
      }
    }
    _say(
      '$name: $equal/${rows.length} transcripts equal the reference in '
      '${run.elapsedMilliseconds} ms',
    );
    expect(equal, rows.length);
    expect(rows, isNotEmpty);
  } finally {
    await recognizer.close();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a CPU folder transcribes as in Python, on the CPU', (_) async {
    await _run('cpu', PreferredBackend.cpu, backendFallback: true);
  }, timeout: const Timeout(Duration(minutes: 15)));

  testWidgets('a WebGPU folder transcribes as in Python, on WebGPU only', (
    _,
  ) async {
    // Without fallback a load that does not end on WebGPU is refused, so a
    // pass is a GPU run.
    await _run('webgpu', PreferredBackend.gpu, backendFallback: false);
  }, timeout: const Timeout(Duration(minutes: 15)));
}
