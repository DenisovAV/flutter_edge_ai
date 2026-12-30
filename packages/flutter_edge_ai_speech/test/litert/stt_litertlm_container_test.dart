import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart' show SttModelType;
import 'package:flutter_edge_ai_speech/src/litert/stt_litertlm_container.dart';
import 'package:flutter_edge_ai_speech/src/model/stt_model_profile.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/litertlm_dart.dart';

/// `speech2text_metadata.pb` of litert-torch's stateful whisper-tiny export
/// (litert-torch-nightly 0.13.0.dev20261227): whisper, start tokens 50258
/// 50259 50359 50363, decode_statefully_after 1. litert-community's
/// published whisper_tiny_30s_i8_stateful.litertlm carries the same bytes.
final statefulMetadata = Uint8List.fromList([
  0x0a, 0x02, 0x0a, 0x00, 0x2a, 0x0c, 0xd2, 0x88, 0x03, 0xd3, 0x88, 0x03, //
  0xb7, 0x89, 0x03, 0xbb, 0x89, 0x03, 0x40, 0x01,
]);

/// The AsrMetadataProto section of litert-community's whisper_tiny_30s_i8
/// `.litertlm`: whisper and nothing else.
final statelessMetadata = Uint8List.fromList([0x0a, 0x02, 0x0a, 0x00]);

const prompt = [50258, 50259, 50359, 50363];
const eos = 50257;
const path = '/m/whisper.litertlm';

BundleSection section(
  String dataType,
  int begin,
  int end, {
  String? modelType,
  NpuStamp? npu,
}) => BundleSection(
  dataType: dataType,
  begin: begin,
  end: end,
  items: {'model_type': ?modelType},
  npuTarget: npu,
);

BundleInfo info(List<BundleSection> sections, {int? fileLength}) => BundleInfo(
  majorVersion: 1,
  minorVersion: 9,
  patchVersion: 0,
  systemMetadata: const {},
  sections: sections,
  fileLength: fileLength ?? sections.fold(0, (e, s) => s.end > e ? s.end : e),
);

final metadataSection = section('AsrMetadataProto', 16, 36);
final graphSection = section(
  'TFLiteModel',
  128,
  256,
  modelType: sttContainerGraphType,
);
final whisperContainer = info([
  metadataSection,
  section('HF_Tokenizer_Zlib', 64, 80),
  graphSection,
]);

const whisperMetadata = SttContainerMetadata(
  modelTypeField: 1,
  startTokenIds: prompt,
  stopTokenId: eos,
  statefullyAfter: 1,
);

void tokens(SttContainerMetadata metadata, {int? eosId = eos}) =>
    checkSttContainerTokens(
      path,
      metadata,
      SttModelType.whisper,
      promptIds: prompt,
      languagePromptIndex: 1,
      eosId: eosId,
    );

void model(
  SttContainerMetadata metadata, [
  SttModelType type = SttModelType.whisper,
]) =>
    checkSttContainerModel(path, metadata, type, SttModelProfile.forType(type));

Matcher refusedWith(String text) => throwsA(
  isA<ArgumentError>()
      .having((e) => e.invalidValue, 'path', path)
      .having((e) => e.message, 'message', contains(text)),
);

String baseName(String p) =>
    p.split(Platform.pathSeparator).last.split('/').last;

void main() {
  group('isSttContainerPath', () {
    test('a .litertlm is a container, a .tflite is not', () {
      expect(isSttContainerPath('/a/model.litertlm'), isTrue);
      expect(isSttContainerPath('/a/MODEL.LITERTLM'), isTrue);
      expect(isSttContainerPath('/a/model.tflite'), isFalse);
      expect(isSttContainerPath('/a/litertlm.tflite'), isFalse);
    });
  });

  group('parseSttContainerMetadata', () {
    test('reads the stateful export', () {
      final m = parseSttContainerMetadata(statefulMetadata);
      expect(m.modelTypeField, 1);
      expect(m.startTokenIds, prompt);
      expect(m.stopTokenId, isNull);
      expect(m.statefullyAfter, 1);
      expect(m.skipUntilTokenId, isNull);
    });

    test('reads the stateless litert-community file', () {
      final m = parseSttContainerMetadata(statelessMetadata);
      expect(m.modelTypeField, 1);
      expect(m.startTokenIds, isEmpty);
      expect(m.statefullyAfter, isNull);
    });

    test('reads unpacked start tokens, stop and skip-until tokens', () {
      final m = parseSttContainerMetadata(
        Uint8List.fromList([
          0x0a, 0x02, 0x1a, 0x00, // asr_model_type: field 3, moonshine
          0x28, 0x05, 0x28, 0x07, // decode_start_token_ids 5, 7 (unpacked)
          0x30, 0x09, // decode_stop_token_id 9
          0x38, 0x0b, // decode_skip_until_token_id 11
          0x48, 0x80, 0x01, // vocab_size 128, skipped
        ]),
      );
      expect(m.modelTypeField, 3);
      expect(m.startTokenIds, [5, 7]);
      expect(m.stopTokenId, 9);
      expect(m.skipUntilTokenId, 11);
    });

    test('reads the input fields', () {
      final m = parseSttContainerMetadata(
        Uint8List.fromList([
          0x0a, 0x02, 0x0a, 0x00, // whisper
          0x10, 0x80, 0x7d, // sample_rate_hz 16000
          0x18, 0xb0, 0xea, 0x01, // input_milliseconds 30000
          0x22, 0x08, // log_mel_spectrogram_config, 8 bytes:
          0x10, 0x80, 0x01, // n_mels 128
          0x35, 0x00, 0x00, 0x80, 0x3f, // preemphasis 1.0 (fixed32)
        ]),
      );
      expect(m.sampleRateHz, 16000);
      expect(m.inputMilliseconds, 30000);
      expect(m.logMelFields, {2: 128, 6: null});
    });

    test('a length past the end is a FormatException, however large', () {
      // Field 4 with a length of 2^63 - 1: `_at + length` wraps negative.
      expect(
        () => parseSttContainerMetadata(
          Uint8List.fromList([0x22, ...List.filled(8, 0xff), 0x7f]),
        ),
        throwsFormatException,
      );
      expect(
        () => parseSttContainerMetadata(Uint8List.fromList([0x22, 0x05, 0x10])),
        throwsFormatException,
      );
    });

    test('an empty message is all unset', () {
      final m = parseSttContainerMetadata(Uint8List(0));
      expect(m.modelTypeField, isNull);
      expect(m.startTokenIds, isEmpty);
    });

    test('truncated bytes are a FormatException', () {
      expect(
        () => parseSttContainerMetadata(
          Uint8List.sublistView(statefulMetadata, 0, 9),
        ),
        throwsFormatException,
      );
      expect(
        () => parseSttContainerMetadata(Uint8List.fromList([0x28, 0x80])),
        throwsFormatException,
      );
      expect(
        () => parseSttContainerMetadata(Uint8List.fromList([0x0f])),
        throwsFormatException,
      );
    });
  });

  group('checkSttContainerHeader', () {
    test('returns the graph and metadata sections', () {
      final (:graph, :metadata) = checkSttContainerHeader(
        path,
        whisperContainer,
      );
      expect((graph.begin, graph.end), (128, 256));
      expect((metadata.begin, metadata.end), (16, 36));
    });

    test('refuses an incomplete file', () {
      expect(
        () => checkSttContainerHeader(
          path,
          info(whisperContainer.sections.toList(), fileLength: 200),
        ),
        refusedWith('the download is incomplete'),
      );
    });

    test('refuses a container without the graph section', () {
      expect(
        () => checkSttContainerHeader(
          path,
          info([metadataSection, section('TFLiteModel', 128, 256)]),
        ),
        refusedWith('this one has tf_lite_prefill_decode'),
      );
      expect(
        () => checkSttContainerHeader(path, info([metadataSection])),
        refusedWith('this one has none'),
      );
    });

    test('refuses a second TFLiteModel section', () {
      expect(
        () => checkSttContainerHeader(
          path,
          info([
            ...whisperContainer.sections,
            section(
              'TFLiteModel',
              256,
              300,
              modelType: 'tf_lite_audio_encoder',
            ),
          ]),
        ),
        refusedWith(
          'this one has $sttContainerGraphType, tf_lite_audio_encoder',
        ),
      );
    });

    test('refuses a graph section too short to be a TFLite model', () {
      for (final end in [128, 135]) {
        expect(
          () => checkSttContainerHeader(
            path,
            info([
              metadataSection,
              section(
                'TFLiteModel',
                128,
                end,
                modelType: sttContainerGraphType,
              ),
            ]),
          ),
          refusedWith('is too short to be a TFLite model'),
          reason: '128..$end',
        );
      }
    });

    test('refuses a negative section offset', () {
      expect(
        () => checkSttContainerHeader(
          path,
          info([section('AsrMetadataProto', -8, 4), graphSection]),
        ),
        refusedWith('is not metadata'),
      );
    });

    test('refuses a graph compiled for an NPU', () {
      expect(
        () => checkSttContainerHeader(
          path,
          info([
            metadataSection,
            section(
              'TFLiteModel',
              128,
              256,
              modelType: sttContainerGraphType,
              npu: const NpuStamp(vendor: 'Qualcomm', soc: 'SM8750'),
            ),
          ]),
        ),
        refusedWith('compiled for the Qualcomm SM8750 NPU'),
      );
    });

    test('refuses a TFLiteWeights section', () {
      expect(
        () => checkSttContainerHeader(
          path,
          info([
            ...whisperContainer.sections,
            section('TFLiteWeights', 256, 300),
          ]),
        ),
        refusedWith('it holds 1 TFLiteWeights section(s)'),
      );
    });

    test('refuses no metadata section, or two', () {
      expect(
        () => checkSttContainerHeader(path, info([graphSection])),
        refusedWith('one AsrMetadataProto section; this one has 0'),
      );
      expect(
        () => checkSttContainerHeader(
          path,
          info([
            metadataSection,
            section('AsrMetadataProto', 40, 60),
            graphSection,
          ]),
        ),
        refusedWith('one AsrMetadataProto section; this one has 2'),
      );
    });

    test('refuses a metadata section too large to be metadata', () {
      expect(
        () => checkSttContainerHeader(
          path,
          info([
            section('AsrMetadataProto', 0, 64 * 1024 + 1),
            section(
              'TFLiteModel',
              70000,
              70100,
              modelType: sttContainerGraphType,
            ),
          ]),
        ),
        refusedWith('is not metadata'),
      );
    });
  });

  group('checkSttContainerModel', () {
    test('accepts the stateful and the stateless exports', () {
      model(parseSttContainerMetadata(statefulMetadata));
      model(parseSttContainerMetadata(statelessMetadata));
    });

    test('refuses a container installed as anything but whisper', () {
      for (final type in [SttModelType.moonshine, SttModelType.parakeet]) {
        expect(
          () => checkSttContainerType(path, type),
          refusedWith(
            'STT loads Whisper .litertlm containers only, and this one is '
            'installed as ${type.name}',
          ),
        );
        // The installed type is refused whatever the metadata says.
        expect(
          () => model(
            SttContainerMetadata(
              modelTypeField: type == SttModelType.moonshine ? 3 : 2,
            ),
            type,
          ),
          refusedWith('Whisper .litertlm containers only'),
          reason: type.name,
        );
      }
      checkSttContainerType(path, SttModelType.whisper);
    });

    test('refuses metadata that does not name the model', () {
      expect(
        () => model(const SttContainerMetadata()),
        refusedWith('its metadata does not say which model it is'),
      );
    });

    test('refuses a model type other than whisper in the metadata', () {
      expect(
        () => model(const SttContainerMetadata(modelTypeField: 3)),
        refusedWith(
          'its metadata says moonshine, but it is installed as whisper',
        ),
      );
      expect(
        () => model(const SttContainerMetadata(modelTypeField: 4)),
        refusedWith('its metadata says qwen3_asr'),
      );
    });

    test('refuses decode fields STT has not run', () {
      expect(
        () => model(
          const SttContainerMetadata(modelTypeField: 1, statefullyAfter: 4),
        ),
        refusedWith('decodes statefully after 4 tokens'),
      );
      expect(
        () => model(
          const SttContainerMetadata(modelTypeField: 1, skipUntilTokenId: 7),
        ),
        refusedWith('skips output until token 7'),
      );
    });

    test('accepts input fields equal to the whisper profile', () {
      model(
        const SttContainerMetadata(
          modelTypeField: 1,
          sampleRateHz: 16000,
          inputMilliseconds: 30000,
          logMelFields: {1: 400, 2: 80, 3: 3000, 14: 160},
        ),
      );
    });

    test('refuses input fields STT does not use', () {
      for (final (metadata, text) in [
        (
          const SttContainerMetadata(modelTypeField: 1, sampleRateHz: 8000),
          'sample_rate_hz 8000, but STT\'s whisper input has 16000',
        ),
        (
          const SttContainerMetadata(
            modelTypeField: 1,
            inputMilliseconds: 10000,
          ),
          'input_milliseconds 10000, but STT\'s whisper input has 30000',
        ),
        (
          // Whisper large-v3.
          const SttContainerMetadata(modelTypeField: 1, logMelFields: {2: 128}),
          'log_mel_spectrogram_config n_mels 128, but STT\'s whisper input '
              'has 80',
        ),
        (
          const SttContainerMetadata(
            modelTypeField: 1,
            logMelFields: {3: 1500},
          ),
          'n_frames 1500',
        ),
        (
          const SttContainerMetadata(modelTypeField: 1, logMelFields: {1: 512}),
          'n_fft 512',
        ),
        (
          const SttContainerMetadata(
            modelTypeField: 1,
            logMelFields: {14: 320},
          ),
          'hop_length 320',
        ),
        (
          const SttContainerMetadata(
            modelTypeField: 1,
            logMelFields: {6: null},
          ),
          'sets preemphasis, which STT does not read',
        ),
        (
          const SttContainerMetadata(modelTypeField: 1, logMelFields: {4: 400}),
          'sets fft_length, which STT does not read',
        ),
        (
          const SttContainerMetadata(modelTypeField: 1, logMelFields: {30: 1}),
          'sets field 30, which STT does not read',
        ),
        (
          // n_mels as a fixed32, not the varint STT compares.
          const SttContainerMetadata(
            modelTypeField: 1,
            logMelFields: {2: null},
          ),
          'sets n_mels, which STT does not read',
        ),
      ]) {
        expect(() => model(metadata), refusedWith(text), reason: text);
      }
    });
  });

  group('checkSttContainerTokens', () {
    test('accepts the profile\'s prompt, or none', () {
      tokens(whisperMetadata);
      tokens(const SttContainerMetadata(modelTypeField: 1));
    });

    test('refuses a language other than <|en|>', () {
      // <|de|>: STT would transcribe it as English.
      expect(
        () => tokens(
          const SttContainerMetadata(
            modelTypeField: 1,
            startTokenIds: [50258, 50261, 50359, 50363],
          ),
        ),
        refusedWith(
          'starts decoding in language token 50261; a container\'s default '
          'language must be <|en|> (50259)',
        ),
      );
      // The language and another slot: the tokenizer is not this model's.
      expect(
        () => tokens(
          const SttContainerMetadata(
            modelTypeField: 1,
            startTokenIds: [50258, 50261, 50359, 50364],
          ),
        ),
        refusedWith('the tokenizer is not this model\'s'),
      );
    });

    test('refuses start tokens the tokenizer does not give', () {
      for (final start in [
        [50258, 50259, 50359],
        [50257, 50259, 50359, 50363],
        [50258, 50259, 50359, 50364],
      ]) {
        expect(
          () => tokens(
            SttContainerMetadata(modelTypeField: 1, startTokenIds: start),
          ),
          refusedWith('the tokenizer is not this model\'s'),
          reason: '$start',
        );
      }
    });

    test('refuses a stop token the tokenizer does not give', () {
      expect(
        () => tokens(const SttContainerMetadata(stopTokenId: 50256)),
        refusedWith('stops decoding at 50256'),
      );
      expect(
        () =>
            tokens(const SttContainerMetadata(stopTokenId: 50256), eosId: null),
        refusedWith('profile has no stop token'),
      );
    });
  });

  group('resolveSttModelPath', () {
    late Directory tmp;
    late File container;
    late File tokenizer;
    late Uint8List bytes;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('stt_litertlm_');
      bytes = Uint8List(256);
      for (var i = 0; i < bytes.length; i++) {
        bytes[i] = i;
      }
      bytes.setRange(16, 36, statefulMetadata);
      bytes.setRange(132, 136, 'TFL3'.codeUnits);
      container = File('${tmp.path}/whisper.litertlm');
      await container.writeAsBytes(bytes);
      tokenizer = File('${tmp.path}/tokenizer.json');
      await tokenizer.writeAsString(
        jsonEncode({
          'model': {
            'vocab': {'Ġ': 220},
          },
          'added_tokens': [
            {'id': 50257, 'content': '<|endoftext|>'},
            {'id': 50258, 'content': '<|startoftranscript|>'},
            {'id': 50259, 'content': '<|en|>'},
            {'id': 50359, 'content': '<|transcribe|>'},
            {'id': 50363, 'content': '<|notimestamps|>'},
          ],
        }),
      );
    });

    tearDown(() => tmp.delete(recursive: true));

    Directory cache() => Directory('${tmp.path}/cache');

    Future<String> resolve({
      String? modelPath,
      BundleInfo? bundle,
      SttModelType type = SttModelType.whisper,
      String? tokenizerPath,
      bool realReader = false,
      Future<void> Function(File record)? beforeRecord,
      Future<void> Function(File copy)? afterPlace,
    }) => resolveSttModelPath(
      modelPath: modelPath ?? container.path,
      tokenizerPath: tokenizerPath ?? tokenizer.path,
      profile: SttModelProfile.forType(type),
      type: type,
      cacheDir: cache(),
      readInfo: realReader ? null : (_) async => bundle ?? whisperContainer,
      beforeRecord: beforeRecord,
      afterPlace: afterPlace,
    );

    /// Writes [bytes] over [file], as a corrupting writer would, and moves
    /// its modification time a second on: a coarse mtime clock (4-10 ms on
    /// older Linux tmpfs) could otherwise stamp the same time as the check.
    Future<void> rewrite(String file, List<int> bytes) async {
      final before = await File(file).lastModified();
      await File(file).writeAsBytes(bytes);
      await File(file).setLastModified(before.add(const Duration(seconds: 1)));
    }

    /// Overwrites part of [file] in place.
    Future<void> overwrite(String file, int at, List<int> with_) async {
      final bytes = await File(file).readAsBytes();
      bytes.setRange(at, at + with_.length, with_);
      await rewrite(file, bytes);
    }

    /// Makes everything in [dir] look untouched for two hours.
    Future<void> age(Directory dir) async {
      final old = DateTime.now().subtract(const Duration(hours: 2));
      for (final f in dir.listSync().whereType<File>()) {
        await f.setLastModified(old);
      }
    }

    List<File> cachedFiles() => cache().existsSync()
        ? cache().listSync(recursive: true).whereType<File>().toList()
        : const [];

    test('a .tflite path is returned as is, nothing read', () async {
      final model = '${tmp.path}/model.tflite';
      expect(
        await resolveSttModelPath(
          modelPath: model,
          tokenizerPath: '${tmp.path}/missing.json',
          profile: const SttModelProfile.whisper(),
          type: SttModelType.whisper,
          cacheDir: cache(),
          readInfo: (_) => fail('read a .tflite as a container'),
        ),
        model,
      );
    });

    test('copies the graph section once and reuses the copy', () async {
      final copy = await resolve();
      expect(baseName(copy), '$sttContainerGraphType.tflite');
      expect(File(copy).parent.parent.path, endsWith('stt'));
      expect(await File(copy).readAsBytes(), bytes.sublist(128, 256));

      final modified = await File(copy).lastModified();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(await resolve(), copy);
      expect(await File(copy).lastModified(), modified);
      expect(cachedFiles().map((f) => baseName(f.path)).toSet(), {
        '$sttContainerGraphType.tflite',
        'source',
        'verified',
      }, reason: 'no partial file left');
      final verified = File(
        '${File(copy).parent.path}/verified',
      ).readAsLinesSync();
      expect(verified[0], '128');
      expect(
        verified[1],
        '${(await File(copy).lastModified()).microsecondsSinceEpoch}',
      );
      expect(
        File('${File(copy).parent.path}/source').readAsStringSync(),
        container.absolute.path,
      );
    });

    test(
      'a copy whose container is gone is deleted by the next load',
      () async {
        final gone = File('${tmp.path}/gone.litertlm');
        await gone.writeAsBytes(bytes);
        final goneCopy = await resolve(modelPath: gone.path);
        final kept = await resolve();
        expect(
          File(goneCopy).existsSync(),
          isTrue,
          reason: 'its container exists',
        );
        await gone.delete();
        // The reuse path sweeps too.
        expect(await resolve(), kept);
        expect(Directory(File(goneCopy).parent.path).existsSync(), isFalse);
        expect(File(kept).existsSync(), isTrue);
      },
    );

    test('a directory without a source is kept until it is stale', () async {
      final copy = await resolve();
      final stt = File(copy).parent.parent.path;
      final writing = await Directory('$stt/0000-x-y').create();
      await File('${writing.path}/a.partial').writeAsBytes([1]);
      await resolve();
      expect(writing.existsSync(), isTrue, reason: 'a writer at work');
      await age(writing);
      await resolve();
      expect(writing.existsSync(), isFalse, reason: 'a writer that died');
    });

    test('stale .partial files are deleted from every directory', () async {
      final gone = File('${tmp.path}/other.litertlm');
      await gone.writeAsBytes(bytes);
      final otherCopy = await resolve(modelPath: gone.path);
      final copy = await resolve();
      final stale = [
        File('${File(otherCopy).parent.path}/x.tflite.1.2.partial'),
        File('${File(copy).parent.path}/source.1.2.partial'),
      ];
      final fresh = File('${File(otherCopy).parent.path}/y.tflite.1.2.partial');
      for (final f in [...stale, fresh]) {
        await f.writeAsBytes([1]);
      }
      for (final f in stale) {
        await f.setLastModified(
          DateTime.now().subtract(const Duration(hours: 2)),
        );
      }
      await resolve();
      expect(stale.map((f) => f.existsSync()), [false, false]);
      expect(fresh.existsSync(), isTrue);
      expect(
        File(otherCopy).existsSync(),
        isTrue,
        reason: 'its container exists',
      );
    });

    test('the cache is swept before the copy is written', () async {
      final first = await resolve();
      // A new version of the container whose copy fails: the old copy is
      // gone all the same, so a full disk is not kept full.
      await container.setLastModified(DateTime(2020));
      await expectLater(
        resolve(
          bundle: info([
            metadataSection,
            section('TFLiteModel', 128, 512, modelType: sttContainerGraphType),
          ]),
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(Directory(File(first).parent.path).existsSync(), isFalse);
    });

    test('a copy written to after its check is rewritten', () async {
      final big = Uint8List(16384);
      for (var i = 0; i < big.length; i++) {
        big[i] = i * 7;
      }
      big.setRange(16, 36, statefulMetadata);
      await container.writeAsBytes(big);
      final bundle = info([
        metadataSection,
        section('TFLiteModel', 4096, 12288, modelType: sttContainerGraphType),
      ], fileLength: big.length);
      final good = big.sublist(4096, 12288);
      final copy = await resolve(bundle: bundle);
      // Zeros in the middle: the head, the tail and the length unchanged.
      await overwrite(copy, 4000, Uint8List(64));
      expect(await resolve(bundle: bundle), copy);
      expect(await File(copy).readAsBytes(), good);
    });

    test('a copy without its verified record is rewritten', () async {
      final copy = await resolve();
      final record = File('${File(copy).parent.path}/verified');
      await record.delete();
      final modified = await File(copy).lastModified();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(await resolve(), copy);
      expect(record.existsSync(), isTrue);
      expect(await File(copy).lastModified(), isNot(modified));
    });

    test('an unreadable verified record is rewritten', () async {
      final copy = await resolve();
      final record = File('${File(copy).parent.path}/verified');
      await record.writeAsBytes([0xff, 0xfe, 0xfd]); // not UTF-8
      expect(await resolve(), copy);
      expect(record.readAsLinesSync().first, '128');
    });

    test(
      'a record that cannot be written fails before the copy is in place',
      () async {
        await expectLater(
          resolve(
            beforeRecord: (record) async {
              expect(
                cachedFiles().map((f) => baseName(f.path)),
                isNot(contains('$sttContainerGraphType.tflite')),
                reason: 'the record comes first',
              );
              // A directory at the record's path: the real write fails.
              await Directory(record.path).create();
            },
          ),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.message,
              'message',
              contains('could not copy the 128-byte model section'),
            ),
          ),
        );
        expect(cachedFiles(), isEmpty, reason: 'nothing left behind');
      },
    );

    test(
      'a failed load leaves a copy another load renamed over its own',
      () async {
        final copy = await resolve();
        final dir = File(copy).parent.path;
        await File(copy).delete();
        await File('$dir/verified').delete();
        // A directory where the record goes: its rename fails.
        await Directory('$dir/verified/x').create(recursive: true);
        final other = Uint8List.fromList(
          bytes.sublist(128, 256).reversed.toList(),
        );
        await expectLater(
          resolve(
            afterPlace: (placed) async {
              // Another load's copy, renamed over this load's: same length,
              // another modification time.
              final theirs = File('$dir/theirs');
              await theirs.writeAsBytes(other);
              await theirs.setLastModified(DateTime(2020));
              await theirs.rename(placed.path);
            },
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(await File(copy).readAsBytes(), other, reason: 'theirs is kept');
      },
    );

    test('a failed load leaves a copy it did not place', () async {
      final copy = await resolve();
      // Another load's copy between its two renames: in place, no record.
      await File('${File(copy).parent.path}/verified').delete();
      await expectLater(
        resolve(
          beforeRecord: (record) =>
              throw FileSystemException('No space left on device', record.path),
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(await File(copy).readAsBytes(), bytes.sublist(128, 256));
    });

    test('a record that cannot be put in place fails the load', () async {
      final copy = await resolve();
      final dir = File(copy).parent.path;
      await File(copy).delete();
      await File('$dir/verified').delete();
      // A directory where the record goes: its rename fails.
      await Directory('$dir/verified/x').create(recursive: true);
      await expectLater(
        resolve(),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains('could not copy the 128-byte model section'),
          ),
        ),
      );
      expect(
        cachedFiles().map((f) => baseName(f.path)),
        isNot(contains('$sttContainerGraphType.tflite')),
        reason: 'this load\'s copy is deleted',
      );
      expect(cachedFiles().where((f) => f.path.endsWith('.partial')), isEmpty);
    });

    test('a directory whose source cannot be read is kept', () async {
      final copy = await resolve();
      final stt = File(copy).parent.parent.path;
      final bad = await Directory('$stt/3333-x-y').create();
      await File('${bad.path}/source').writeAsBytes([0xff, 0xfe]);
      await File('${bad.path}/x.tflite.1.2.partial').writeAsBytes([1]);
      await age(bad);
      await resolve();
      expect(bad.existsSync(), isTrue, reason: 'maybe a good copy');
      expect(
        File('${bad.path}/x.tflite.1.2.partial').existsSync(),
        isFalse,
        reason: 'its stale partials still go',
      );
    });

    test('rewrites a copy of the wrong length', () async {
      final copy = await resolve();
      await File(copy).writeAsBytes([1, 2, 3]);
      expect(await resolve(), copy);
      expect(await File(copy).readAsBytes(), bytes.sublist(128, 256));
    });

    test('rewrites a copy of the right length but other bytes', () async {
      final copy = await resolve();
      // A copy whose blocks never reached the disk: zeros, right length.
      await rewrite(copy, Uint8List(128));
      expect(await resolve(), copy);
      expect(await File(copy).readAsBytes(), bytes.sublist(128, 256));
      // Right tail, the head never written (no TFL3 identifier).
      final headless = bytes.sublist(128, 256)..fillRange(0, 8, 0);
      await rewrite(copy, headless);
      expect(await resolve(), copy);
      expect(await File(copy).readAsBytes(), bytes.sublist(128, 256));
      // Right identifier, wrong tail.
      final bad = bytes.sublist(128, 256)..[127] ^= 0xff;
      await rewrite(copy, bad);
      expect(await resolve(), copy);
      expect(await File(copy).readAsBytes(), bytes.sublist(128, 256));
    });

    test('rewrites a large copy whose head was never written', () async {
      // A large section: the head written over, the rest the section's.
      final big = Uint8List(16384);
      for (var i = 0; i < big.length; i++) {
        big[i] = i * 7;
      }
      big.setRange(16, 36, statefulMetadata);
      big.setRange(4100, 4104, 'TFL3'.codeUnits);
      await container.writeAsBytes(big);
      final bundle = info([
        metadataSection,
        section('TFLiteModel', 4096, 12288, modelType: sttContainerGraphType),
      ], fileLength: big.length);
      final copy = await resolve(bundle: bundle);
      final good = big.sublist(4096, 12288);
      expect(await File(copy).readAsBytes(), good);
      await rewrite(copy, Uint8List.fromList(good)..fillRange(0, 8, 0));
      expect(await resolve(bundle: bundle), copy);
      expect(await File(copy).readAsBytes(), good);
      // TFL3 in place, another root offset.
      await rewrite(copy, Uint8List.fromList(good)..[0] ^= 0xff);
      expect(await resolve(bundle: bundle), copy);
      expect(await File(copy).readAsBytes(), good);
    });

    test('a source that is not an absolute path counts as none', () async {
      final copy = await resolve();
      final stt = File(copy).parent.parent.path;
      final half = await Directory('$stt/1111-x-y').create();
      await File('${half.path}/source').writeAsString('');
      final relative = await Directory('$stt/2222-x-y').create();
      await File('${relative.path}/source').writeAsString('home/u/model');
      await resolve();
      expect(half.existsSync(), isTrue);
      expect(relative.existsSync(), isTrue);
      await age(half);
      await age(relative);
      await resolve();
      expect(half.existsSync(), isFalse);
      expect(relative.existsSync(), isFalse);
    });

    test(
      'a replaced container gets a new copy, the old one is deleted',
      () async {
        final first = await resolve();
        await container.setLastModified(DateTime(2020));
        final second = await resolve();
        expect(second, isNot(first));
        expect(File(second).existsSync(), isTrue);
        expect(Directory(File(first).parent.path).existsSync(), isFalse);
      },
    );

    test('a container of the same name elsewhere keeps its own copy', () async {
      final first = await resolve();
      final elsewhere = await Directory('${tmp.path}/other').create();
      final other = File('${elsewhere.path}/whisper.litertlm');
      await other.writeAsBytes(bytes);
      await other.setLastModified(DateTime(2020));
      final second = await resolve(modelPath: other.path);
      expect(second, isNot(first));
      expect(File(first).existsSync(), isTrue);
      expect(File(second).existsSync(), isTrue);
    });

    test(
      'refuses a container installed as moonshine before reading it',
      () async {
        await expectLater(
          resolveSttModelPath(
            modelPath: container.path,
            tokenizerPath: '${tmp.path}/missing.json',
            profile: const SttModelProfile.moonshine(),
            type: SttModelType.moonshine,
            cacheDir: cache(),
            readInfo: (_) => fail('read a moonshine container'),
          ),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message,
              'message',
              contains('Whisper .litertlm containers only'),
            ),
          ),
        );
        expect(cachedFiles(), isEmpty, reason: 'nothing copied when refused');
      },
    );

    test(
      'refuses a model type mismatch before reading the tokenizer',
      () async {
        bytes.setRange(16, 20, [0x0a, 0x02, 0x1a, 0x00]); // moonshine
        await container.writeAsBytes(bytes);
        await expectLater(
          resolve(tokenizerPath: '${tmp.path}/missing.json'),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message,
              'message',
              contains('its metadata says moonshine'),
            ),
          ),
        );
        expect(cachedFiles(), isEmpty, reason: 'nothing copied when refused');
      },
    );

    test('refuses an incomplete file before reading its metadata', () async {
      await expectLater(
        resolve(
          bundle: info([
            section('AsrMetadataProto', 250, 300),
            graphSection,
          ], fileLength: 256),
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('the download is incomplete'),
          ),
        ),
      );
    });

    test('unreadable metadata is refused naming the section', () async {
      bytes.setRange(16, 18, [0x2a, 0x7f]);
      await container.writeAsBytes(bytes);
      await expectLater(
        resolve(),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('its AsrMetadataProto section could not be read'),
          ),
        ),
      );
    });

    test('a file that is not a container is an ArgumentError', () async {
      await expectLater(
        resolve(realReader: true),
        throwsA(
          isA<ArgumentError>()
              .having((e) => e.invalidValue, 'path', container.path)
              .having(
                (e) => e.message,
                'message',
                contains('it is not a readable .litertlm container'),
              ),
        ),
      );
    });

    test(
      'a short copy fails naming the container and leaves no file',
      () async {
        final bundle = info([
          metadataSection,
          section('TFLiteModel', 128, 512, modelType: sttContainerGraphType),
        ]);
        await expectLater(
          resolve(bundle: bundle),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('could not copy the 384-byte model section'),
                contains(container.path),
              ),
            ),
          ),
        );
        expect(cachedFiles(), isEmpty, reason: 'no partial file left');
      },
    );
  });
}
