import 'package:flutter_edge_ai/engine.dart';

import 'speech_catalog.dart';

/// Resolves a Hugging Face repo to a speech catalog variant
/// (`installStt().fromHuggingFace`, `installTts().fromHuggingFace`).
///
/// Of each catalog model with a variant whose own model is the repo (an STT
/// variant's model file is in it, a TTS variant's `baseUrl` is it; a
/// tokenizer or a shared front-end file may live elsewhere), in catalog
/// order, the variant `CatalogModel.variantFor` picks for the asked backend
/// (any backend when none is asked): never a build compiled for an NPU,
/// which runs on its SoC only. Its files come from their pinned revisions,
/// with their sizes, and its runtime defaults with them. A repo is compared
/// without regard to case. A repo of no variant is refused, naming the
/// install that takes any repo; one whose variants run nowhere on this
/// platform is [UnsupportedError], as `fromCatalog` of them is. The
/// registry is the truth: no file-name rule is guessed and the repo is not
/// listed.
///
/// `LiteRtSttBackend` and `LiteRtTtsBackend` carry one each, so registering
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

  /// A repo of its catalog, asked for with no file type (as speech installs
  /// ask) or with [ModelFileType.binary], the type it resolves to; another
  /// file type is a question another resolver of the role may answer.
  @override
  bool canResolve(String repo, {ModelFileType? fileType}) =>
      (fileType == null || fileType == ModelFileType.binary) &&
      _models.any((m) => m.variants.any((v) => _isOf(v, repo)));

  List<CatalogModel> get _models => type == ModelManagementType.stt
      ? LiteRtSpeechModels.sttCatalog.models
      : LiteRtSpeechModels.ttsCatalog.models;

  @override
  Future<ResolvedHfModel> resolve(
    String repo, {
    String? token,
    String? platform,
    PreferredBackend? preferredBackend,
  }) async {
    final ofRepo = [
      for (final m in _models)
        if (m.variants.any((v) => _isOf(v, repo))) m,
    ];
    final install = type == ModelManagementType.stt
        ? 'installStt().modelFromNetwork(…).tokenizerFromNetwork(…).ofType(…)'
        : 'installTts().fromNetwork(baseUrl).ofType(…)';
    if (ofRepo.isEmpty) {
      throw StateError(
        '"$repo" is not a ${type.name} model of the flutter_edge_ai_speech '
        'catalog; install it with $install.',
      );
    }
    final variants = [for (final m in ofRepo) ...m.variants];
    if (variants.every((v) => v.backendsHere.isEmpty)) {
      throw UnsupportedError(
        '"$repo" does not run on this platform: no build of it does.',
      );
    }
    final variant = [
      for (final m in ofRepo)
        // A backend of NPU asks for one SoC's build, which only fromCatalog
        // names.
        if (preferredBackend != PreferredBackend.npu)
          m.variantFor(backend: preferredBackend),
    ].nonNulls.where((v) => _isOf(v, repo)).firstOrNull;
    if (variant == null) {
      final here = {
        for (final v in variants)
          for (final b in v.backendsHere) b.name,
      };
      throw StateError(
        '"$repo" has no build here for '
        '${preferredBackend?.name ?? 'any backend'} (it runs here on '
        '${here.join(', ')}); install a build with fromCatalog.',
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
          runtime: variant.runtimeDefaults,
          notes: ['the catalog variant ${variant.id}'],
        ),
      TtsVariant(:final type) => ResolvedHfModel(
        file: files.first.name,
        url: files.first.url,
        fileType: ModelFileType.binary,
        family: type,
        files: files,
        runtime: variant.runtimeDefaults,
        notes: ['the catalog variant ${variant.id}'],
      ),
      _ => throw StateError('${variant.id} is not a speech variant'),
    };
  }

  /// Whether [variant]'s own model is [repo] (compared without case).
  static bool _isOf(CatalogVariant variant, String repo) =>
      _repoOf(variant)?.toLowerCase() == repo.toLowerCase();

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
