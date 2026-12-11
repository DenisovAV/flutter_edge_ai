// installStt()/installTts().fromHuggingFace's resolver: a speech catalog repo
// resolves to the variant CatalogModel.variantFor picks for the asked
// backend, from its pinned files, with its runtime defaults.
import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_speech/flutter_edge_ai_speech.dart';
import 'package:flutter_edge_ai_speech/src/catalog/speech_catalog.dart'
    show debugSpeechCatalogAbi, debugSpeechCatalogOnWeb;
import 'package:flutter_edge_ai_speech/src/catalog/speech_hugging_face_resolver.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const stt = LiteRtSpeechHuggingFaceResolver.stt();
  const tts = LiteRtSpeechHuggingFaceResolver.tts();

  setUp(() {
    // One host, whatever runs the test.
    debugSpeechCatalogAbi = 'macos_arm64';
    debugSpeechCatalogOnWeb = false;
    addTearDown(() {
      debugSpeechCatalogAbi = null;
      debugSpeechCatalogOnWeb = null;
    });
  });

  final model = LiteRtSpeechModels.moonshineTiny;
  final repo = model.variants.first.model.repo;

  test('the backends carry the resolver of their role', () {
    expect(
      LiteRtSttBackend().huggingFaceResolver.type,
      ModelManagementType.stt,
    );
    expect(
      LiteRtTtsBackend().huggingFaceResolver.type,
      ModelManagementType.tts,
    );
  });

  test('it claims its catalog\'s repos asked with no file type or binary, '
      'without regard to case', () {
    expect(stt.canResolve(repo), isTrue);
    expect(stt.canResolve(repo.toUpperCase()), isTrue);
    expect(stt.canResolve('any/repo'), isFalse);
    expect(stt.canResolve(repo, fileType: ModelFileType.binary), isTrue);
    expect(stt.canResolve(repo, fileType: ModelFileType.litertlm), isFalse);
  });

  test('an STT repo resolves to the variant variantFor picks, from its '
      'pinned files, with its sizes and runtime defaults', () async {
    final expected = model.variantFor()! as SttVariant;

    final r = await stt.resolve(repo);

    expect(r.family, expected.type);
    expect(r.file, expected.model.installFilename);
    expect(r.url, expected.model.url);
    expect(r.tokenizerFile, expected.tokenizer.installFilename);
    expect(
      [for (final f in r.files!) f.url],
      [for (final f in expected.files) f.url],
    );
    expect(
      [for (final f in r.files!) f.sizeBytes],
      [for (final f in expected.files) f.sizeBytes],
    );
    expect(r.runtime, expected.runtimeDefaults);
    expect(r.notes, contains('the catalog variant ${expected.id}'));
  });

  test('the asked backend picks variantFor\'s variant for it; an NPU is '
      'never resolved', () async {
    for (final backend in [PreferredBackend.cpu, PreferredBackend.gpu]) {
      final expected = model.variantFor(backend: backend) as SttVariant?;
      if (expected == null) {
        await expectLater(
          stt.resolve(repo, preferredBackend: backend),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('fromCatalog'),
            ),
          ),
          reason: backend.name,
        );
      } else {
        expect(
          (await stt.resolve(repo, preferredBackend: backend)).url,
          expected.model.url,
          reason: backend.name,
        );
      }
    }
    await expectLater(
      stt.resolve(repo, preferredBackend: PreferredBackend.npu),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('fromCatalog'),
            isNot(contains(model.variants.first.id)),
          ),
        ),
      ),
    );
  });

  test('a repo none of whose builds runs on this platform is '
      'UnsupportedError, as fromCatalog of them is', () async {
    debugSpeechCatalogOnWeb = true;
    await expectLater(
      stt.resolve(repo),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          allOf(contains(repo), isNot(contains('install'))),
        ),
      ),
    );
  });

  test('a repo outside the catalog is refused, naming the install that takes '
      'any repo', () async {
    await expectLater(
      stt.resolve('someone/other-asr'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('modelFromNetwork'),
        ),
      ),
    );
    await expectLater(
      tts.resolve('someone/other-voice'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('fromNetwork(baseUrl).ofType'),
        ),
      ),
    );
  });

  test('a TTS repo resolves to its voice type and every file', () async {
    final voice = LiteRtSpeechModels.matchaTts;
    final variant = voice.variantFor()! as TtsVariant;
    final r = await tts.resolve(variant.files.first.repo);
    expect(r.family, variant.type);
    expect(
      [for (final f in r.files!) f.name],
      [for (final f in variant.files) f.installFilename],
    );
    expect(r.tokenizerFile, isNull);
    expect(r.runtime, variant.runtimeDefaults);
  });
}
