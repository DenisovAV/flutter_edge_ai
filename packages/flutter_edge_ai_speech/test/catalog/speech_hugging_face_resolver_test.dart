// installStt()/installTts().fromHuggingFace's resolver: a speech catalog repo
// resolves to its first variant, in catalog order, that runs here on the
// asked backend (PR 13, Q5).
import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_speech/flutter_edge_ai_speech.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const stt = LiteRtSpeechHuggingFaceResolver.stt();
  const tts = LiteRtSpeechHuggingFaceResolver.tts();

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

  test('it claims its catalog\'s repos, asked with no file type, only '
      '(codex on PR 13)', () {
    final repo = LiteRtSpeechModels.moonshineTiny.variants.first.model.repo;
    expect(stt.canResolve(repo), isTrue);
    expect(stt.canResolve('any/repo'), isFalse);
    expect(stt.canResolve(repo, fileType: ModelFileType.litertlm), isFalse);
  });

  test('an STT repo resolves to its first catalog variant that runs here, '
      'from its pinned files', () async {
    final model = LiteRtSpeechModels.moonshineTiny;
    final repo = model.variants.first.model.repo;
    final expected = model.variants.firstWhere(
      (v) => v.backendsHere.isNotEmpty,
    );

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
  });

  test('the asked backend picks the first variant that runs on it', () async {
    final model = LiteRtSpeechModels.moonshineTiny;
    final repo = model.variants.first.model.repo;
    for (final backend in PreferredBackend.values) {
      final expected = model.variants
          .where((v) => v.backendsHere.contains(backend))
          .firstOrNull;
      if (expected == null) {
        await expectLater(
          stt.resolve(repo, preferredBackend: backend),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(contains('fromCatalog'), contains(model.variants.first.id)),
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
    final model = LiteRtSpeechModels.matchaTts;
    final variant = model.variants.first;
    final r = await tts.resolve(variant.files.first.repo);
    expect(r.family, variant.type);
    expect(
      [for (final f in r.files!) f.name],
      [for (final f in variant.files) f.installFilename],
    );
    expect(r.tokenizerFile, isNull);
  });
}
