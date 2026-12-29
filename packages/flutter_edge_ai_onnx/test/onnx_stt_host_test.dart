// Host test: a REAL Whisper ORT-GenAI folder through `OnnxSttBackend`, the
// STT worker and ORT-GenAI's audio processor. Skipped unless given:
//   FLUTTER_GEMMA_ORT_GENAI_LIBS=<dir with libonnxruntime + -genai>
//   ONNX_STT_FOLDER=<a litetune `stt` export folder: cpu-* or webgpu-*>
//   ONNX_STT_BACKEND=cpu|gpu        (default: unset, the folder's own)
//   ONNX_STT_REF=<JSON {row id: {"audio": <WAV path>, "text": <transcript>}}>
//                 the transcripts the same folder gives in Python
//                 onnxruntime-genai with litetune's decode; every row must
//                 come out equal, and an empty reference fails
//   ONNX_STT_REF_LANGUAGE=<code>    the reference's language (default en)
//   ONNX_STT_EN_FOLDER=<the same export with an English-only tokenizer>
//                 (openai/whisper-tiny.en's tokenizer.json): refused at load
// A group with some of its variables set and others missing fails.
@Timeout(Duration(minutes: 20))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/flutter_edge_ai_onnx.dart';
import 'package:flutter_test/flutter_test.dart';

String? _env(String name) => switch (Platform.environment[name]) {
  final value? when value.isNotEmpty => value,
  _ => null,
};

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

void main() {
  final libs = _env('FLUTTER_GEMMA_ORT_GENAI_LIBS');
  final folder = _env('ONNX_STT_FOLDER');
  final ref = _env('ONNX_STT_REF');
  final skip = libs == null && folder == null
      ? 'set FLUTTER_GEMMA_ORT_GENAI_LIBS and ONNX_STT_FOLDER'
      : null;

  Future<SpeechRecognizer> load({String? from}) {
    final dir = from ?? folder;
    if (libs == null || dir == null) {
      fail('FLUTTER_GEMMA_ORT_GENAI_LIBS and ONNX_STT_FOLDER go together');
    }
    final backend = switch (_env('ONNX_STT_BACKEND')) {
      'cpu' => PreferredBackend.cpu,
      'gpu' => PreferredBackend.gpu,
      null => null,
      final other => fail('ONNX_STT_BACKEND=$other'),
    };
    final spec = SttModelSpec(
      name: 'whisper-onnx',
      modelSource: FileSource('$dir/genai_config.json'),
      tokenizerSource: FileSource('$dir/tokenizer.json'),
      sttModelType: SttModelType.whisper,
    );
    const stt = OnnxSttBackend();
    expect(stt.canHandle(spec), isTrue);
    return stt.createModel(
      spec,
      RuntimeConfig(
        maxTokens: 1024,
        modelPath: '$dir/genai_config.json',
        tokenizerPath: '$dir/tokenizer.json',
        preferredBackend: backend,
        language: _env('ONNX_STT_REF_LANGUAGE'),
      ),
    );
  }

  test(
    'transcripts equal the reference',
    skip: skip ?? (ref == null ? 'set ONNX_STT_REF' : null),
    () async {
      final rows = (jsonDecode(File(ref!).readAsStringSync()) as Map)
          .cast<String, Map>();
      final recognizer = await load();
      addTearDown(recognizer.close);
      final watch = Stopwatch()..start();
      final differ = <String>[];
      for (final MapEntry(key: id, value: row) in rows.entries) {
        final pcm = _pcmOf(File(row['audio'] as String).readAsBytesSync());
        final text = await recognizer.transcribe(pcm);
        if (text != row['text']) differ.add('$id: "$text" vs "${row['text']}"');
      }
      final equal = rows.length - differ.length;
      // ignore: avoid_print
      print(
        '$equal/${rows.length} transcripts equal the reference in '
        '${watch.elapsedMilliseconds} ms${differ.isEmpty ? '' : ': $differ'}',
      );
      expect(rows, isNotEmpty, reason: '$ref has no rows');
      expect(differ, isEmpty, reason: differ.join('\n'));
    },
  );

  final enFolder = _env('ONNX_STT_EN_FOLDER');
  test(
    'an English-only tokenizer is refused at load, before any backend runs',
    skip: skip ?? (enFolder == null ? 'set ONNX_STT_EN_FOLDER' : null),
    () async {
      final said = <String>[];
      await expectLater(
        runZoned(
          () => load(from: enFolder),
          zoneSpecification: ZoneSpecification(
            print: (_, _, _, line) => said.add(line),
          ),
        ),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            contains('English-only'),
          ),
        ),
      );
      // Not read as a backend failure: no fallback notice.
      expect(said.where((line) => line.contains('backend failed')), isEmpty);
    },
  );

  test(
    'a language the tokenizer lacks fails that call only',
    skip: skip,
    () async {
      final recognizer = await load();
      addTearDown(recognizer.close);
      final second = Uint8List(32000);
      await expectLater(
        recognizer.transcribe(second, language: 'qq'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '${e.message}',
            'message',
            contains('<|qq|>'),
          ),
        ),
      );
      expect(
        await recognizer.transcribe(second, language: 'de'),
        isA<String>(),
      );
      expect(() => recognizer.language = 'de-DE', throwsArgumentError);
    },
  );

  test(
    'close lets the running transcription finish and fails the queued',
    skip: skip,
    () async {
      final recognizer = await load();
      final clip = Uint8List(16000 * 2 * 3);
      final running = recognizer.transcribe(clip);
      final queued = recognizer.transcribe(clip);
      await Future<void>.delayed(Duration.zero);
      final closed = recognizer.close();
      expect(await running, isA<String>());
      await expectLater(queued, throwsStateError);
      await closed;
      await expectLater(recognizer.transcribe(clip), throwsStateError);
    },
  );
}
