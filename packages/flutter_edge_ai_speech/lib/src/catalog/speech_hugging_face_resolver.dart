import 'package:flutter_edge_ai/engine.dart';

import 'speech_catalog.dart';

/// Resolves a Hugging Face repo to a speech catalog variant
/// (`installStt().fromHuggingFace`, `installTts().fromHuggingFace`): the
/// first variant of [LiteRtSpeechModels], in catalog order, that is the
/// repo's own model (an STT variant's model file is in it, a TTS variant's
/// `baseUrl` is it; a tokenizer or a shared front-end file may live
/// elsewhere) and whose `backendsHere` has the asked backend (any
/// backend when none is asked). Its files come from their pinned revisions,
/// with their sizes. A repo no variant runs here from is refused, naming the
/// install that takes any repo. The registry is the truth: no file-name
/// rule is guessed and the repo is not listed.
///
/// [LiteRtSttBackend] and [LiteRtTtsBackend] carry one each, so registering
/// a backend registers its resolver.
final class LiteRtSpeechHuggingFaceResolver implements HuggingFaceResolver {
  /// Speech-to-text, from [LiteRtSpeechModels.stt].
  const LiteRtSpeechHuggingFaceResolver.stt() : type = ModelManagementType.stt;

  /// Text-to-speech, from [LiteRtSpeechModels.tts].
  const LiteRtSpeechHuggingFaceResolver.tts() : type = ModelManagementType.tts;

  @override
  final ModelManagementType type;

  @override
  String get name => 'flutter_edge_ai_speech catalog';

  @override
  int get priority => 0;

  /// A repo of its catalog, asked for with no file type (as speech models
  /// are): another resolver of the role may claim any other repo (codex on
  /// PR 13).
  @override
  bool canResolve(String repo, {ModelFileType? fileType}) =>
      fileType == null && _variants.any((v) => _repoOf(v) == repo);

  List<CatalogVariant> get _variants => [
    for (final model
        in type == ModelManagementType.stt
            ? LiteRtSpeechModels.sttCatalog.models
            : LiteRtSpeechModels.ttsCatalog.models)
      ...model.variants,
  ];

  @override
  Future<ResolvedHfModel> resolve(
    String repo, {
    String? token,
    String? platform,
    PreferredBackend? preferredBackend,
  }) async {
    final ofRepo = [
      for (final v in _variants)
        if (_repoOf(v) == repo) v,
    ];
    final variant = ofRepo
        .where(
          (v) => preferredBackend == null
              ? v.backendsHere.isNotEmpty
              : v.backendsHere.contains(preferredBackend),
        )
        .firstOrNull;
    if (variant == null) {
      final install = type == ModelManagementType.stt
          ? 'installStt().modelFromNetwork(…).tokenizerFromNetwork(…)'
                '.ofType(…)'
          : 'installTts().fromNetwork(baseUrl).ofType(…)';
      throw StateError(
        ofRepo.isEmpty
            ? '"$repo" is not a ${type.name} model of the flutter_edge_ai_speech '
                  'catalog; install it with $install.'
            : 'No ${type.name} variant of "$repo" runs here'
                  '${preferredBackend == null ? '' : ' on ${preferredBackend.name}'} '
                  '(${ofRepo.map((v) => v.id).join(', ')}); install one with '
                  'fromCatalog, or the files with $install.',
      );
    }
    final files = [
      for (final f in variant.files)
        ResolvedHfFile(
          name: f.installFilename,
          url: f.url,
          sha256: f.sha256,
          sizeBytes: f.sizeBytes,
        ),
    ];
    return switch (variant) {
      SttVariant(:final type, :final model, :final tokenizer) =>
        ResolvedHfModel(
          file: model.installFilename,
          url: model.url,
          fileType: ModelFileType.binary,
          family: type,
          sha256: model.sha256,
          sizeBytes: model.sizeBytes,
          files: files,
          tokenizerFile: tokenizer.installFilename,
          notes: ['the catalog variant ${variant.id}'],
        ),
      TtsVariant(:final type) => ResolvedHfModel(
        file: files.first.name,
        url: files.first.url,
        fileType: ModelFileType.binary,
        family: type,
        files: files,
        notes: ['the catalog variant ${variant.id}'],
      ),
      _ => throw StateError('${variant.id} is not a speech variant'),
    };
  }

  /// The repo [variant] is the model of.
  static String? _repoOf(CatalogVariant variant) => switch (variant) {
    SttVariant(:final model) => model.repo,
    TtsVariant(:final baseUrl) => switch (Uri.parse(baseUrl).pathSegments) {
      [final org, final name, ...] => '$org/$name',
      _ => null,
    },
    _ => null,
  };
}
