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
      checkSttContainerModel(
        path,
        parseSttContainerMetadata(statefulMetadata),
        SttModelType.whisper,
      );
      checkSttContainerModel(
        path,
        parseSttContainerMetadata(statelessMetadata),
        SttModelType.whisper,
      );
    });

    test('refuses metadata that does not name the model', () {
      expect(
        () => checkSttContainerModel(
          path,
          const SttContainerMetadata(),
          SttModelType.whisper,
        ),
        refusedWith('its metadata does not say which model it is'),
      );
    });

    test('refuses a model type other than the installed one', () {
      expect(
        () => checkSttContainerModel(
          path,
          whisperMetadata,
          SttModelType.moonshine,
        ),
        refusedWith(
          'its metadata says whisper, but it is installed as moonshine',
        ),
      );
      expect(
        () => checkSttContainerModel(
          path,
          const SttContainerMetadata(modelTypeField: 4),
          SttModelType.whisper,
        ),
        refusedWith('its metadata says qwen3_asr'),
      );
    });

    test('refuses decode fields STT has not run', () {
      expect(
        () => checkSttContainerModel(
          path,
          const SttContainerMetadata(modelTypeField: 1, statefullyAfter: 4),
          SttModelType.whisper,
        ),
        refusedWith('decodes statefully after 4 tokens'),
      );
      expect(
        () => checkSttContainerModel(
          path,
          const SttContainerMetadata(modelTypeField: 1, skipUntilTokenId: 7),
          SttModelType.whisper,
        ),
        refusedWith('skips output until token 7'),
      );
    });
  });

  group('checkSttContainerTokens', () {
    test('accepts the profile\'s prompt, or none', () {
      tokens(whisperMetadata);
      tokens(const SttContainerMetadata(modelTypeField: 1));
    });

    test('does not compare the language slot', () {
      tokens(
        const SttContainerMetadata(
          modelTypeField: 1,
          startTokenIds: [50258, 50262, 50359, 50363],
        ),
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
    }) => resolveSttModelPath(
      modelPath: modelPath ?? container.path,
      tokenizerPath: tokenizerPath ?? tokenizer.path,
      profile: SttModelProfile.forType(type),
      type: type,
      cacheDir: cache(),
      readInfo: realReader ? null : (_) async => bundle ?? whisperContainer,
    );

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
      }, reason: 'no partial file left');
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

    test('a copy directory without a source file is kept', () async {
      final copy = await resolve();
      final writing = Directory('${File(copy).parent.parent.path}/0000-x-y');
      await writing.create();
      await File('${writing.path}/partial').writeAsBytes([1]);
      await container.setLastModified(DateTime(2020));
      await resolve();
      expect(writing.existsSync(), isTrue);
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
      await File(copy).writeAsBytes(Uint8List(128));
      expect(await resolve(), copy);
      expect(await File(copy).readAsBytes(), bytes.sublist(128, 256));
      // Right tail, the head never written (no TFL3 identifier).
      final headless = bytes.sublist(128, 256)..fillRange(0, 8, 0);
      await File(copy).writeAsBytes(headless);
      expect(await resolve(), copy);
      expect(await File(copy).readAsBytes(), bytes.sublist(128, 256));
      // Right identifier, wrong tail.
      final bad = bytes.sublist(128, 256)..[127] ^= 0xff;
      await File(copy).writeAsBytes(bad);
      expect(await resolve(), copy);
      expect(await File(copy).readAsBytes(), bytes.sublist(128, 256));
    });

    test('rewrites a large copy whose head was never written', () async {
      // Past the 4 KiB tail compare: only the TFL3 identifier tells.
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
      await File(
        copy,
      ).writeAsBytes(Uint8List.fromList(good)..fillRange(0, 8, 0));
      expect(await resolve(bundle: bundle), copy);
      expect(await File(copy).readAsBytes(), good);
      // TFL3 in place, another root offset: only the 8-byte compare tells.
      await File(copy).writeAsBytes(Uint8List.fromList(good)..[0] ^= 0xff);
      expect(await resolve(bundle: bundle), copy);
      expect(await File(copy).readAsBytes(), good);
    });

    test('a directory whose source is not an absolute path is kept', () async {
      final copy = await resolve();
      final stt = File(copy).parent.parent.path;
      final half = await Directory('$stt/1111-x-y').create();
      await File('${half.path}/source').writeAsString('');
      final relative = await Directory('$stt/2222-x-y').create();
      await File('${relative.path}/source').writeAsString('home/u/model');
      await container.setLastModified(DateTime(2020));
      await resolve();
      expect(half.existsSync(), isTrue);
      expect(relative.existsSync(), isTrue);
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
      'refuses a model type mismatch before reading the tokenizer',
      () async {
        await expectLater(
          resolve(
            type: SttModelType.moonshine,
            tokenizerPath: '${tmp.path}/missing.json',
          ),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message,
              'message',
              contains('its metadata says whisper'),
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
