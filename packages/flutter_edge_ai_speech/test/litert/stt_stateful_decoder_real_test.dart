// Real-model check of #949: a stateless and a stateful export of one Whisper
// checkpoint give the same token ids for the bundled clip, through SttCore on
// the host CPU.
//
// The files are not in the repo. STT_STATEFUL_DIR names a directory with
// `tokenizer.json` (openai/whisper-tiny's, which base shares) and, per size,
// `whisper_<size>_30s_f32.tflite` (the catalog's stateless file) and
// `whisper_<size>_stateful_f32.tflite` (litert-torch's `asr_model.tflite`:
// `python -m litert_torch.generative.export_hf openai/whisper-<size>
// --task=automatic_speech_recognition --quantization_recipe=None
// --input_sec=30 --keep_temporary_files=True`). Without it, or without a
// size's pair, that test is skipped.
//
// The `.litertlm` cases need, beside them, `whisper_<size>_stateful_f32
// .litertlm` (the same export's `model.litertlm`) and litert-community's
// `whisper_tiny_30s_i8.tflite`, `whisper_tiny_30s_i8.litertlm` and
// `whisper_tiny_30s_i8_stateful.litertlm`: the container's graph is copied
// out by `resolveSttModelPath` and must transcribe as the bare file does.
@Tags(['whisper-artifacts'])
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart'
    show PreferredBackend, SttModelType;
import 'package:flutter_edge_ai_speech/src/litert/litert_speech_recognizer.dart'
    show pcm16LEToFloat32;
import 'package:flutter_edge_ai_speech/src/litert/stt_core.dart';
import 'package:flutter_edge_ai_speech/src/litert/stt_decoder_shape.dart';
import 'package:flutter_edge_ai_speech/src/litert/stt_litertlm_container.dart';
import 'package:flutter_edge_ai_speech/src/model/stt_model_profile.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final dir = Platform.environment['STT_STATEFUL_DIR'];
  // 16 kHz mono PCM16 after a 44-byte header: "She had your dark suit in
  // greasy wash water all year."
  Float32List clip() => pcm16LEToFloat32(
    File('example/assets/test_audio.wav').readAsBytesSync().sublist(44),
  );

  Future<List<int>> tokens(String model) async {
    final core = await SttCore.load(
      modelPath: File(model).isAbsolute ? model : '$dir/$model',
      tokenizerPath: '$dir/tokenizer.json',
      profile: const SttModelProfile.whisper(),
      backend: PreferredBackend.cpu,
    );
    try {
      return core.transcribeTokens(clip());
    } finally {
      core.dispose();
    }
  }

  for (final size in ['tiny', 'base']) {
    test(
      'whisper-$size: stateless and stateful give the same tokens',
      () async {
        final stateless = 'whisper_${size}_30s_f32.tflite';
        final stateful = 'whisper_${size}_stateful_f32.tflite';
        if (dir == null ||
            !File('$dir/$stateless').existsSync() ||
            !File('$dir/$stateful').existsSync()) {
          markTestSkipped('STT_STATEFUL_DIR has no $stateless + $stateful');
          return;
        }
        final a = await tokens(stateless);
        final b = await tokens(stateful);
        // ignore: avoid_print
        print('whisper-$size ${a.length} tokens: $a');
        expect(a.length, greaterThan(4 + 5), reason: 'a sentence, not a stub');
        expect(b, a);
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }

  bool have(List<String> files) =>
      dir != null && files.every((f) => File('$dir/$f').existsSync());

  late Directory cache;
  setUp(() async {
    cache = await Directory.systemTemp.createTemp('stt_container_real_');
  });
  tearDown(() => cache.delete(recursive: true));

  Future<String> extract(String container) => resolveSttModelPath(
    modelPath: '$dir/$container',
    tokenizerPath: '$dir/tokenizer.json',
    profile: const SttModelProfile.whisper(),
    type: SttModelType.whisper,
    cacheDir: cache,
  );

  for (final size in ['tiny', 'base']) {
    test(
      'whisper-$size: the stateful .litertlm transcribes as its bare graph',
      () async {
        final bare = 'whisper_${size}_stateful_f32.tflite';
        final container = 'whisper_${size}_stateful_f32.litertlm';
        final stateless = 'whisper_${size}_30s_f32.tflite';
        if (!have([bare, container, stateless])) {
          markTestSkipped(
            'STT_STATEFUL_DIR has no $container + $bare + $stateless',
          );
          return;
        }
        final copy = await extract(container);
        expect(
          await File(copy).readAsBytes(),
          await File('$dir/$bare').readAsBytes(),
          reason: 'the copied section is the export\'s asr_model.tflite',
        );
        final a = await tokens(stateless);
        final b = await tokens(copy);
        expect(a.length, greaterThan(4 + 5));
        expect(b, a);
        expect(await extract(container), copy, reason: 'copied once');
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }

  test('litert-community whisper_tiny_30s_i8.litertlm transcribes as its bare '
      '.tflite', () async {
    const bare = 'whisper_tiny_30s_i8.tflite';
    const container = 'whisper_tiny_30s_i8.litertlm';
    if (!have([bare, container])) {
      markTestSkipped('STT_STATEFUL_DIR has no $container + $bare');
      return;
    }
    final a = await tokens(bare);
    final b = await tokens(await extract(container));
    expect(a.length, greaterThan(4 + 5));
    expect(b, a);
  }, timeout: const Timeout(Duration(minutes: 5)));

  // A separate int8 quantization of a stateful export, so its tokens are not
  // the stateless int8 file's: checked by its text and its decoder.
  test('litert-community whisper_tiny_30s_i8_stateful.litertlm loads stateful '
      'and transcribes the clip', () async {
    const container = 'whisper_tiny_30s_i8_stateful.litertlm';
    if (!have([container])) {
      markTestSkipped('STT_STATEFUL_DIR has no $container');
      return;
    }
    final core = await SttCore.load(
      modelPath: await extract(container),
      tokenizerPath: '$dir/tokenizer.json',
      profile: const SttModelProfile.whisper(),
      backend: PreferredBackend.cpu,
    );
    try {
      expect(core.decoderShape, isA<SttStatefulDecoder>());
      final text = core.transcribe(clip());
      // ignore: avoid_print
      print('$container: "$text"');
      expect(text, allOf(contains('She'), contains('greasy')));
      expect(text, contains('year'));
    } finally {
      core.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
