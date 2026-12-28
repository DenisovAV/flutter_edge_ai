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
/// 50259 50359 50363, decode_statefully_after 1.
final statefulMetadata = Uint8List.fromList([
  0x0a, 0x02, 0x0a, 0x00, 0x2a, 0x0c, 0xd2, 0x88, 0x03, 0xd3, 0x88, 0x03, //
  0xb7, 0x89, 0x03, 0xbb, 0x89, 0x03, 0x40, 0x01,
]);

/// The AsrMetadataProto section of litert-community's whisper_tiny_30s_i8
/// `.litertlm`: whisper and nothing else.
final statelessMetadata = Uint8List.fromList([0x0a, 0x02, 0x0a, 0x00]);

const prompt = [50258, 50259, 50359, 50363];
const eos = 50257;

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

final whisperContainer = info([
  section('AsrMetadataProto', 16, 36),
  section('HF_Tokenizer_Zlib', 64, 80),
  section('TFLiteModel', 128, 256, modelType: sttContainerGraphType),
]);

BundleSection check(
  BundleInfo bundle, {
  SttContainerMetadata? metadata = const SttContainerMetadata(
    modelTypeField: 1,
    startTokenIds: prompt,
    stopTokenId: eos,
  ),
  SttModelType type = SttModelType.whisper,
}) => checkSttContainer(
  path: '/m/whisper.litertlm',
  info: bundle,
  metadata: metadata,
  type: type,
  promptIds: prompt,
  languagePromptIndex: 1,
  eosId: eos,
);

Matcher refusedWith(String text) => throwsA(
  isA<ArgumentError>()
      .having((e) => e.invalidValue, 'path', '/m/whisper.litertlm')
      .having((e) => e.message, 'message', contains(text)),
);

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
    });

    test('reads the stateless litert-community file', () {
      final m = parseSttContainerMetadata(statelessMetadata);
      expect(m.modelTypeField, 1);
      expect(m.startTokenIds, isEmpty);
    });

    test('reads unpacked start tokens and the stop token', () {
      // field 5 varint x2, field 6 varint, field 2 fixed... skipped field 9.
      final m = parseSttContainerMetadata(
        Uint8List.fromList([
          0x0a, 0x02, 0x1a, 0x00, // parakeet
          0x28, 0x05, 0x28, 0x07, // start 5, 7
          0x30, 0x09, // stop 9
          0x48, 0x80, 0x01, // vocab_size 128, skipped
        ]),
      );
      expect(m.modelTypeField, 3);
      expect(m.startTokenIds, [5, 7]);
      expect(m.stopTokenId, 9);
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

  group('checkSttContainer', () {
    test('returns the graph section', () {
      final graph = check(whisperContainer);
      expect((graph.begin, graph.end), (128, 256));
    });

    test('accepts a container without metadata or with an empty one', () {
      expect(check(whisperContainer, metadata: null).begin, 128);
      expect(
        check(whisperContainer, metadata: const SttContainerMetadata()).begin,
        128,
      );
    });

    test('does not compare the language slot', () {
      final graph = check(
        whisperContainer,
        metadata: const SttContainerMetadata(
          modelTypeField: 1,
          startTokenIds: [50258, 50262, 50359, 50363],
        ),
      );
      expect(graph.begin, 128);
    });

    test('refuses an incomplete file', () {
      expect(
        () => check(info(whisperContainer.sections.toList(), fileLength: 200)),
        refusedWith('the download is incomplete'),
      );
    });

    test('refuses a container without the graph section', () {
      expect(
        () => check(
          info([
            section('AsrMetadataProto', 16, 36),
            section('TFLiteModel', 128, 256),
          ]),
        ),
        refusedWith('this one has tf_lite_prefill_decode'),
      );
      expect(
        () => check(info([section('AsrMetadataProto', 16, 36)])),
        refusedWith('this one has none'),
      );
    });

    test('refuses a second TFLiteModel section', () {
      expect(
        () => check(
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

    test('refuses a graph compiled for an NPU', () {
      expect(
        () => check(
          info([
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

    test('refuses a model type other than the installed one', () {
      expect(
        () => check(whisperContainer, type: SttModelType.moonshine),
        refusedWith(
          'its metadata says whisper, but it is installed as '
          'moonshine',
        ),
      );
      expect(
        () => check(
          whisperContainer,
          metadata: const SttContainerMetadata(modelTypeField: 4),
        ),
        refusedWith('its metadata says qwen3_asr'),
      );
    });

    test('refuses start tokens the tokenizer does not give', () {
      for (final start in [
        [50258, 50259, 50359],
        [50257, 50259, 50359, 50363],
        [50258, 50259, 50359, 50364],
      ]) {
        expect(
          () => check(
            whisperContainer,
            metadata: SttContainerMetadata(
              modelTypeField: 1,
              startTokenIds: start,
            ),
          ),
          refusedWith('the tokenizer is not this model\'s'),
          reason: '$start',
        );
      }
    });

    test('refuses a stop token the tokenizer does not give', () {
      expect(
        () => check(
          whisperContainer,
          metadata: const SttContainerMetadata(stopTokenId: 50256),
        ),
        refusedWith('stops decoding at 50256'),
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

    Future<String> resolve({
      String? modelPath,
      BundleInfo? bundle,
      SttModelType type = SttModelType.whisper,
    }) => resolveSttModelPath(
      modelPath: modelPath ?? container.path,
      tokenizerPath: tokenizer.path,
      profile: SttModelProfile.forType(type),
      type: type,
      cacheDir: Directory('${tmp.path}/cache'),
      readInfo: (_) async => bundle ?? whisperContainer,
    );

    test('a .tflite path is returned as is, nothing read', () async {
      final path = '${tmp.path}/model.tflite';
      expect(
        await resolveSttModelPath(
          modelPath: path,
          tokenizerPath: '${tmp.path}/missing.json',
          profile: const SttModelProfile.whisper(),
          type: SttModelType.whisper,
          cacheDir: Directory('${tmp.path}/cache'),
          readInfo: (_) => fail('read a .tflite as a container'),
        ),
        path,
      );
    });

    test('copies the graph section once and reuses the copy', () async {
      final path = await resolve();
      expect(path, startsWith('${tmp.path}/cache/flutter_edge_ai_speech/stt/'));
      expect(path, endsWith('/$sttContainerGraphType.tflite'));
      expect(await File(path).readAsBytes(), bytes.sublist(128, 256));

      final modified = await File(path).lastModified();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(await resolve(), path);
      expect(await File(path).lastModified(), modified);
      expect(Directory(File(path).parent.path).listSync().map((e) => e.path), [
        path,
      ], reason: 'no partial file left');
    });

    test('rewrites a copy of the wrong length', () async {
      final path = await resolve();
      await File(path).writeAsBytes([1, 2, 3]);
      expect(await resolve(), path);
      expect(await File(path).readAsBytes(), bytes.sublist(128, 256));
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

    test('another container\'s copy is kept', () async {
      final first = await resolve();
      final other = File('${tmp.path}/other.litertlm');
      await other.writeAsBytes(bytes);
      final second = await resolve(modelPath: other.path);
      expect(File(first).existsSync(), isTrue);
      expect(File(second).existsSync(), isTrue);
    });

    test('reads the metadata section and refuses a mismatch', () async {
      await expectLater(
        resolve(type: SttModelType.moonshine),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('its metadata says whisper'),
          ),
        ),
      );
      expect(
        Directory('${tmp.path}/cache').existsSync(),
        isFalse,
        reason: 'nothing copied for a refused container',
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

    test('a section past the end of the file fails the copy', () async {
      await expectLater(
        resolve(
          bundle: info([
            section('TFLiteModel', 128, 512, modelType: sttContainerGraphType),
          ]),
        ),
        throwsA(isA<FileSystemException>()),
      );
      final dir = Directory('${tmp.path}/cache/flutter_edge_ai_speech/stt');
      expect(
        dir.listSync(recursive: true).whereType<File>(),
        isEmpty,
        reason: 'no partial file left',
      );
    });
  });
}
